//! Prove that an unused top-level initializer only constructs a closure.
//! Facts belong to this graph. In particular a cached importer must not keep a
//! proof from a previous build of the imported function.
const std = @import("std");
const syntax = @import("../../../parser/ast.zig");
const Ast = syntax.Ast;
const Node = syntax.Node;
const NodeIndex = syntax.NodeIndex;
const Module = @import("../graph/module.zig").Module;
const Semantic = @import("../graph/module.zig").ModuleSemanticData;
const Graph = @import("../graph/graph.zig").ModuleGraph;
const purity = @import("cross_module_purity.zig");
const Allocator = std.mem.Allocator;
const Factories = @This();
const Key = struct { module: u32, symbol: u32 };
// Zero denotes a hoisted function. A const must be local and already initialized.
ready: std.AutoHashMapUnmanaged(Key, u32) = .empty,

pub fn deinit(self: *Factories, a: Allocator) void {
    self.ready.deinit(a);
}

fn declaration(ast: *const Ast, raw: u32) ?Node {
    const node = ast.nodes.items[raw];
    if (node.tag != .export_named_declaration) return node;
    const inner = ast.readExtraNode(node.data.extra, 0);
    return if (inner.isNone()) null else ast.getNode(inner);
}

// Cover grammar for arrow parameters can leave an identifier reference or
// an assignment target in this binding position (see declareArrowParams).
fn parameterName(node: Node) bool {
    return node.tag == .binding_identifier or node.tag == .identifier_reference or node.tag == .assignment_target_identifier;
}

fn plainParameters(ast: *const Ast, function: Node) bool {
    for (ast.functionParams(function)) |raw| {
        const param = ast.nodes.items[raw];
        if (parameterName(param)) continue;
        if (param.tag != .formal_parameter) return false;
        const e = param.data.extra;
        const fields = syntax.FormalParameterExtra;
        if (!ast.readExtraNode(e, fields.default).isNone() or
            ast.readExtra(e, fields.flags) != 0 or ast.readExtra(e, fields.deco_len) != 0) return false;
        const id = ast.readExtraNode(e, fields.pattern);
        if (id.isNone() or !parameterName(ast.getNode(id))) return false;
    }
    return true;
}

fn returnsClosure(ast: *const Ast, function: Node) bool {
    const e = function.data.extra;
    const body = switch (function.tag) {
        .function_expression, .function_declaration => blk: {
            if (ast.readExtra(e, syntax.FunctionExtra.flags) & (syntax.FunctionFlags.is_async | syntax.FunctionFlags.is_generator | syntax.FunctionFlags.is_ambient) != 0) return false;
            break :blk ast.readExtraNode(e, syntax.FunctionExtra.body);
        },
        .arrow_function_expression => blk: {
            if (ast.readExtra(e, syntax.ArrowExtra.flags) & syntax.ArrowFlags.is_async != 0) return false;
            break :blk ast.readExtraNode(e, syntax.ArrowExtra.body);
        },
        else => return false,
    };
    if (body.isNone()) return false;
    var value = ast.getNode(body);
    if (value.tag == .function_body or value.tag == .block_statement) {
        if (value.data.list.len != 1) return false;
        const ret = ast.nodes.items[ast.extra_data.items[value.data.list.start]];
        if (ret.tag != .return_statement or ret.data.unary.operand.isNone()) return false;
        value = ast.getNode(ret.data.unary.operand);
    }
    return (value.tag == .function_expression or value.tag == .arrow_function_expression) and plainParameters(ast, function);
}

fn symbol(sem: *const Semantic, node: NodeIndex) ?u32 {
    if (node.isNone() or @backingInt(node) >= sem.symbol_ids.len) return null;
    const id = sem.symbol_ids[@backingInt(node)] orelse return null;
    if (id >= sem.symbols.items.len) return null;
    const sym = sem.symbols.items[id];
    if (sym.write_count != 0 or sym.scope_id.isNone() or sym.scope_id.toIndex() >= sem.scopes.len or sem.scopes[sym.scope_id.toIndex()].blocksMangling()) return null;
    return id;
}

pub fn collect(self: *Factories, a: Allocator, graph: *const Graph) !void {
    var modules = graph.modulesIterator();
    while (modules.next()) |m| {
        if (!m.exports_kind.isEsm() or m.wrap_kind == .cjs) continue;
        const sem = &(m.semantic orelse continue);
        const ast = &(m.ast orelse continue);
        const root = ast.program() orelse continue;
        for (ast.extra_data.items[root.data.list.start..][0..root.data.list.len], 1..) |raw, pos| {
            const node = declaration(ast, raw) orelse continue;
            const e = node.data.extra;
            if (node.tag == .function_declaration) {
                if (!returnsClosure(ast, node)) continue;
                const id = symbol(sem, ast.readExtraNode(e, syntax.FunctionExtra.name)) orelse continue;
                if (sem.symbols.items[id].kind != .function_decl) continue;
                try self.ready.put(a, .{ .module = @backingInt(m.index), .symbol = id }, 0);
            } else if (node.tag == .variable_declaration and ast.readExtra(e, 0) == @backingInt(syntax.VariableDeclarationKind.@"const")) {
                var decls = ast.iterateExtraList(.{ .start = ast.readExtra(e, 1), .len = ast.readExtra(e, 2) });
                while (decls.next()) |decl| {
                    const d = ast.getNode(decl).data.extra;
                    const init = ast.readExtraNode(d, 2);
                    if (init.isNone() or !returnsClosure(ast, ast.getNode(init))) continue;
                    const binding = ast.readExtraNode(d, 0);
                    if (binding.isNone() or ast.getNode(binding).tag != .binding_identifier) continue;
                    const id = symbol(sem, binding) orelse continue;
                    if (sem.symbols.items[id].kind != .variable_const) continue;
                    try self.ready.put(a, .{ .module = @backingInt(m.index), .symbol = id }, @intCast(pos));
                }
            }
        }
    }
}

fn eligible(self: *const Factories, a: Allocator, graph: *const Graph, m: *const Module, sem: *const Semantic, id: u32, pos: usize) bool {
    if (self.ready.get(.{ .module = @backingInt(m.index), .symbol = id })) |ready| return ready < pos;
    if (sem.symbols.items[id].kind != .import_binding) return false;
    for (m.import_bindings) |ib| {
        if (ib.kind == .namespace or ib.import_record_index >= m.import_records.len) continue;
        if (ib.local_symbol.isValid() and ib.local_symbol.semanticIndex() != @as(?u32, id)) continue;
        if (purity.purityImportLocalSemanticIndex(m, sem, ib) != id) continue;
        const record = m.import_records[ib.import_record_index];
        if (record.resolved.isNone() or record.is_external) return false;
        const source = graph.getModule(record.resolved) orelse return false;
        const exported = source.findExportBinding(ib.imported_name) orelse return false;
        if (!ib.symbol.isValid() or !ib.symbol.eql(exported.symbol)) return false;
        const target = source.exportBindingSemanticIndex(exported.*) orelse return false;
        if (self.ready.get(.{ .module = @backingInt(source.index), .symbol = target }) != 0) return false;
        const checked = @import("../chunk/cross_chunk_export.zig").checkedSymbol(a, source, exported) catch return false;
        return checked.eql(exported.symbol);
    }
    return false;
}

pub fn mark(self: *const Factories, a: Allocator, graph: *const Graph, m: *Module) ![]const u32 {
    if (!m.exports_kind.isEsm() or m.wrap_kind == .cjs) return &.{};
    const ast = &(m.ast orelse return &.{});
    const sem = &(m.semantic orelse return &.{});
    const root = ast.program() orelse return &.{};
    var calls: std.ArrayList(u32) = .empty;
    defer calls.deinit(a);
    for (ast.extra_data.items[root.data.list.start..][0..root.data.list.len], 1..) |raw, pos| {
        const node = declaration(ast, raw) orelse continue;
        if (node.tag != .variable_declaration) continue;
        const e = node.data.extra;
        var decls = ast.iterateExtraList(.{ .start = ast.readExtra(e, 1), .len = ast.readExtra(e, 2) });
        while (decls.next()) |decl| {
            const d = ast.getNode(decl).data.extra;
            const binding = ast.readExtraNode(d, 0);
            if (binding.isNone() or ast.getNode(binding).tag != .binding_identifier) continue;
            const init = ast.readExtraNode(d, 2);
            if (init.isNone()) continue;
            const call = ast.getNode(init);
            if (call.tag != .call_expression or ast.readExtra(call.data.extra, 3) != 0) continue;
            // The prepass can already have inlined a single-use arrow.
            var callee = ast.readExtraNode(call.data.extra, 0);
            if (callee.isNone()) continue;
            if (ast.getNode(callee).tag == .parenthesized_expression) callee = ast.getNode(callee).data.unary.operand;
            if (callee.isNone()) continue;
            const target = ast.getNode(callee);
            if (target.tag == .identifier_reference) {
                if (self.ready.count() == 0) continue;
                const id = symbol(sem, callee) orelse continue;
                if (!self.eligible(a, graph, m, sem, id, pos)) continue;
            } else if (!returnsClosure(ast, target)) continue;
            // The normal purity check still visits every argument.
            try calls.append(a, call.data.extra);
        }
    }
    const result = try calls.toOwnedSlice(a);
    for (result) |e| ast.extra_data.items[e + 3] |= syntax.CallFlags.is_pure;
    return result;
}
