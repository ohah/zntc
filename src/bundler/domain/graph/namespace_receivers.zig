//! The namespace that a lowered call passes as `this`.
//!
//! `ns.f(...args)` becomes `__suspensionInvoke(ns.f, ns, args)`, and `ns.f?.()` ends in `_a.call(ns)`. As a
//! value, `ns` keeps an object with every export of the file: `import { z } from 'zod'` had the
//! texts of all languages. So it goes where a bundle writes `ns.f(a)` as `f(a)`, too: the
//! function is not known to read `this`.

const std = @import("std");
const ast_mod = @import("../../../parser/ast.zig");
const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const ast_walk = @import("../../../parser/ast_walk.zig");
const token = @import("../../../lexer/token.zig");
const ModuleIndex = @import("../types.zig").ModuleIndex;
const ModuleGraph = @import("graph.zig").ModuleGraph;
const Module = @import("module.zig").Module;
const export_reads_this = @import("export_reads_this.zig");

pub fn remove(graph: *ModuleGraph) !void {
    const lowered = graph.transform_options_base.unsupported;
    if (!lowered.spread and !lowered.optional_chaining) return;
    // There the output imports the namespace, and a rebuild can change what a file exports.
    if (graph.preserve_modules or graph.dev_mode) return;
    for (0..graph.moduleCount()) |i| {
        const module = graph.moduleAtMut(.fromUsize(i)) orelse continue;
        try removeFrom(graph, module);
    }
}

fn removeFrom(graph: *const ModuleGraph, module: *Module) !void {
    const tree = if (module.ast) |*value| value else return;
    const semantic = if (module.semantic) |*value| value else return;
    const arena = module.parse_arena orelse return;
    var scratch = std.heap.ArenaAllocator.init(arena.child_allocator);
    defer scratch.deinit();
    const s = scratch.allocator();

    // From the variable to the file whose exports it holds.
    var namespaces: std.AutoHashMapUnmanaged(u32, ModuleIndex) = .empty;
    for (module.import_bindings) |binding| {
        if (binding.import_record_index >= module.import_records.len) continue;
        const source = module.import_records[binding.import_record_index].resolved;
        if (source.isNone()) continue;
        const target = if (binding.kind == .namespace) source else @import("../chunk/chunk.zig").nsReExportTarget(graph, source, binding.imported_name) orelse continue;
        const variable = @import("../analysis/import_usage.zig").sourceSemanticIndex(module, semantic, binding) orelse continue;
        try namespaces.put(s, variable, target);
    }
    if (namespaces.count() == 0) return;

    // The transformer copies the variable with its place in the source. So next to `ns.f` there is
    // another `ns` that comes from the same place.
    var read_at: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    var objects = try std.DynamicBitSet.initEmpty(s, tree.nodes.items.len);
    for (tree.nodes.items) |node| {
        if (node.tag != .static_member_expression) continue;
        const object = tree.readExtraNode(node.data.extra, 0);
        if (namespaceAt(semantic.symbol_ids, &namespaces, object) == null) continue;
        objects.set(@backingInt(object));
        const property = tree.readExtraNode(node.data.extra, 1);
        try read_at.put(s, tree.getNode(object).span.start, tree.getText(tree.getNode(property).span));
    }
    var copies: std.AutoHashMapUnmanaged(NodeIndex, void) = .empty;
    for (tree.nodes.items, 0..) |node, i| {
        const read: NodeIndex = @fromBackingInt(@intCast(i));
        if (node.tag != .identifier_reference or objects.isSet(i)) continue;
        const target = namespaceAt(semantic.symbol_ids, &namespaces, read) orelse continue;
        const name = read_at.get(node.span.start) orelse continue;
        if (exportsOwn(graph, target, name, 0) and export_reads_this.ofExport(graph, target, name) != .yes)
            try copies.put(s, read, {});
    }
    if (copies.count() == 0) return;

    const Receiver = struct { parent: NodeIndex, node: NodeIndex };
    var receivers: std.ArrayList(Receiver) = .empty;
    for (try ast_walk.collectReachableNodeIndices(s, tree)) |raw| {
        const parent: NodeIndex = @fromBackingInt(raw);
        // An argument: `__suspensionInvoke(f, ns, list)` or a receiver in an argument array. The test in
        // `ns == null ? void 0 : ns.f` is a copy, too, and stays.
        if (tree.getNode(parent).tag != .call_expression and tree.getNode(parent).tag != .array_expression) continue;
        var children = ast_walk.children(tree, tree.getNode(parent));
        while (children.next()) |child| if (copies.remove(child)) try receivers.append(s, .{ .parent = parent, .node = child });
    }
    if (receivers.items.len == 0) return;
    var editor = try semantic.beginEdit(arena.allocator(), tree);
    defer editor.deinit();
    const removed = try s.alloc(NodeIndex, receivers.items.len);
    for (receivers.items, removed) |receiver, *node| {
        const nothing = try voidZero(tree, tree.getNode(receiver.node).span);
        _ = ast_walk.replaceChild(tree, receiver.parent, receiver.node, nothing);
        node.* = receiver.node;
    }
    try editor.removeReferences(removed);
    try @import("early_reads.zig").publish(module, tree, semantic, &editor);
}

fn namespaceAt(symbol_ids: []const ?u32, namespaces: *const std.AutoHashMapUnmanaged(u32, ModuleIndex), node: NodeIndex) ?ModuleIndex {
    if (node.isNone() or @backingInt(node) >= symbol_ids.len) return null;
    return namespaces.get(symbol_ids[@backingInt(node)] orelse return null);
}

/// Whether a file, or an ES module that it passes on, declares the export itself. A function of
/// a CommonJS or external module may need the object it is called on.
fn exportsOwn(graph: *const ModuleGraph, index: ModuleIndex, name: []const u8, depth: u8) bool {
    if (depth > 100) return false;
    const module = graph.getModule(index) orelse return false;
    if (module.wrap_kind == .cjs) return false;
    const semantic = module.semantic orelse return false;
    if (module.findExportBinding(name)) |binding| switch (binding.kind) {
        .local => {
            const declared = binding.local_symbol_node orelse return false;
            if (declared.isNone() or @backingInt(declared) >= semantic.symbol_ids.len) return false;
            const variable = semantic.symbol_ids[@backingInt(declared)] orelse return false;
            return !semantic.symbols.items[variable].decl_flags.is_import;
        },
        .re_export => {
            const source = sourceOf(module, binding.import_record_index) orelse return false;
            return exportsOwn(graph, source, module.exportBindingLocalName(binding.*), depth + 1);
        },
        else => return false,
    };
    for (module.export_bindings) |binding| {
        if (binding.kind != .re_export_star) continue;
        if (exportsOwn(graph, sourceOf(module, binding.import_record_index) orelse continue, name, depth + 1)) return true;
    }
    return false;
}

fn sourceOf(module: *const Module, record: ?u32) ?ModuleIndex {
    const index = record orelse return null;
    if (index >= module.import_records.len or module.import_records[index].resolved.isNone()) return null;
    return module.import_records[index].resolved;
}

fn voidZero(tree: *Ast, span: token.Span) !NodeIndex {
    const zero = try tree.addNode(.{ .tag = .numeric_literal, .span = try tree.addString("0"), .data = .{ .none = 0 } });
    const extra = try tree.addExtras(&.{ @backingInt(zero), @backingInt(token.Kind.kw_void) });
    return tree.addNode(.{ .tag = .unary_expression, .span = span, .data = .{ .extra = extra } });
}
