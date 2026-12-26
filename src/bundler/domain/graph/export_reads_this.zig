//! Whether a function that a file exports can read the `this` of its call.
//!
//! `ns.f()` hands the namespace of the file to `f`. When `f` reads `this`, it can read every
//! name of the namespace, not only those that stand behind `ns.` somewhere.
const std = @import("std");
const ast_mod = @import("../../../parser/ast.zig");
const ast_walk = @import("../../../parser/ast_walk.zig");
const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const ModuleGraph = @import("graph.zig").ModuleGraph;
const Module = @import("module.zig").Module;
const ModuleIndex = @import("../types.zig").ModuleIndex;
const stmt_info = @import("../analysis/stmt_info.zig");
const ModuleStmtInfos = stmt_info.ModuleStmtInfos;

/// Not known are files outside of the bundle, CommonJS, a variable that is assigned again and a
/// value that is no function literal.
pub const Answer = enum { no, yes, unknown };

pub fn ofExport(graph: *const ModuleGraph, module: ModuleIndex, export_name: []const u8) Answer {
    var search: Search = .{ .graph = graph };
    return search.exported(module, export_name) orelse .unknown;
}

/// Whether the function can read `this`, as far as is known.
pub fn exportReadsThis(graph: *const ModuleGraph, module: ModuleIndex, export_name: []const u8) bool {
    return ofExport(graph, module, export_name) != .no;
}

/// The same for `exports.name = function () {}` in a CommonJS file.
pub fn ofCommonJsExport(graph: *const ModuleGraph, module: *const Module, infos: *const ModuleStmtInfos, export_name: []const u8) Answer {
    const fact = infos.cjsExportFactByName(export_name) orelse return .unknown;
    var search: Search = .{ .graph = graph, .statements = infos };
    if (fact.rhs_symbol) |symbol| return search.variable(module, symbol);
    const ast = if (module.ast) |*tree| tree else return .unknown;
    if (fact.kind != .assignment or fact.export_assignment_node >= ast.nodes.items.len) return .unknown;
    const assignment = ast.nodes.items[fact.export_assignment_node];
    return if (assignment.tag == .assignment_expression) search.value(module, assignment.data.binary.right) else .unknown;
}

const Search = struct {
    graph: *const ModuleGraph,
    /// Files and variables that are still looked at. Files can pass a name on in circles.
    left: u32 = 256,
    /// The statements of a CommonJS file, which only the tree shaker has.
    statements: ?*const ModuleStmtInfos = null,

    /// null: the file has no such export.
    fn exported(self: *Search, index: ModuleIndex, name: []const u8) ?Answer {
        if (self.left == 0) return .unknown;
        self.left -= 1;
        const module = self.graph.getModule(index) orelse return .unknown;
        if (!module.exports_kind.isEsm() or module.wrap_kind == .cjs) return .unknown;
        if (module.findExportBinding(name)) |binding| switch (binding.kind) {
            .local => {
                if (!binding.has_default_export_facade)
                    return self.variable(module, module.exportBindingLocalNodeSemanticIndex(binding.*) orelse return .unknown);
                const ast = if (module.ast) |*tree| tree else return .unknown;
                const statement = ast.getNode(binding.default_export_node orelse return .unknown);
                return if (statement.tag == .export_default_declaration) self.value(module, statement.data.unary.operand) else .unknown;
            },
            .re_export => return self.imported(module, binding.import_record_index, module.exportBindingLocalName(binding.*)) orelse .unknown,
            else => return .unknown,
        };
        if (std.mem.eql(u8, name, "default")) return null;
        var found: ?Answer = null;
        for (module.export_bindings) |binding| {
            if (binding.kind != .re_export_star) continue;
            const answer = self.imported(module, binding.import_record_index, name) orelse continue;
            if (answer != .no) return answer;
            found = answer;
        }
        return found;
    }

    fn imported(self: *Search, module: *const Module, record: ?u32, name: []const u8) ?Answer {
        const index = record orelse return .unknown;
        if (index >= module.import_records.len or module.import_records[index].resolved.isNone()) return .unknown;
        return self.exported(module.import_records[index].resolved, name);
    }

    fn variable(self: *Search, module: *const Module, symbol: u32) Answer {
        if (self.left == 0) return .unknown;
        self.left -= 1;
        const semantic = if (module.semantic) |*value_| value_ else return .unknown;
        const ast = if (module.ast) |*tree| tree else return .unknown;
        if (symbol >= semantic.symbols.items.len or semantic.symbols.items[symbol].write_count != 0) return .unknown;
        for (module.import_bindings) |binding| {
            const local = module.checkedImportBindingSourceSymbol(binding) catch continue;
            if (local.semanticIndex() != @as(?u32, symbol)) continue;
            if (binding.kind == .namespace) return .unknown;
            return self.imported(module, binding.import_record_index, if (binding.importsDefault()) "default" else binding.imported_name) orelse .unknown;
        }
        const infos = self.statements orelse if (module.prebuilt_stmt_info) |*value_| value_ else return .unknown;
        const statement = infos.declaredStmtBySymbol(symbol) orelse return .unknown;
        var node = infos.stmts[statement].node_idx;
        switch (ast.nodes.items[node].tag) {
            .export_named_declaration => node = ast.readExtra(ast.nodes.items[node].data.extra, 0),
            .export_default_declaration => node = @backingInt(ast.nodes.items[node].data.unary.operand),
            else => {},
        }
        if (node >= ast.nodes.items.len) return .unknown;
        const declaration = ast.nodes.items[node];
        if (declaration.tag != .variable_declaration) return self.value(module, @fromBackingInt(node));
        const start = ast.readExtra(declaration.data.extra, 1);
        for (0..ast.readExtra(declaration.data.extra, 2)) |i| {
            const declarator = ast.getNode(ast.readExtraNode(start, @intCast(i)));
            if (declarator.tag != .variable_declarator) continue;
            const name = @backingInt(ast.readExtraNode(declarator.data.extra, 0));
            if (name < semantic.symbol_ids.len and semantic.symbol_ids[name] == @as(?u32, symbol) and ast.nodes.items[name].tag == .binding_identifier)
                return self.value(module, ast.readExtraNode(declarator.data.extra, 2));
        }
        return .unknown;
    }

    fn value(self: *Search, module: *const Module, expression: NodeIndex) Answer {
        const ast = &module.ast.?;
        const index = @import("../../../transformer/es_helpers.zig").unwrapTransparentWrappersAst(ast, expression);
        if (index.isNone()) return .unknown;
        return switch (ast.getNode(index).tag) {
            .function_declaration, .function_expression => self.bodyReadsThis(module, index),
            // The `this` of the file, which is the exports object in CommonJS.
            .arrow_function_expression => if (module.exports_kind.isEsm()) .no else self.bodyReadsThis(module, index),
            // A class cannot be called.
            .class_declaration, .class_expression => .no,
            .identifier_reference => {
                const symbols = (module.semantic orelse return .unknown).symbol_ids;
                if (@backingInt(index) >= symbols.len) return .unknown;
                return self.variable(module, symbols[@backingInt(index)] orelse return .unknown);
            },
            .computed_member_expression => self.value(module, namedFunction(ast, ast.getNode(index)) orelse return .unknown),
            else => .unknown,
        };
    }

    fn bodyReadsThis(self: *Search, module: *const Module, function: NodeIndex) Answer {
        const allocator = self.graph.allocator;
        const ast = &module.ast.?;
        var open: std.ArrayList(NodeIndex) = .empty;
        defer open.deinit(allocator);
        ast_walk.pushChildren(allocator, ast, ast.getNode(function), &open) catch return .unknown;
        while (open.pop()) |index| {
            if (index.isNone()) continue;
            const node = ast.getNode(index);
            switch (node.tag) {
                .this_expression, .super_expression => return .yes,
                .function_declaration, .function_expression, .function => {},
                .method_definition => open.append(allocator, ast.readExtraNode(node.data.extra, 0)) catch return .unknown,
                .call_expression => {
                    if (isEval(ast, node)) return .yes;
                    if (!passesThisOn(module, ast, node)) {
                        ast_walk.pushChildren(allocator, ast, node, &open) catch return .unknown;
                        continue;
                    }
                    // `__async(function* () {}).call(this)`, `__generator(this, function () {})`: the function
                    // that the transform made runs with the same `this`, and only it can read that.
                    for ([_]ast_mod.Node{ node, calledObject(ast, node) orelse node }) |call| {
                        const start = ast.readExtra(call.data.extra, 1);
                        for (0..ast.readExtra(call.data.extra, 2)) |i| {
                            const argument = ast.readExtraNode(start, @intCast(i));
                            switch (ast.getNode(argument).tag) {
                                .this_expression => {},
                                .function_expression => ast_walk.pushChildren(allocator, ast, ast.getNode(argument), &open) catch return .unknown,
                                else => open.append(allocator, argument) catch return .unknown,
                            }
                        }
                    }
                },
                else => ast_walk.pushChildren(allocator, ast, node, &open) catch return .unknown,
            }
        }
        return .no;
    }
};

/// The function in `{ "default": function () {} }["default"]`, which gives it its name.
fn namedFunction(ast: *const Ast, member: ast_mod.Node) ?NodeIndex {
    const object = ast.getNode(ast.readExtraNode(member.data.extra, 0));
    if (object.tag != .object_expression or object.data.list.len != 1) return null;
    const property = ast.getNode(ast.readExtraNode(object.data.list.start, 0));
    if (property.tag != .object_property) return null;
    const name = stmt_info.plainStringLiteralValue(ast, ast.readExtraNode(member.data.extra, 1)) orelse return null;
    const key = stmt_info.plainObjectKeyName(ast, property.data.binary.left) orelse return null;
    return if (std.mem.eql(u8, name, key)) Ast.objectPropertyValue(property) else null;
}

fn isEval(ast: *const Ast, call: ast_mod.Node) bool {
    const callee = ast.getNode(ast.readExtraNode(call.data.extra, 0));
    return callee.tag == .identifier_reference and std.mem.eql(u8, ast.getText(callee.data.string_ref), "eval");
}

/// The call `f(…)` in `f(…).call(…)`.
fn calledObject(ast: *const Ast, call: ast_mod.Node) ?ast_mod.Node {
    const callee = ast.getNode(ast.readExtraNode(call.data.extra, 0));
    if (callee.tag != .static_member_expression) return null;
    const object = ast.getNode(ast.readExtraNode(callee.data.extra, 0));
    const property = ast.getNode(ast.readExtraNode(callee.data.extra, 1));
    if (object.tag != .call_expression or !std.mem.eql(u8, ast.getText(property.data.string_ref), "call")) return null;
    return object;
}

/// Is this the call of a helper that runs a lowered async function or generator with the `this` it gets?
fn passesThisOn(module: *const Module, ast: *const Ast, call: ast_mod.Node) bool {
    const helper = calledObject(ast, call) orelse call;
    const callee = ast.getNode(ast.readExtraNode(helper.data.extra, 0));
    if (callee.tag != .identifier_reference) return false;
    const name = ast.getText(callee.data.string_ref);
    for (module.import_bindings) |binding| {
        if (!binding.is_helper or !std.mem.eql(u8, binding.local_name, name)) continue;
        for ([_][]const u8{ "__async", "__generator", "__asyncGenerator" }) |known| if (std.mem.eql(u8, binding.imported_name, known)) return true;
    }
    return false;
}
