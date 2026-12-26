//! A loop body that becomes a function gets the variables of `for (let i = 0; …)` as values, so
//! what the body writes to them would be lost. The state of such a loop moves to a `var`, and
//! every iteration works on a copy, as the language defines it:
//!
//!   for (let i = 0; i < n; i++) { later(() => i); i++; }
//!   for (var _i = 0; _i < n; _i++) { let i = _i; { later(() => i); i++; } _i = i; }
const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const ast_walk = @import("../parser/ast_walk.zig");
const helpers = @import("es_helpers.zig");
const control_flow = @import("transformer/control_flow.zig");
const scopes = @import("loop_scope_producer.zig");
const NodeIndex = ast_mod.NodeIndex;
const Reference = @import("../semantic/symbol.zig").Reference;

/// The loops with a `let` that their body writes, and these variables.
pub const Written = struct {
    variables: std.AutoHashMapUnmanaged(u32, void) = .empty,
    loops: std.AutoArrayHashMapUnmanaged(NodeIndex, void) = .empty,

    pub fn deinit(self: *Written, allocator: std.mem.Allocator) void {
        self.variables.deinit(allocator);
        self.loops.deinit(allocator);
    }
};

pub fn findWritten(allocator: std.mem.Allocator, ast: *const ast_mod.Ast, node_count: usize, symbol_ids: []const ?u32, references: []const Reference) !Written {
    var result: Written = .{};
    errdefer result.deinit(allocator);
    var owners: std.AutoHashMapUnmanaged(u32, NodeIndex) = .empty;
    defer owners.deinit(allocator);
    for (ast.nodes.items[0..node_count], 0..) |node, raw| {
        if (node.tag != .for_statement) continue;
        const init = ast.readExtraNode(node.data.extra, 0);
        if (init.isNone() or ast.readExtraNode(node.data.extra, 3).isNone()) continue;
        const declaration = ast.getNode(init);
        if (declaration.tag != .variable_declaration or ast.variableDeclarationKind(declaration) != .let) continue;
        const start = ast.readExtra(declaration.data.extra, 1);
        for (0..ast.readExtra(declaration.data.extra, 2)) |offset| {
            const declarator = ast.getNode(ast.readExtraNode(start, @intCast(offset)));
            var bindings = try ast_walk.bindingIdentifiers(allocator, ast, ast.readExtraNode(declarator.data.extra, 0), .{});
            defer bindings.deinit();
            while (try bindings.next()) |binding| {
                if (@backingInt(binding) >= symbol_ids.len) continue;
                if (symbol_ids[@backingInt(binding)]) |id| try owners.put(allocator, id, @fromBackingInt(@as(u32, @intCast(raw))));
            }
        }
    }
    if (owners.count() == 0) return result;
    for (references) |reference| {
        if (!reference.flags.write or reference.flags.declare or reference.symbol_id.isNone() or reference.node_index.isNone()) continue;
        const loop = owners.get(@backingInt(reference.symbol_id)) orelse continue;
        const body = ast.getNode(ast.readExtraNode(ast.getNode(loop).data.extra, 3)).span;
        const place = ast.getNode(reference.node_index).span.start;
        if (place < body.start or place >= body.end) continue;
        try result.variables.put(allocator, @backingInt(reference.symbol_id), {});
        try result.loops.put(allocator, loop, {});
    }
    return result;
}

pub fn normalize(self: anytype) !void {
    const lower_all = self.options.unsupported.block_scoping;
    if (!self.semantic_edit_enabled or !(lower_all or self.options.unsupported.generator)) return;
    var written = try findWritten(self.allocator, self.ast, self.parser_node_count, self.symbol_ids.items, self.references);
    defer written.deinit(self.allocator);
    for (written.loops.keys()) |loop| try separate(self, loop, &written.variables, lower_all);
}

fn separate(self: anytype, loop: NodeIndex, written: *const std.AutoHashMapUnmanaged(u32, void), lower_all: bool) !void {
    const Transformer = @TypeOf(self.*);
    const BlockScoping = @import("es2015_block_scoping.zig").ES2015BlockScoping(Transformer);
    const suspension = @import("loop_await_driver.zig");
    const extra = self.ast.getNode(loop).data.extra;
    const init = self.readNodeIdx(extra, 0);
    const body = self.readNodeIdx(extra, 3);
    const loop_scope = self.outputOwnedScope(loop) orelse return;

    var bindings: std.ArrayList(NodeIndex) = .empty;
    defer bindings.deinit(self.allocator);
    try BlockScoping.collectLexicalVarBindings(self, init, &bindings);
    for (bindings.items) |binding| if (self.getSymbolIdAt(binding) == null) return;
    var names = try BlockScoping.collectLexicalVarNames(self, init);
    defer names.deinit(self.allocator);
    try BlockScoping.collectLoopBodyLexicalNames(self, body, true, &names);
    if (!BlockScoping.hasCapturedClosure(self, body, names.items)) return;
    if (!lower_all and !try suspension.hasSuspension(self, body, .await_expression) and !try suspension.hasSuspension(self, body, .yield_expression)) return;

    // The copies are initialized first in the body, and the head has a `var`: no early reads.
    if (self.lexical_tdz_plan) |plan| {
        for (bindings.items) |binding| if (plan.cells.getPtr(self.getSymbolIdAt(binding).?)) |cell| {
            cell.written = true;
        };
        _ = plan.bodies.remove(@backingInt(init));
    }

    try separateKeys(self, init);
    const span = self.ast.getNode(body).span;
    const iteration = try scopes.createBlock(self, loop_scope, span);
    const storage_scope = self.nearestVarScope(self.outputScopeParent(loop_scope));
    const target = try continueTarget(self, loop, body);
    var copies: std.ArrayList(NodeIndex) = .empty;
    defer copies.deinit(self.allocator);
    var statements: std.ArrayList(NodeIndex) = .empty;
    defer statements.deinit(self.allocator);
    try statements.appendSlice(self.allocator, &.{ .none, target });
    for (bindings.items) |binding| {
        const id = self.getSymbolIdAt(binding).?;
        const name = try self.decodedName(self.ast.getText(self.ast.getNode(binding).data.string_ref));
        const copy = try self.makeUserBinding(try self.ast.addString(name), binding);

        const prefix = try std.fmt.allocPrint(self.allocator, "_{s}", .{name});
        defer self.allocator.free(prefix);
        var counter: u32 = 0;
        const state_name = try helpers.uniqueSyntheticName(self, prefix, &counter);
        const state_span = try self.ast.addString(state_name);
        self.ast.nodes.items[@backingInt(binding)].span = state_span;
        self.ast.nodes.items[@backingInt(binding)].data.string_ref = state_span;
        const state = try self.splitOutputBindingAsVar(binding, id, storage_scope, span);
        if (self.block_rename_map == null) self.block_rename_map = .empty;
        try self.block_rename_map.?.put(self.allocator, state, state_name);
        for (0..3) |slot| try control_flow.rebindLoopStorageReferences(self, self.readNodeIdx(extra, @intCast(slot)), id, state);
        try self.relocateOutputSymbolAs(id, iteration.scope, copy);

        const symbol: @import("../semantic/symbol.zig").SymbolId = @fromBackingInt(state);
        const read = try helpers.makeExactSyntheticRef(self, state_name);
        try self.addSyntheticRefInScope(read, symbol, iteration.scope, .{ .read = true });
        try copies.append(self.allocator, try helpers.makeDeclarator(self, copy, read, span));
        if (!written.contains(id)) continue;
        const left = try helpers.makeExactSyntheticRef(self, state_name);
        try self.addSyntheticRefInScope(left, symbol, iteration.scope, .{ .write = true });
        const value = try self.makeUserRefNamedAtScope(name, copy, iteration.scope);
        try statements.append(self.allocator, try helpers.makeExprStmt(self, try helpers.makeAssignExpr(self, left, value, span, 0), span));
    }
    statements.items[0] = try helpers.makeVarDeclaration(self, copies.items, .let, span);
    try scopes.fillBlock(self, iteration.node, statements.items);
    try self.reparentGeneratedBodyScopes(loop_scope, iteration.scope, target);
    try @import("es2015_for_of.zig").ES2015ForOf(Transformer).moveLoopHead(self, target, loop_scope, iteration.scope);
    self.ast.extra_data.items[self.ast.getNode(init).data.extra] = @backingInt(ast_mod.VariableDeclarationKind.@"var");
    self.ast.extra_data.items[extra + 3] = @backingInt(iteration.node);
}

/// `{ i }` is one node for the key and the variable, and only the variable gets another name.
fn separateKeys(self: anytype, root: NodeIndex) !void {
    var pending: std.ArrayList(NodeIndex) = .empty;
    defer pending.deinit(self.allocator);
    try pending.append(self.allocator, root);
    while (pending.pop()) |index| {
        if (index.isNone()) continue;
        const node = self.ast.getNode(index);
        var children = ast_walk.children(self.ast, node);
        while (children.next()) |child| try pending.append(self.allocator, child);
        if (node.tag != .binding_property) continue;
        const key = node.data.binary.left;
        const value = if (node.data.binary.right.isNone()) key else node.data.binary.right;
        const target = if (self.ast.getNode(value).tag == .assignment_pattern) self.ast.getNode(value).data.binary.left else value;
        if (target != key) continue;
        const name = try helpers.makePropertyNameFromSpan(self, self.ast.getNode(key).data.string_ref);
        self.ast.nodes.items[@backingInt(index)].data.binary.left = name;
        self.ast.nodes.items[@backingInt(index)].data.binary.right = value;
    }
}

/// `continue` has to reach the end of the body, where the state is updated.
fn continueTarget(self: anytype, loop: NodeIndex, body: NodeIndex) !NodeIndex {
    const Item = struct { node: NodeIndex, nested: bool };
    var pending: std.ArrayList(Item) = .empty;
    defer pending.deinit(self.allocator);
    var found: std.ArrayList(NodeIndex) = .empty;
    defer found.deinit(self.allocator);
    try pending.append(self.allocator, .{ .node = body, .nested = false });
    while (pending.pop()) |item| {
        if (item.node.isNone()) continue;
        const node = self.ast.getNode(item.node);
        var nested = item.nested;
        switch (node.tag) {
            .function_expression, .function_declaration, .arrow_function_expression, .function, .method_definition, .class_declaration, .class_expression => continue,
            .for_statement, .for_in_statement, .for_of_statement, .for_await_of_statement, .while_statement, .do_while_statement => nested = true,
            .continue_statement => {
                const label = node.data.unary.operand;
                if (if (label.isNone()) !item.nested else isLabelOf(self, label, loop)) try found.append(self.allocator, item.node);
                continue;
            },
            else => {},
        }
        var children = ast_walk.children(self.ast, node);
        while (children.next()) |child| try pending.append(self.allocator, .{ .node = child, .nested = nested });
    }
    if (found.items.len == 0) return body;
    var counter: u32 = 0;
    const label = try helpers.uniqueSyntheticName(self, "_next", &counter);
    for (found.items) |index| {
        const operand = try helpers.makePropertyName(self, label);
        self.ast.nodes.items[@backingInt(index)] = .{
            .tag = .break_statement,
            .span = self.ast.getNode(index).span,
            .data = .{ .unary = .{ .operand = operand, .flags = 0 } },
        };
    }
    return self.ast.addNode(.{
        .tag = .labeled_statement,
        .span = self.ast.getNode(body).span,
        .data = .{ .binary = .{ .left = try helpers.makePropertyName(self, label), .right = body, .flags = 0 } },
    });
}

/// Labels are found from the outside, since a loop does not know its own.
fn isLabelOf(self: anytype, label: NodeIndex, loop: NodeIndex) bool {
    const name = self.ast.getText(self.ast.getNode(label).span);
    for (self.ast.nodes.items[0..self.parser_node_count]) |node| {
        if (node.tag != .labeled_statement) continue;
        if (!std.mem.eql(u8, name, self.ast.getText(self.ast.getNode(node.data.binary.left).span))) continue;
        var target = node.data.binary.right;
        while (!target.isNone() and self.ast.getNode(target).tag == .labeled_statement) target = self.ast.getNode(target).data.binary.right;
        if (target == loop) return true;
    }
    return false;
}
