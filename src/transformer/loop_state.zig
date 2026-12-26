//! A loop body that becomes a function gets the variables of `for (let i = 0; …)` as values, so
//! what the body writes to them would be lost. The state of such a loop moves to a `var`, and
//! every iteration works on a copy, as the language defines it:
//!
//!   for (let i = 0; i < n; i++) { later(() => i); i++; }
//!   for (var _i = 0; _i < n; _i++) { let i = _i; { later(() => i); i++; } _i = i; }
//!
//! A function in the condition or behind it keeps the variables of an iteration, too. That part of
//! the head runs in the body then, where every iteration starts with it:
//!
//!   for (let i = 0; i < n; later(() => i), i++) work(i);
//!   for (var _i = 0, _first = true; ; ) {
//!     let i = _i;
//!     if (_first) _first = false; else later(() => i), i++;
//!     if (!(i < n)) break;
//!     work(i);
//!     _i = i;
//!   }
//!
//! A function in the first part keeps variables that no iteration changes:
//!
//!   for (let i = 0, read = () => i; i < n; i++) work(read, i);
//!   { let i = 0, read = () => i; for (let _i = i; _i < n; _i++) work(read, _i); }
const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const ast_walk = @import("../parser/ast_walk.zig");
const helpers = @import("es_helpers.zig");
const control_flow = @import("transformer/control_flow.zig");
const block_scoping = @import("es2015_block_scoping.zig");
const lexical_tdz = @import("lexical_tdz.zig");
const scopes = @import("loop_scope_producer.zig");
const NodeIndex = ast_mod.NodeIndex;
const Reference = @import("../semantic/symbol.zig").Reference;

/// Parts of `for (initial; condition; update) body`.
pub const Parts = packed struct(u4) {
    initial: bool = false,
    condition: bool = false,
    update: bool = false,
    body: bool = false,

    fn any(self: Parts) bool {
        return self != Parts{};
    }
};

/// The loops with a `let` that is written, where a function in the head may read it or the body
/// writes it.
pub const Written = struct {
    /// The parts that write a variable.
    variables: std.AutoHashMapUnmanaged(u32, Parts) = .empty,
    /// The parts of the head with a function that uses such a variable.
    loops: std.AutoArrayHashMapUnmanaged(NodeIndex, Parts) = .empty,
    /// The variables that loops got for those of their first part.
    copies: std.AutoHashMapUnmanaged(u32, void) = .empty,

    pub fn deinit(self: *Written, allocator: std.mem.Allocator) void {
        self.variables.deinit(allocator);
        self.loops.deinit(allocator);
        self.copies.deinit(allocator);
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
    var changing: std.AutoArrayHashMapUnmanaged(NodeIndex, void) = .empty;
    defer changing.deinit(allocator);
    for (references) |reference| {
        if (!reference.flags.write or reference.flags.declare or reference.symbol_id.isNone() or reference.node_index.isNone()) continue;
        const loop = owners.get(@backingInt(reference.symbol_id)) orelse continue;
        const part = partOf(ast, loop, ast.getNode(reference.node_index).span.start);
        const parts = try result.variables.getOrPutValue(allocator, @backingInt(reference.symbol_id), .{});
        parts.value_ptr.* = @bitCast(@as(u4, @bitCast(parts.value_ptr.*)) | @as(u4, @bitCast(part)));
        try changing.put(allocator, loop, {});
        if (part.body) _ = try result.loops.getOrPutValue(allocator, loop, .{});
    }
    var stack: std.ArrayList(HeadNode) = .empty;
    defer stack.deinit(allocator);
    for (changing.keys()) |loop| {
        const extra = ast.getNode(loop).data.extra;
        const functions: Parts = .{
            .initial = try hasFunctionWith(allocator, ast, ast.readExtraNode(extra, 0), symbol_ids, loop, &owners, &result, &stack),
            .condition = try hasFunctionWith(allocator, ast, ast.readExtraNode(extra, 1), symbol_ids, loop, &owners, &result, &stack),
            .update = try hasFunctionWith(allocator, ast, ast.readExtraNode(extra, 2), symbol_ids, loop, &owners, &result, &stack),
        };
        if (functions.any()) try result.loops.put(allocator, loop, functions);
    }
    return result;
}

fn partOf(ast: *const ast_mod.Ast, loop: NodeIndex, place: u32) Parts {
    const extra = ast.getNode(loop).data.extra;
    if (place >= ast.getNode(ast.readExtraNode(extra, 3)).span.start) return .{ .body = true };
    if (place < ast.getNode(ast.readExtraNode(extra, 0)).span.end) return .{ .initial = true };
    const update = ast.readExtraNode(extra, 2);
    if (!update.isNone() and place >= ast.getNode(update).span.start) return .{ .update = true };
    return .{ .condition = true };
}

const HeadNode = struct { node: NodeIndex, in_function: bool };

/// Whether a function inside of `root` uses one of the written variables of `loop`. It reads them
/// by name if it calls `eval`.
fn hasFunctionWith(
    allocator: std.mem.Allocator,
    ast: *const ast_mod.Ast,
    root: NodeIndex,
    symbol_ids: []const ?u32,
    loop: NodeIndex,
    owners: *const std.AutoHashMapUnmanaged(u32, NodeIndex),
    written: *const Written,
    stack: *std.ArrayList(HeadNode),
) !bool {
    stack.clearRetainingCapacity();
    try stack.append(allocator, .{ .node = root, .in_function = false });
    while (stack.pop()) |item| {
        if (item.node.isNone()) continue;
        const node = ast.getNode(item.node);
        if (item.in_function) {
            if (@import("static_class_capture.zig").isDirectEvalCall(.{ .ast = ast }, node)) return true;
            if ((node.tag == .identifier_reference or node.tag == .assignment_target_identifier) and @backingInt(item.node) < symbol_ids.len)
                if (symbol_ids[@backingInt(item.node)]) |id| {
                    if (owners.get(id) == loop and written.variables.contains(id)) return true;
                };
        }
        var children = ast_walk.children(ast, node);
        while (children.next()) |child| {
            if (@backingInt(child) >= ast.nodes.items.len) continue;
            try stack.append(allocator, .{ .node = child, .in_function = block_scoping.childRunsLater(ast, item.node, child, item.in_function) });
        }
    }
    return false;
}

pub fn normalize(self: anytype) !void {
    const lower_all = self.options.unsupported.block_scoping;
    if (!self.semantic_edit_enabled or !(lower_all or self.options.unsupported.generator)) return;
    var written = try findWritten(self.allocator, self.ast, self.parser_node_count, self.symbol_ids.items, self.references);
    defer written.deinit(self.allocator);
    for (written.loops.keys(), written.loops.values()) |loop, functions| {
        if (functions.any() and !lower_all and !try suspends(self, loop)) continue;
        if (functions.initial) try separateInitial(self, loop, &written);
        try separate(self, loop, functions, &written, lower_all);
    }
}

fn suspends(self: anytype, root: NodeIndex) !bool {
    const suspension = @import("loop_await_driver.zig");
    return try suspension.hasSuspension(self, root, .await_expression) or try suspension.hasSuspension(self, root, .yield_expression);
}

fn separateInitial(self: anytype, loop: NodeIndex, written: *Written) !void {
    const Transformer = @TypeOf(self.*);
    const BlockScoping = block_scoping.ES2015BlockScoping(Transformer);
    const extra = self.ast.getNode(loop).data.extra;
    const init = self.readNodeIdx(extra, 0);
    const loop_scope = self.outputOwnedScope(loop) orelse return;
    const outer_scope = self.outputScopeParent(loop_scope);

    var bindings: std.ArrayList(NodeIndex) = .empty;
    defer bindings.deinit(self.allocator);
    try BlockScoping.collectLexicalVarBindings(self, init, &bindings);
    for (bindings.items) |binding| if (self.getSymbolIdAt(binding) == null) return;

    // A label stays directly in front of its loop. Outer labels have the higher index.
    var statement = loop;
    for (self.ast.nodes.items[0..self.parser_node_count], 0..) |node, raw| {
        if (node.tag == .labeled_statement and node.data.binary.right == statement) statement = @fromBackingInt(@as(u32, @intCast(raw)));
    }
    const span = self.ast.getNode(init).span;
    // The head stays the declaration that the source has at this place.
    const first = try self.ast.addNode(self.ast.getNode(init));
    const block = try scopes.createBlock(self, outer_scope, span);
    for (0..self.ast.nodes.items.len) |raw| _ = BlockScoping.replaceChild(self, @fromBackingInt(@as(u32, @intCast(raw))), statement, block.node);
    // Functions of the first part leave the scope of the loop before that moves into the block, too.
    try self.reparentGeneratedBodyScopes(loop_scope, block.scope, first);
    try self.reparentGeneratedBodyScopes(outer_scope, block.scope, statement);
    for (bindings.items) |binding| try self.relocateOutputSymbolAs(self.getSymbolIdAt(binding).?, block.scope, binding);
    try scopes.moveExpression(self, first, loop_scope, block.scope);
    try lexical_tdz.moveBody(self, init, block.node);

    for (1..4) |slot| try keepFunctionNames(self, self.readNodeIdx(extra, @intCast(slot)), bindings.items, written);

    var copies: std.ArrayList(NodeIndex) = .empty;
    defer copies.deinit(self.allocator);
    for (bindings.items) |binding| {
        const id = self.getSymbolIdAt(binding).?;
        var parts = written.variables.get(id) orelse continue;
        const source = self.ast.getNode(binding);
        const name = try self.decodedName(self.ast.getText(source.data.string_ref));
        const copy_name = try stateName(self, name);
        const copy = try helpers.makeExactSyntheticBinding(self, copy_name);
        // Uses are found by the name they have in the source.
        self.ast.nodes.items[@backingInt(copy)].span = source.span;
        const copy_id = @backingInt((try self.declareSyntheticInScope(copy, span, .variable_let, loop_scope)).?);
        if (self.block_rename_map == null) self.block_rename_map = .empty;
        try self.block_rename_map.?.put(self.allocator, copy_id, copy_name);
        for (1..4) |slot| try control_flow.rebindLoopStorageReferences(self, self.readNodeIdx(extra, @intCast(slot)), id, copy_id);
        try lexical_tdz.forgetReads(self, id, copy_id);
        parts.initial = false;
        try written.variables.put(self.allocator, copy_id, parts);
        try written.copies.put(self.allocator, copy_id, {});
        const value = try self.makeUserRefNamedAtScope(name, binding, loop_scope);
        try copies.append(self.allocator, try helpers.makeDeclarator(self, copy, value, span));
    }
    self.ast.nodes.items[@backingInt(init)] = self.ast.getNode(try helpers.makeVarDeclaration(self, copies.items, .let, span));
    try scopes.fillBlock(self, block.node, &.{ first, statement });
}

/// Functions and classes without a name take the one of their variable, which is about to change.
fn keepFunctionNames(self: anytype, root: NodeIndex, bindings: []const NodeIndex, written: *const Written) !void {
    var renamed: @import("block_rename_table.zig").Table = .empty;
    defer renamed.deinit(self.allocator);
    for (bindings) |binding| {
        const id = self.getSymbolIdAt(binding).?;
        if (!written.copies.contains(id)) try renamed.put(self.allocator, id, {});
    }
    try @import("parameter_environment.zig").collectInferredNamesIn(self, root, &renamed);
}

fn stateName(self: anytype, name: []const u8) ![]const u8 {
    const prefix = try std.fmt.allocPrint(self.allocator, "_{s}", .{name});
    defer self.allocator.free(prefix);
    var counter: u32 = 0;
    return helpers.uniqueSyntheticName(self, prefix, &counter);
}

fn separate(self: anytype, loop: NodeIndex, functions: Parts, written: *const Written, lower_all: bool) !void {
    const Transformer = @TypeOf(self.*);
    const BlockScoping = block_scoping.ES2015BlockScoping(Transformer);
    const extra = self.ast.getNode(loop).data.extra;
    const init = self.readNodeIdx(extra, 0);
    const body = self.readNodeIdx(extra, 3);
    const loop_scope = self.outputOwnedScope(loop) orelse return;
    // The condition comes behind the update.
    const inside: Parts = .{ .condition = functions.condition or functions.update, .update = functions.update, .body = true };

    var bindings: std.ArrayList(NodeIndex) = .empty;
    defer bindings.deinit(self.allocator);
    try BlockScoping.collectLexicalVarBindings(self, init, &bindings);
    var changes = false;
    for (bindings.items) |binding| {
        const id = self.getSymbolIdAt(binding) orelse return;
        changes = changes or changedIn(written, id, inside);
    }
    if (!inside.condition) {
        if (!changes) return;
        var names = try BlockScoping.collectLexicalVarNames(self, init);
        defer names.deinit(self.allocator);
        try BlockScoping.collectLoopBodyLexicalNames(self, body, true, &names);
        if (!BlockScoping.hasCapturedClosure(self, body, names.items)) return;
        if (!lower_all and !try suspends(self, body)) return;
    }

    try separateKeys(self, init);
    for (0..3) |slot| if (inHead(inside, slot)) try keepFunctionNames(self, self.readNodeIdx(extra, @intCast(slot)), bindings.items, written);
    const span = self.ast.getNode(body).span;
    const iteration = try scopes.createBlock(self, loop_scope, span);
    const storage_scope = self.nearestVarScope(self.outputScopeParent(loop_scope));
    var copies: std.ArrayList(NodeIndex) = .empty;
    defer copies.deinit(self.allocator);
    var states: std.ArrayList(NodeIndex) = .empty;
    defer states.deinit(self.allocator);
    var statements: std.ArrayList(NodeIndex) = .empty;
    defer statements.deinit(self.allocator);
    try statements.append(self.allocator, .none);
    if (inside.update) try statements.append(self.allocator, try updateStatement(self, init, self.readNodeIdx(extra, 2), storage_scope, iteration.scope));
    if (inside.condition and !self.readNodeIdx(extra, 1).isNone()) try statements.append(self.allocator, try conditionStatement(self, self.readNodeIdx(extra, 1)));
    try statements.append(self.allocator, if (changes) try continueTarget(self, loop, body) else body);
    const moved = statements.items.len;
    for (bindings.items) |binding| {
        const id = self.getSymbolIdAt(binding).?;
        const name = try self.decodedName(self.ast.getText(self.ast.getNode(binding).span));
        const copy = try self.makeUserBinding(try self.ast.addString(name), binding);

        const source_name = self.ast.getNode(binding).span;
        const state_name = try stateName(self, name);
        const state_span = try self.ast.addString(state_name);
        self.ast.nodes.items[@backingInt(binding)].span = state_span;
        self.ast.nodes.items[@backingInt(binding)].data.string_ref = state_span;
        const state = try self.splitOutputBindingAsVar(binding, id, storage_scope, span);
        if (self.block_rename_map == null) self.block_rename_map = .empty;
        // The copy of the body can have the name of the source again.
        if (written.copies.contains(id)) _ = self.block_rename_map.?.remove(id);
        try self.block_rename_map.?.put(self.allocator, state, state_name);
        for (0..3) |slot| if (inHead(inside, slot))
            try control_flow.rebindLoopStorageReferences(self, self.readNodeIdx(extra, @intCast(slot)), id, state);
        try lexical_tdz.splitHeader(self, init, id, state, source_name);
        try self.relocateOutputSymbolAs(id, iteration.scope, copy);

        const symbol: @import("../semantic/symbol.zig").SymbolId = @fromBackingInt(state);
        const read = try helpers.makeExactSyntheticRef(self, state_name);
        try self.addSyntheticRefInScope(read, symbol, iteration.scope, .{ .read = true });
        try copies.append(self.allocator, try helpers.makeDeclarator(self, copy, read, span));
        if (!changedIn(written, id, inside)) continue;
        const left = try helpers.makeExactSyntheticRef(self, state_name);
        try self.addSyntheticRefInScope(left, symbol, iteration.scope, .{ .write = true });
        const value = try self.makeUserRefNamedAtScope(name, copy, iteration.scope);
        try statements.append(self.allocator, try helpers.makeExprStmt(self, try helpers.makeAssignExpr(self, left, value, span, 0), span));
    }
    statements.items[0] = try helpers.makeVarDeclaration(self, copies.items, .let, span);
    try scopes.fillBlock(self, iteration.node, statements.items);
    for (statements.items[1..moved]) |statement| {
        try self.reparentGeneratedBodyScopes(loop_scope, iteration.scope, statement);
        try @import("es2015_for_of.zig").ES2015ForOf(Transformer).moveLoopHead(self, statement, loop_scope, iteration.scope);
    }
    self.ast.extra_data.items[self.ast.getNode(init).data.extra] = @backingInt(ast_mod.VariableDeclarationKind.@"var");
    if (inside.condition) self.ast.extra_data.items[extra + 1] = @backingInt(NodeIndex.none);
    if (inside.update) self.ast.extra_data.items[extra + 2] = @backingInt(NodeIndex.none);
    self.ast.extra_data.items[extra + 3] = @backingInt(iteration.node);
}

/// Whether the part `slot` of the loop stays there, next to the state.
fn inHead(inside: Parts, slot: usize) bool {
    return !(slot == 1 and inside.condition) and !(slot == 2 and inside.update);
}

fn changedIn(written: *const Written, id: u32, parts: Parts) bool {
    const changed = written.variables.get(id) orelse return false;
    return @as(u4, @bitCast(changed)) & @as(u4, @bitCast(parts)) != 0;
}

/// `if (_first) _first = false; else update;`, and `_first = true` in the declaration `init`.
fn updateStatement(self: anytype, init: NodeIndex, update: NodeIndex, storage_scope: @import("../semantic/scope.zig").ScopeId, scope: @import("../semantic/scope.zig").ScopeId) !NodeIndex {
    const span = self.ast.getNode(update).span;
    var counter: u32 = 0;
    const name = try helpers.uniqueSyntheticName(self, "_first", &counter);
    const binding = try helpers.makeExactSyntheticBinding(self, name);
    const id = (try self.declareSyntheticInScope(binding, span, .variable_var, storage_scope)).?;

    var declarators: std.ArrayList(NodeIndex) = .empty;
    defer declarators.deinit(self.allocator);
    const extra = self.ast.getNode(init).data.extra;
    const start = self.readU32(extra, 1);
    for (0..self.readU32(extra, 2)) |offset| try declarators.append(self.allocator, self.ast.readExtraNode(start, @intCast(offset)));
    try declarators.append(self.allocator, try helpers.makeDeclarator(self, binding, try helpers.makeBoolLiteral(self, true), span));
    const list = try self.ast.addNodeList(declarators.items);
    self.ast.extra_data.items[extra + 1] = list.start;
    self.ast.extra_data.items[extra + 2] = list.len;

    const read = try helpers.makeExactSyntheticRef(self, name);
    try self.addSyntheticRefInScope(read, id, scope, .{ .read = true });
    const target = try helpers.makeExactSyntheticRef(self, name);
    try self.addSyntheticRefInScope(target, id, scope, .{ .write = true });
    return self.ast.addNode(.{
        .tag = .if_statement,
        .span = span,
        .data = .{ .ternary = .{
            .a = read,
            .b = try helpers.makeExprStmt(self, try helpers.makeAssignExpr(self, target, try helpers.makeBoolLiteral(self, false), span, 0), span),
            .c = try helpers.makeExprStmt(self, update, span),
        } },
    });
}

/// `if (!condition) break;`
fn conditionStatement(self: anytype, condition: NodeIndex) !NodeIndex {
    const span = self.ast.getNode(condition).span;
    return self.ast.addNode(.{
        .tag = .if_statement,
        .span = span,
        .data = .{ .ternary = .{
            .a = try helpers.makeUnaryNot(self, condition, span),
            .b = try self.ast.addNode(.{ .tag = .break_statement, .span = span, .data = .{ .unary = .{ .operand = .none, .flags = 0 } } }),
            .c = .none,
        } },
    });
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
