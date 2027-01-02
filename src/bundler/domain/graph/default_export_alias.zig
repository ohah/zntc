//! `export default x` exports the value that `x` has there. While nothing assigns `x` again,
//! that is `x` itself, and the bundle needs no second variable for it.

const std = @import("std");
const ast_mod = @import("../../../parser/ast.zig");
const NodeIndex = ast_mod.NodeIndex;
const SymbolId = @import("../../../semantic/symbol.zig").SymbolId;
const SymbolRef = @import("../symbol/symbol.zig").SymbolRef;
const ModuleGraph = @import("graph.zig").ModuleGraph;
const Module = @import("module.zig").Module;
const EarlyFiles = @import("early_reads.zig").EarlyFiles;
const module_workers = @import("module_workers.zig");

/// A file is changed without a look at any other, so the threads of `io` can share them.
pub fn apply(graph: *ModuleGraph, early: EarlyFiles, io: ?std.Io) !void {
    if (graph.dev_mode or graph.preserve_modules) return;
    var work: Work = .{
        .graph = graph,
        .early = early,
        // In ES5 the copy has a flag that says whether it is there already.
        .checked = graph.transform_options_base.unsupported.block_scoping,
    };
    module_workers.forEach(io, graph.runtime.parallelism(graph.max_threads), graph.moduleCount(), &work, Work.step);
    try work.failed.check();
}

const Work = struct {
    graph: *ModuleGraph,
    early: EarlyFiles,
    checked: bool,
    failed: module_workers.FirstError(anyerror) = .{},

    fn step(self: *Work, index: usize) void {
        const module = self.graph.moduleAtMut(.fromUsize(index)) orelse return;
        if (module.wrap_kind != .none or (self.checked and self.early.contains(module.index))) return;
        applyTo(module) catch |err| self.failed.set(index, err);
    }
};

fn applyTo(module: *Module) !void {
    const tree = if (module.ast) |*value| value else return;
    const semantic = if (module.semantic) |*value| value else return;
    if (semantic.scopes.len == 0 or semantic.scopes[0].blocksMangling()) return;
    const binding = for (module.export_bindings) |*candidate| {
        if (candidate.kind == .local and std.mem.eql(u8, candidate.exported_name, "default")) break candidate;
    } else return;
    if (!binding.has_default_export_facade) return readThrough(module, binding);
    const exported = binding.default_export_node orelse return;
    const statement = tree.getNode(exported);
    if (statement.tag != .export_default_declaration) return;
    const read = statement.data.unary.operand;
    if (read.isNone() or tree.getNode(read).tag != .identifier_reference) return;
    const copy = binding.symbol.semanticIndex() orelse symbolAt(semantic.symbol_ids, exported) orelse return;
    const source = keepsValue(semantic, tree, read, exported) orelse return;

    const arena = module.parse_arena.?;
    var scratch = std.heap.ArenaAllocator.init(arena.child_allocator);
    defer scratch.deinit();
    // A facade changes declaration flags, one node ID and possibly the
    // root binding. It cannot add or remove a read or change a helper.
    // Leave those tables with their module throughout this edit.
    var input = semantic.*;
    input.references = &.{};
    input.helper_scope_map = .empty;
    var editor = try input.beginEdit(scratch.allocator(), tree);
    defer editor.deinit();
    const root = &editor.scope_maps.items[0];
    const remove_default = root.get("_default") == copy;
    if (remove_default) _ = root.remove("_default");
    editor.symbols.items[copy].decl_flags = .{};
    editor.symbols.items[source].decl_flags.is_exported = true;
    editor.symbols.items[source].decl_flags.is_default_export = true;
    editor.symbol_ids.items[@backingInt(exported)] = null;
    const original = binding.*;
    errdefer {
        binding.* = original;
        tree.nodes.items[@backingInt(exported)] = statement;
    }
    tree.nodes.items[@backingInt(exported)].data.unary.flags = @import("../../../parser/module.zig").EXPORT_DEFAULT_NAMED_DECLARATION;
    binding.has_default_export_facade = false;
    binding.local_symbol_node = read;
    binding.local_name = tree.identifierNameText(tree.getNode(read));
    binding.symbol = SymbolRef.makeSemantic(module.index, source);
    try publish(module, &editor, &scratch, if (remove_default) .remove_default else .facade);
}

/// An ES5 file has the copy as a variable: `var _default = x; export { _default as default }`.
fn readThrough(module: *Module, binding: anytype) !void {
    const tree = &module.ast.?;
    const semantic = &module.semantic.?;
    const read = binding.local_symbol_node orelse return;
    if (binding.source_specifier_node == null or tree.getNode(read).tag != .identifier_reference) return;
    const copy = symbolAt(semantic.symbol_ids, read) orelse return;
    // Only the export reads it, and its declaration is the only write.
    if (semantic.symbols.items[copy].reference_count != 1 or semantic.symbols.items[copy].write_count != 0) return;
    const program = tree.program() orelse return;
    var statements = tree.iterateExtraList(program.data.list);
    const declared: NodeIndex, const value: NodeIndex, const statement: NodeIndex = while (statements.next()) |index| {
        const declaration = tree.getNode(index);
        if (declaration.tag != .variable_declaration or tree.extra_data.items[declaration.data.extra + 2] != 1) continue;
        const declarator = tree.getNode(@fromBackingInt(tree.extra_data.items[tree.extra_data.items[declaration.data.extra + 1]])).data.extra;
        const name = tree.readExtraNode(declarator, 0);
        if (symbolAt(semantic.symbol_ids, name) == copy) break .{ name, tree.readExtraNode(declarator, 2), index };
    } else return;
    if (value.isNone() or tree.getNode(value).tag != .identifier_reference) return;
    const source = keepsValue(semantic, tree, value, statement) orelse return;

    const arena = module.parse_arena.?;
    var scratch = std.heap.ArenaAllocator.init(arena.child_allocator);
    defer scratch.deinit();
    var editor = try semantic.beginEdit(scratch.allocator(), tree);
    defer editor.deinit();
    try editor.removeReferences(&.{read});
    const original = binding.*;
    const old_read = tree.getNode(read);
    const old_statement = tree.getNode(statement);
    errdefer {
        binding.* = original;
        tree.nodes.items[@backingInt(read)] = old_read;
        tree.nodes.items[@backingInt(statement)] = old_statement;
    }
    tree.nodes.items[@backingInt(read)].data = tree.getNode(value).data;
    tree.nodes.items[@backingInt(read)].span = tree.getNode(value).span;
    try editor.cloneReferenceAtSameLocation(value, read);
    // The statement keeps its place in the list, which other tables count.
    _ = try editor.removeDeclarationAtNode(declared, @fromBackingInt(copy));
    try editor.removeReferences(&.{value});
    tree.nodes.items[@backingInt(statement)] = .{ .tag = .empty_statement, .span = .EMPTY, .data = .{ .none = 0 } };
    editor.symbols.items[source].decl_flags.is_exported = true;
    binding.local_name = tree.identifierNameText(tree.getNode(read));
    binding.symbol = SymbolRef.makeSemantic(module.index, source);
    try publish(module, &editor, &scratch, .rewrite_read);
}

fn publish(module: *Module, editor: anytype, scratch: *std.heap.ArenaAllocator, change: enum { facade, remove_default, rewrite_read }) !void {
    const semantic = &module.semantic.?;
    const result = try editor.finish();
    const statements = try @import("../analysis/stmt_info.zig").buildFromSemantic(
        scratch.allocator(),
        &module.ast.?,
        result.symbols.items,
        result.scopes,
        if (change == .rewrite_read) result.references else semantic.references,
        &semantic.unresolved_references,
        false,
        false,
    );
    // Editor work tables and temporary statement buckets expire together.
    // Move the final views in one pass so shared pointers stay shared.
    const Relocation = @import("../../../util/relocation.zig").Relocation;
    const arena = module.parse_arena.?;
    if (change == .rewrite_read) {
        var staged = .{ .edit = result, .statements = statements };
        try Relocation.publish(scratch, arena, &staged);
        semantic.applyEdit(staged.edit);
        module.prebuilt_stmt_info = staged.statements;
    } else {
        // Scope owners, provenance, retirements and references are unchanged.
        // Keep their original storage. A removed binding needs a fresh root
        // map, but the nested maps still belong to this same module.
        std.debug.assert(result.references.len == 0);
        const maps = if (change == .remove_default)
            try arena.allocator().dupe(@TypeOf(result.scope_maps[0]), semantic.scope_maps)
        else
            null;
        var staged = .{
            .symbols = result.symbols,
            .ids = result.symbol_ids,
            .history = result.scope_history,
            .root = if (maps != null) result.scope_maps[0] else null,
            .statements = statements,
        };
        try Relocation.publish(scratch, arena, &staged);
        if (maps) |updated| {
            updated[0] = staged.root.?;
            semantic.scope_maps = updated;
        }
        semantic.symbols = staged.symbols;
        semantic.symbol_ids = staged.ids;
        semantic.scope_history = staged.history;
        module.prebuilt_stmt_info = staged.statements;
    }
    if (module.transform_cache) |*cache| cache.symbol_ids = semantic.symbol_ids;
}

/// The variable that `read` names, if it has its last value when `at` runs.
fn keepsValue(semantic: anytype, tree: *const ast_mod.Ast, read: NodeIndex, at: NodeIndex) ?u32 {
    const source = symbolAt(semantic.symbol_ids, read) orelse return null;
    const symbol = semantic.symbols.items[source];
    if (symbol.scope_id.toIndex() != 0 or symbol.write_count != 0 or symbol.synthetic_kind != null) return null;
    // A namespace is the same object from the start. Another import can change.
    if (symbol.kind == .import_binding) return if (symbol.decl_flags.is_namespace_import) source else null;
    return if (hasValueBefore(tree, semantic, at, source)) source else null;
}

fn symbolAt(ids: []const ?u32, node: NodeIndex) ?u32 {
    return if (@backingInt(node) < ids.len) ids[@backingInt(node)] else null;
}

/// A function has its value from the start, a variable after its declaration.
fn hasValueBefore(tree: *const ast_mod.Ast, semantic: anytype, exported: NodeIndex, source: u32) bool {
    const program = tree.program() orelse return false;
    var statements = tree.iterateExtraList(program.data.list);
    while (statements.next()) |index| {
        if (index == exported) break;
        var statement = tree.getNode(index);
        if (statement.tag == .export_named_declaration) {
            const declaration = tree.readExtraNode(statement.data.extra, 0);
            if (declaration.isNone()) continue;
            statement = tree.getNode(declaration);
        }
        switch (statement.tag) {
            .function_declaration, .class_declaration => {
                const name = tree.readExtraNode(statement.data.extra, 0);
                if (!name.isNone() and symbolAt(semantic.symbol_ids, name) == source) return true;
            },
            .variable_declaration => {
                const start = tree.extra_data.items[statement.data.extra + 1];
                for (tree.extra_data.items[start..][0..tree.extra_data.items[statement.data.extra + 2]]) |raw| {
                    const name = tree.readExtraNode(tree.getNode(@fromBackingInt(raw)).data.extra, 0);
                    if (tree.getNode(name).tag == .binding_identifier and symbolAt(semantic.symbol_ids, name) == source) return true;
                }
            },
            else => {},
        }
    }
    // Behind the export only a function has a value yet.
    while (statements.next()) |index| {
        const statement = tree.getNode(index);
        if (statement.tag != .function_declaration) continue;
        const name = tree.readExtraNode(statement.data.extra, 0);
        if (!name.isNone() and symbolAt(semantic.symbol_ids, name) == source) return true;
    }
    return false;
}
