//! Modules that need no wrapper although they are only loaded by `import()`.
//!
//! In a single file such a module waits in a function until it is loaded. One that only
//! declares functions and constants has nothing to wait for: it stands at the top of the
//! bundle, and whoever imports it starts the modules that it imports.
const std = @import("std");
const ast_mod = @import("../../../parser/ast.zig");
const ast_walk = @import("../../../parser/ast_walk.zig");
const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const ModuleGraph = @import("graph.zig").ModuleGraph;
const Module = @import("module.zig").Module;
const ModuleIndex = @import("../types.zig").ModuleIndex;

/// Of the modules marked `plain`, keeps the mark where it holds and takes their wrapper away.
pub fn select(graph: *ModuleGraph) void {
    const possible = isPossible(graph);
    var it = graph.modules.iterator(0);
    while (it.next()) |module| module.plain = module.plain and possible and isPlain(graph, module);
    it = graph.modules.iterator(0);
    while (it.next()) |module| if (module.plain) {
        module.wrap_kind = .none;
    };
}

fn isPossible(graph: *const ModuleGraph) bool {
    if (graph.dev_mode or graph.code_splitting or graph.preserve_modules or graph.resolve_cache.platform == .react_native) return false;
    // A wrapper makes the code of its module strict. Without one, the output has to be strict.
    if (graph.output_strictness == .never) return false;
    for (0..graph.moduleCount()) |index| {
        const module = graph.getModule(ModuleIndex.fromUsize(index)) orelse continue;
        // Nobody else can start a module that has to be awaited.
        if (module.only_dynamically_reached and (module.self_uses_top_level_await or module.tla_iife_stmt != null)) return false;
        const semantic = module.semantic orelse continue;
        if (graph.output_strictness == .when_all_modules_are and semantic.scopes.len != 0 and !semantic.scopes[0].is_strict) return false;
    }
    return true;
}

fn isPlain(graph: *const ModuleGraph, module: *const Module) bool {
    if (!module.exports_kind.isEsm() or !module.module_type.isJavaScriptLike()) return false;
    if (module.dynamic_importers.items.len != 0 or module.is_context_dep or module.is_entry_point) return false;
    for (module.export_bindings) |binding| if (binding.kind.isAnyReExport()) return false;
    // The namespace object of a module can be a variable of its importer.
    for (module.import_bindings) |binding| if (binding.kind == .namespace) return false;
    for (module.import_records) |record| {
        if (record.kind == .require or record.kind == .require_context) return false;
        if (!record.kind.isEagerEvalDependency()) continue;
        if (record.is_external or record.resolved.isNone()) return false;
        const target = graph.getModule(record.resolved) orelse return false;
        if (!target.exports_kind.isEsm() or target.wrap_kind == .cjs or target.is_disabled) return false;
    }
    const ast = if (module.ast) |*value| value else return false;
    // Functions get their names from a helper there, which is not ready at the top.
    const unsupported = graph.transform_options_base.unsupported;
    const functions = !unsupported.arrow and !unsupported.class and !graph.transform_options_base.keep_names;
    return onlyDeclares(ast, functions);
}

fn statements(ast: *const Ast) ast_mod.NodeList {
    const root = ast.transformed_root orelse @as(NodeIndex, @fromBackingInt(@as(u32, @intCast(ast.nodes.items.len - 1))));
    const program = ast.getNode(root);
    return if (program.tag == .program) program.data.list else .{ .start = 0, .len = 0 };
}

fn onlyDeclares(ast: *const Ast, functions: bool) bool {
    const list = statements(ast);
    if (list.len == 0) return false;
    for (0..list.len) |i| if (!isDeclaration(ast, ast.readExtraNode(list.start, @intCast(i)), functions)) return false;
    return true;
}

fn isDeclaration(ast: *const Ast, index: NodeIndex, functions: bool) bool {
    if (index.isNone()) return true;
    const node = ast.getNode(index);
    switch (node.tag) {
        .import_declaration, .directive, .empty_statement, .function_declaration, .ts_type_alias_declaration, .ts_interface_declaration => return true,
        .export_named_declaration => return ast.readExtraNode(node.data.extra, 3).isNone() and isDeclaration(ast, ast.readExtraNode(node.data.extra, 0), functions),
        .export_default_declaration => {
            const value = ast.getNode(node.data.unary.operand);
            return value.tag == .function_declaration or isConstant(ast, node.data.unary.operand, functions) or
                (value.tag == .identifier_reference and isFunctionName(ast, ast.getText(value.data.string_ref)));
        },
        .variable_declaration => {
            if (ast.variableDeclarationKind(node).isUsing()) return false;
            const start = ast.readExtra(node.data.extra, 1);
            for (0..ast.readExtra(node.data.extra, 2)) |i| {
                const declarator = ast.getNode(ast.readExtraNode(start, @intCast(i)));
                if (declarator.tag != .variable_declarator) return false;
                if (ast.getNode(ast.readExtraNode(declarator.data.extra, 0)).tag != .binding_identifier) return false;
                const value = ast.readExtraNode(declarator.data.extra, 2);
                if (!value.isNone() and !isConstant(ast, value, functions)) return false;
            }
            return true;
        },
        else => return false,
    }
}

/// Is `name` a function of the module? It is ready before the first statement runs.
fn isFunctionName(ast: *const Ast, name: []const u8) bool {
    const list = statements(ast);
    for (0..list.len) |i| {
        var node = ast.getNode(ast.readExtraNode(list.start, @intCast(i)));
        if (node.tag == .export_named_declaration) {
            const inner = ast.readExtraNode(node.data.extra, 0);
            if (inner.isNone()) continue;
            node = ast.getNode(inner);
        }
        if (node.tag != .function_declaration) continue;
        const binding = ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name);
        if (!binding.isNone() and std.mem.eql(u8, ast.getText(ast.getNode(binding).data.string_ref), name)) return true;
    }
    return false;
}

/// A value that is made without reading anything, and that cannot fail.
fn isConstant(ast: *const Ast, value: NodeIndex, functions: bool) bool {
    // Arrays and objects that are still to be read. With more of them the module keeps its wrapper.
    var open: [64]NodeIndex = undefined;
    var count: usize = 0;
    if (!takeConstant(ast, value, functions, &open, &count)) return false;
    while (count > 0) {
        count -= 1;
        var children = ast_walk.children(ast, ast.getNode(open[count]));
        while (children.next()) |child| if (!takeConstant(ast, child, functions, &open, &count)) return false;
    }
    return true;
}

fn takeConstant(ast: *const Ast, item: NodeIndex, functions: bool, open: []NodeIndex, count: *usize) bool {
    if (item.isNone()) return false;
    const unwrap = @import("../../../transformer/es_helpers.zig").unwrapTransparentWrappersAst;
    var value = unwrap(ast, item);
    if (ast.getNode(value).tag == .object_property) {
        const property = ast.getNode(value).data.binary;
        const key = ast.getNode(property.left).tag;
        if (key != .identifier_reference and key != .string_literal and key != .numeric_literal) return false;
        if (property.right.isNone()) return false; // `{ name }` reads a variable.
        value = unwrap(ast, property.right);
    }
    const node = ast.getNode(value);
    switch (node.tag) {
        .string_literal, .numeric_literal, .boolean_literal, .null_literal, .regexp_literal, .elision => return true,
        .arrow_function_expression, .function_expression => return functions,
        .unary_expression => return switch (ast.getNode(ast.readExtraNode(node.data.extra, 0)).tag) {
            .numeric_literal, .boolean_literal => true,
            else => false,
        },
        .array_expression, .object_expression => {
            if (count.* == open.len) return false;
            open[count.*] = value;
            count.* += 1;
            return true;
        },
        else => return false,
    }
}

/// Adds the wrapped modules that have to run before code that imports `target`, in order.
pub fn addStarts(graph: *const ModuleGraph, allocator: std.mem.Allocator, target: ModuleIndex, starts: *std.AutoArrayHashMapUnmanaged(ModuleIndex, void)) !void {
    var seen: std.AutoHashMapUnmanaged(ModuleIndex, void) = .empty;
    defer seen.deinit(allocator);
    var pending: std.ArrayListUnmanaged(ModuleIndex) = .empty;
    defer pending.deinit(allocator);
    try pending.append(allocator, target);
    while (pending.pop()) |index| {
        const module = graph.getModule(index) orelse continue;
        if (!module.plain) {
            if (module.wrap_kind != .none) try starts.put(allocator, index, {});
            continue;
        }
        if ((try seen.getOrPut(allocator, index)).found_existing) continue;
        var i = module.import_records.len;
        while (i > 0) {
            i -= 1;
            const record = module.import_records[i];
            if (record.kind.isEagerEvalDependency() and !record.resolved.isNone()) try pending.append(allocator, record.resolved);
        }
    }
}
