//! An error in a parameter default or pattern rejects an async function's
//! promise instead of leaving the call. The lowered function evaluates its
//! parameters before it reaches `__async`, so it moves inside:
//!
//!   function f({ a }) { return __async(G).call(this) }
//!   function f(_a) { return __async(function ({ a }) { return G.call(this) }).apply(this, arguments) }
//!
//! `__async` calls its function in the promise executor. The lowered function
//! keeps its node, because other passes describe it by that node.

const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const Ast = ast_mod.Ast;
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const ast_walk = @import("../parser/ast_walk.zig");
const Kind = @import("../lexer/token.zig").Kind;
const Span = @import("../lexer/token.zig").Span;
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const es_helpers = @import("es_helpers.zig");
const Transformer = @import("transformer.zig").Transformer;
const Error = Transformer.Error;

pub fn apply(self: *Transformer, root: NodeIndex) Error!void {
    if (!self.runtime_helpers.async_helper or root.isNone()) return;
    const reachable = try ast_walk.collectReachableNodeIndicesFrom(self.allocator, self.ast, root);
    defer self.allocator.free(reachable);

    var functions: std.ArrayList(NodeIndex) = .empty;
    defer functions.deinit(self.allocator);
    for (reachable) |raw| {
        const node = self.ast.nodes.items[raw];
        if (parametersMayThrow(self.ast, node) and asyncCall(self, node) != null) try functions.append(self.allocator, @fromBackingInt(raw));
    }
    if (functions.items.len == 0) return;
    var parents = try parentEdges(self, reachable);
    defer parents.deinit(self.allocator);
    for (functions.items) |function| {
        const parent = parents.get(@backingInt(function)) orelse continue;
        const outer = try moveInsideAsync(self, function, enclosingScope(self, &parents, function));
        if (!ast_walk.replaceChild(self.ast, parent, function, outer)) std.debug.panic("lowered async function lost its parent slot", .{});
        // A nested function's parent can be the function that just moved.
        try parents.put(self.allocator, @backingInt(outer), parent);
    }
}

fn parentEdges(self: *const Transformer, reachable: []const u32) Error!std.AutoHashMapUnmanaged(u32, NodeIndex) {
    var parents: std.AutoHashMapUnmanaged(u32, NodeIndex) = .empty;
    errdefer parents.deinit(self.allocator);
    for (reachable) |raw| {
        var children = ast_walk.children(self.ast, self.ast.nodes.items[raw]);
        while (children.next()) |child| if (!child.isNone()) try parents.put(self.allocator, @backingInt(child), @fromBackingInt(raw));
    }
    return parents;
}

/// The scope the output places a function in. A lowered class member can still
/// name its source class scope as the parent.
fn enclosingScope(self: *Transformer, parents: *const std.AutoHashMapUnmanaged(u32, NodeIndex), function: NodeIndex) ScopeId {
    if (!self.semantic_edit_enabled) return .none;
    var child = function;
    while (parents.get(@backingInt(child))) |parent| {
        if (!@import("transformer/semantic_edit.zig").childSkipsOutputScope(self.ast, @backingInt(parent), @backingInt(child)))
            if (self.outputOwnedScope(parent)) |scope| return scope;
        child = parent;
    }
    return self.programScope();
}

/// Direct `eval` in a lowered async body can read `arguments` by name:
/// `__async(function* () { eval(…) }).call(this)` → `….apply(this, arguments)`.
/// Runs after parameter lowering, which can move a function's `arguments`.
pub fn forwardArgumentsToEval(self: *Transformer, root: NodeIndex) Error!void {
    if (!self.runtime_helpers.async_helper or self.options.unsupported.generator or root.isNone()) return;
    const reachable = try ast_walk.collectReachableNodeIndicesFrom(self.allocator, self.ast, root);
    defer self.allocator.free(reachable);
    const has_eval = for (reachable) |raw| {
        if (@import("static_class_capture.zig").isDirectEvalCall(self, self.ast.nodes.items[raw])) break true;
    } else false;
    if (!has_eval) return;
    var parent_edges = try parentEdges(self, reachable);
    defer parent_edges.deinit(self.allocator);
    const parents = &parent_edges;
    const Call = struct { call: NodeIndex, generator: NodeIndex };
    var calls: std.ArrayList(Call) = .empty;
    defer calls.deinit(self.allocator);
    for (reachable) |raw| {
        if (!@import("static_class_capture.zig").isDirectEvalCall(self, self.ast.nodes.items[raw])) continue;
        calls.clearRetainingCapacity();
        var node: NodeIndex = @fromBackingInt(raw);
        const function = while (parents.get(@backingInt(node))) |parent| : (node = parent) {
            switch (self.ast.getNode(parent).tag) {
                .function_declaration, .function_expression, .function, .method_definition => {},
                else => continue,
            }
            const call = generatorCall(self, parents, parent) orelse break parent;
            try calls.append(self.allocator, .{ .call = call, .generator = parent });
        } else continue;
        const owner = if (self.semantic_edit_enabled) argumentsScope(self, function) orelse continue else ScopeId.none;
        var i = calls.items.len;
        // Each generator reads the arguments of the function around its call.
        var arguments_owner = owner;
        while (i > 0) {
            i -= 1;
            const call = self.ast.getNode(calls.items[i].call);
            const member = self.ast.getNode(self.ast.readExtraNode(call.data.extra, 0));
            const list = callArguments(self.ast, calls.items[i].call);
            const generator = calls.items[i].generator;
            if (list.len == 1) {
                const use_scope = enclosingScope(self, parents, calls.items[i].call);
                const passed = try @import("transformer/semantic_edit.zig").makeNativeArgumentsRef(self, arguments_owner, use_scope, call.span);
                const values = try self.ast.addNodeList(&.{ self.ast.readExtraNode(list.start, 0), passed });
                self.ast.extra_data.items[call.data.extra + 1] = values.start;
                self.ast.extra_data.items[call.data.extra + 2] = values.len;
                self.ast.extra_data.items[member.data.extra + 1] = @backingInt(try es_helpers.makePropertyName(self, "apply"));
            }
            if (self.semantic_edit_enabled) arguments_owner = argumentsScope(self, generator) orelse break;
        }
    }
}

/// The call that runs `generator`: `__async(generator).call(this)`, or
/// `generator.call(this)` in a function that moved inside `__async`.
fn generatorCall(self: *const Transformer, parents: *const std.AutoHashMapUnmanaged(u32, NodeIndex), generator: NodeIndex) ?NodeIndex {
    if (self.ast.getNode(generator).tag != .function_expression) return null;
    var member = parents.get(@backingInt(generator)) orelse return null;
    if (self.ast.getNode(member).tag == .call_expression) {
        if (!isAsyncHelper(self, self.ast.readExtraNode(self.ast.getNode(member).data.extra, 0))) return null;
        member = parents.get(@backingInt(member)) orelse return null;
    } else if (self.ast.readExtra(self.ast.getNode(generator).data.extra, ast_mod.FunctionExtra.flags) & ast_mod.FunctionFlags.is_generator == 0) return null;
    if (self.ast.getNode(member).tag != .static_member_expression) return null;
    const call = parents.get(@backingInt(member)) orelse return null;
    return if (self.ast.getNode(call).tag == .call_expression) call else null;
}

/// The scope that holds a function's own `arguments`. Null if the function
/// declares a variable of that name.
fn argumentsScope(self: *Transformer, function: NodeIndex) ?ScopeId {
    const params = self.ast.readExtraNode(self.ast.getNode(function).data.extra, ast_mod.FunctionExtra.params);
    const body_scope = self.outputOwnedScope(function) orelse return null;
    const editor = &self.semantic_editor.?;
    for ([_]ScopeId{ body_scope, self.outputOwnedScope(params) orelse body_scope }) |scope| {
        const id = editor.scope_maps.items[scope.toIndex()].get("arguments") orelse continue;
        return if (editor.symbols.items[id].synthetic_kind == .implicit_arguments) scope else null;
    }
    return body_scope;
}

const AsyncCall = struct {
    /// `__async(G).call`
    member: NodeIndex,
    /// `__async(G)`
    helper_call: NodeIndex,
    generator: NodeIndex,
};

fn asyncCall(self: *const Transformer, function: Node) ?AsyncCall {
    const ast = self.ast;
    const body_index = ast.functionBodyBlock(function) orelse return null;
    const body = ast.getNode(body_index);
    const value = switch (body.tag) {
        .block_statement, .function_body => blk: {
            if (body.data.list.len == 0) return null;
            const last = ast.getNode(ast.readExtraNode(body.data.list.start, body.data.list.len - 1));
            if (last.tag != .return_statement) return null;
            break :blk last.data.unary.operand;
        },
        else => body_index,
    };
    if (value.isNone() or ast.getNode(value).tag != .call_expression) return null;
    const member = ast.readExtraNode(ast.getNode(value).data.extra, 0);
    if (ast.getNode(member).tag != .static_member_expression) return null;
    const helper_call = ast.readExtraNode(ast.getNode(member).data.extra, 0);
    if (ast.getNode(helper_call).tag != .call_expression) return null;
    const arguments = callArguments(ast, helper_call);
    if (arguments.len != 1 or !isAsyncHelper(self, ast.readExtraNode(ast.getNode(helper_call).data.extra, 0))) return null;
    return .{ .member = member, .helper_call = helper_call, .generator = ast.readExtraNode(arguments.start, 0) };
}

fn callArguments(ast: *const Ast, call: NodeIndex) NodeList {
    const extra = ast.getNode(call).data.extra;
    return .{ .start = ast.readExtra(extra, 1), .len = ast.readExtra(extra, 2) };
}

fn isAsyncHelper(self: *const Transformer, callee: NodeIndex) bool {
    if (callee.isNone() or self.ast.getNode(callee).tag != .identifier_reference) return false;
    if (self.semantic_edit_enabled) {
        const helper = self.runtime_helper_symbol_ids.get("__async") orelse return false;
        return self.getSymbolIdAt(callee) == @backingInt(helper);
    }
    const name = @import("../runtime_helper_names.zig").helperName("__async", self.options.minify_whitespace);
    return std.mem.eql(u8, self.ast.getText(self.ast.getNode(callee).data.string_ref), name);
}

const Parameter = struct { pattern: NodeIndex, default: NodeIndex = .none, rest: bool = false };

fn readParameter(ast: *const Ast, index: NodeIndex) Parameter {
    const node = ast.getNode(index);
    return switch (node.tag) {
        .formal_parameter => blk: {
            var inner = readParameter(ast, ast.readExtraNode(node.data.extra, ast_mod.FormalParameterExtra.pattern));
            const default = ast.readExtraNode(node.data.extra, ast_mod.FormalParameterExtra.default);
            if (!default.isNone()) inner.default = default;
            break :blk inner;
        },
        .assignment_pattern => .{ .pattern = node.data.binary.left, .default = node.data.binary.right },
        .rest_element, .spread_element, .binding_rest_element => .{ .pattern = node.data.unary.operand, .rest = true },
        else => .{ .pattern = index },
    };
}

fn parametersMayThrow(ast: *const Ast, function: Node) bool {
    switch (function.tag) {
        .function_declaration, .function_expression, .arrow_function_expression, .method_definition => {},
        else => return false,
    }
    var it = ast.iterateExtraList(ast.functionParamsList(function));
    while (it.next()) |index| {
        const parameter = readParameter(ast, index);
        if (ast.getNode(parameter.pattern).tag != .binding_identifier) return true;
        if (!parameter.default.isNone() and !isConstant(ast, parameter.default)) return true;
    }
    return false;
}

fn isConstant(ast: *const Ast, index: NodeIndex) bool {
    const node = ast.getNode(index);
    return switch (node.tag) {
        .numeric_literal, .bigint_literal, .string_literal, .boolean_literal, .null_literal, .regexp_literal => true,
        .function_expression, .arrow_function_expression => true,
        .array_expression, .object_expression => node.data.list.len == 0,
        .parenthesized_expression => isConstant(ast, node.data.unary.operand),
        .unary_expression => switch (@as(Kind, @fromBackingInt(@as(u8, @truncate(ast.readExtra(node.data.extra, 1)))))) {
            .minus, .kw_void, .bang => isConstant(ast, ast.readExtraNode(node.data.extra, 0)),
            else => false,
        },
        else => false,
    };
}

/// Returns the function that takes the lowered function's place.
fn moveInsideAsync(self: *Transformer, inner: NodeIndex, enclosing: ScopeId) Error!NodeIndex {
    const source = self.ast.getNode(inner);
    const span = source.span;
    const call = asyncCall(self, source).?;
    const parameters = self.ast.functionParamsList(source);
    const outer = try self.ast.addNode(source);

    const scope = if (self.semantic_edit_enabled) blk: {
        const body_scope = self.outputOwnedScope(inner) orelse std.debug.panic("lowered async function has no scope", .{});
        const parameter_node = self.ast.readExtraNode(source.data.extra, if (source.tag == .arrow_function_expression) 0 else 1);
        const top = self.outputOwnedScope(parameter_node) orelse body_scope;
        // A function expression's name lives in a block of its own.
        var parent = enclosing;
        if (source.tag == .function_expression) {
            const name = self.ast.readExtraNode(source.data.extra, ast_mod.FunctionExtra.name);
            const name_scope = self.outputScopeParent(top);
            if (!name.isNone()) if (self.getSymbolIdAt(name)) |symbol| if (self.semantic_editor.?.symbols.items[symbol].scope_id == name_scope) {
                if (self.outputScopeParent(name_scope) != enclosing) try self.reparentGeneratedScope(name_scope, enclosing);
                parent = name_scope;
            };
        }
        const created = try self.addGeneratedFunctionScope(parent, outer);
        try self.reparentGeneratedScope(top, created);
        break :blk created;
    } else ScopeId.none;

    // The `length` of a function counts the parameters before the first
    // default or rest.
    var length: u32 = 0;
    while (length < parameters.len) : (length += 1) {
        const parameter = readParameter(self.ast, self.ast.readExtraNode(parameters.start, length));
        if (parameter.rest or !parameter.default.isNone()) break;
    }

    // Reuse the helper call. The lowered body keeps the bare generator call.
    self.ast.extra_data.items[self.ast.getNode(call.member).data.extra] = @backingInt(call.generator);
    const helper = self.ast.readExtraNode(self.ast.getNode(call.helper_call).data.extra, 0);
    if (self.semantic_edit_enabled) try self.relocateRuntimeHelperRef(helper, scope);
    const function = try self.ast.addNodeList(&.{inner});
    self.ast.extra_data.items[self.ast.getNode(call.helper_call).data.extra + 1] = function.start;
    self.ast.extra_data.items[self.ast.getNode(call.helper_call).data.extra + 2] = function.len;

    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);
    if (source.tag == .arrow_function_expression) {
        // An arrow has no `arguments`, so its parameters are passed on by name.
        var values: std.ArrayList(NodeIndex) = .empty;
        defer values.deinit(self.allocator);
        const has_more = length < parameters.len;
        for (0..length + @intFromBool(has_more)) |i| {
            const parameter = try addParameter(self, scope, span);
            const is_rest = i == length;
            try self.scratch.append(self.allocator, if (is_rest) try self.ast.addNode(.{ .tag = .rest_element, .span = span, .data = .{ .unary = .{ .operand = parameter.binding, .flags = 0 } } }) else parameter.binding);
            try values.append(self.allocator, if (is_rest) try self.ast.addNode(.{ .tag = .spread_element, .span = span, .data = .{ .unary = .{ .operand = parameter.read, .flags = 0 } } }) else parameter.read);
        }
        const formals = try self.ast.addFormalParameters(try self.ast.addNodeList(self.scratch.items[scratch_top..]), span);
        const result = try es_helpers.makeCallExpr(self, call.helper_call, values.items, span);
        const flags = self.ast.readExtra(source.data.extra, ast_mod.ArrowExtra.flags);
        self.ast.nodes.items[@backingInt(outer)].data.extra = try self.ast.addExtras(&.{ @backingInt(formals), @backingInt(result), flags });
        return outer;
    }

    for (0..length) |_| try self.scratch.append(self.allocator, (try addParameter(self, scope, span)).binding);
    const formals = try self.ast.addFormalParameters(try self.ast.addNodeList(self.scratch.items[scratch_top..]), span);
    const forward = try es_helpers.makeStaticMember(self, call.helper_call, try es_helpers.makePropertyName(self, "apply"), span);
    const result = try es_helpers.makeCallExpr(self, forward, &.{
        try es_helpers.makeThisExpr(self, span),
        try @import("transformer/semantic_edit.zig").makeNativeArgumentsRef(self, scope, scope, span),
    }, span);
    const statement = try self.ast.addNode(.{ .tag = .return_statement, .span = span, .data = .{ .unary = .{ .operand = result, .flags = 0 } } });
    const body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = try self.ast.addNodeList(&.{statement}) } });

    // Name, key, flags and decorators stay with the function that callers see.
    var slots: [6]u32 = undefined;
    const slot_count: usize = if (source.tag == .method_definition) 6 else 5;
    for (0..slot_count) |i| slots[i] = self.ast.readExtra(source.data.extra, @intCast(i));
    slots[1] = @backingInt(formals);
    slots[2] = @backingInt(body);
    self.ast.nodes.items[@backingInt(outer)].data.extra = try self.ast.addExtras(slots[0..slot_count]);
    const extra = self.ast.extra_data.items[source.data.extra..];
    extra[ast_mod.FunctionExtra.name] = @backingInt(NodeIndex.none);
    extra[ast_mod.FunctionExtra.flags] = 0;
    extra[ast_mod.FunctionExtra.return_type] = @backingInt(NodeIndex.none);
    self.ast.nodes.items[@backingInt(inner)].tag = .function_expression;
    return outer;
}

const NewParameter = struct { binding: NodeIndex, read: NodeIndex };

fn addParameter(self: *Transformer, scope: ScopeId, span: Span) Error!NewParameter {
    const name = try es_helpers.makeTempVarSpan(self);
    es_helpers.consumeTempVarSpan(self, name);
    const binding = try es_helpers.makeSyntheticBinding(self, name);
    const read = try es_helpers.makeExactSyntheticRefFromSpan(self, name);
    if (try self.declareSyntheticInScope(binding, span, .parameter, scope)) |symbol| {
        es_helpers.markStandaloneLateSyntheticTemp(self, symbol, scope);
        try self.addSyntheticRefInScope(read, symbol, scope, .{ .read = true });
    }
    return .{ .binding = binding, .read = read };
}
