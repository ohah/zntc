//! Direct `eval` can read `arguments` by name. Lowering an async function or a
//! generator moves its body into a generated function, which has `arguments` of
//! its own. Runs after parameter lowering, once every body is in its final place.
//!
//! Sloppy code can declare the name again next to the `eval`:
//!
//!   function f() { return __async(function* () { return eval("arguments") }).call(this) }
//!   function f() { var _a = arguments; return __async(function* () { var arguments = _a; … }).call(this) }
//!
//! Strict code cannot. There a generator is called with the function's own
//! arguments. An ES5 state callback or a lowered arrow has other arguments, so
//! that target gets a warning.
//!
//! `eval` in an arrow can also read `this`. A lowered arrow is bound to it.

const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const ast_mod = @import("../parser/ast.zig");
const NodeIndex = ast_mod.NodeIndex;
const ast_walk = @import("../parser/ast_walk.zig");
const Span = @import("../lexer/token.zig").Span;
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const SymbolId = @import("../semantic/symbol.zig").SymbolId;
const es_helpers = @import("es_helpers.zig");
const async_functions = @import("async_parameter_rejection.zig");
const semantic_edit = @import("transformer/semantic_edit.zig");
const Transformer = @import("transformer.zig").Transformer;
const Error = Transformer.Error;
const Parents = std.AutoHashMapUnmanaged(u32, NodeIndex);

/// A function whose code belongs to the function around it: a generated one, or
/// a lowered arrow.
const Moved = struct {
    function: NodeIndex,
    /// `….call(this)`. None for the callback of `__generator` and for an arrow.
    call: NodeIndex = .none,
};

/// The names that the code of an `eval` may read.
const Reads = struct {
    arguments: bool = true,
    this: bool = true,
    /// No code can pass this on, so only text that names it gets a warning.
    new_target: bool = false,
};

const Alias = struct { name: Span, symbol: SymbolId };

pub fn apply(self: *Transformer, root: NodeIndex) Error!void {
    if (!self.semantic_edit_enabled or root.isNone() or
        (!self.runtime_helpers.async_helper and !self.runtime_helpers.generator and !self.options.unsupported.arrow)) return;
    const reachable = try ast_walk.collectReachableNodeIndicesFrom(self.allocator, self.ast, root);
    defer self.allocator.free(reachable);
    const Eval = struct { call: NodeIndex, reads: Reads };
    var calls: std.ArrayList(Eval) = .empty;
    defer calls.deinit(self.allocator);
    for (reachable) |raw| {
        const node: NodeIndex = @fromBackingInt(raw);
        if (!@import("static_class_capture.zig").isDirectEvalCall(self, self.ast.getNode(node))) continue;
        const reads = try codeReads(self, node);
        if (reads.arguments or reads.this or reads.new_target) try calls.append(self.allocator, .{ .call = node, .reads = reads });
    }
    if (calls.items.len == 0) return;
    _ = try semantic_edit.editorFor(self);

    var parents = try async_functions.parentEdges(self, reachable);
    defer parents.deinit(self.allocator);
    var aliases: std.AutoHashMapUnmanaged(u32, Alias) = .empty;
    defer aliases.deinit(self.allocator);
    var bound: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer bound.deinit(self.allocator);
    var moved: std.ArrayList(Moved) = .empty;
    defer moved.deinit(self.allocator);
    for (calls.items) |call| {
        moved.clearRetainingCapacity();
        const source_function = try sourceFunction(self, &parents, call.call, &moved);
        if (call.reads.this) for (moved.items) |item| {
            if (!item.call.isNone() or !isLoweredArrow(self, item.function)) continue;
            if (!(try bound.getOrPut(self.allocator, @backingInt(item.function))).found_existing) try bindThis(self, &parents, item.function);
        };
        const source = source_function orelse continue;
        if (moved.items.len != 0 and call.reads.new_target) self.used_unsupported_lowered_eval_new_target = true;
        if (moved.items.len == 0 or !call.reads.arguments) continue;
        const inner = moved.items[0].function;
        const scope = self.outputOwnedScope(inner) orelse continue;
        const editor = &self.semantic_editor.?;
        if (!editor.scopes.items[scope.toIndex()].is_strict) {
            // Another `eval` in this function came first, or the code has a
            // variable of that name.
            if (editor.scope_maps.items[scope.toIndex()].contains("arguments")) continue;
            const slot = try aliases.getOrPut(self.allocator, @backingInt(source));
            if (!slot.found_existing) slot.value_ptr.* = try nameArguments(self, source);
            try declareArguments(self, inner, scope, slot.value_ptr.*);
            continue;
        }
        const has_other_arguments = for (moved.items) |item| {
            if (item.call.isNone()) break true;
        } else false;
        if (has_other_arguments)
            self.used_unsupported_lowered_eval_arguments = true
        else
            try forwardArguments(self, &parents, source, moved.items);
    }
}

/// Code known at build time reads only the names it mentions.
fn codeReads(self: *Transformer, call: NodeIndex) Error!Reads {
    const none: Reads = .{ .arguments = false, .this = false };
    const list = async_functions.callArguments(self.ast, call);
    if (list.len == 0) return none;
    const argument = self.ast.readExtraNode(list.start, 0);
    switch (self.ast.getNode(argument).tag) {
        // `eval` returns a value that is not a string as it is.
        .numeric_literal, .bigint_literal, .boolean_literal, .null_literal, .regexp_literal, .array_expression, .object_expression, .function_expression, .arrow_function_expression, .class_expression => return none,
        else => {},
    }
    const code = try es_helpers.staticStringExpressionValue(self, argument, 0) orelse return .{};
    defer self.allocator.free(code);
    if (std.mem.indexOf(u8, code, "eval") != null) return .{};
    return .{
        .arguments = std.mem.indexOf(u8, code, "arguments") != null,
        .this = std.mem.indexOf(u8, code, "this") != null,
        .new_target = std.mem.indexOf(u8, code, "new.target") != null,
    };
}

/// A function expression that was an arrow in the source.
pub fn isLoweredArrow(self: *Transformer, function: NodeIndex) bool {
    if (self.async_parameter_wrappers.get(@backingInt(function))) |was_arrow| return was_arrow;
    if (self.ast.getNode(function).tag != .function_expression) return false;
    const scope = self.outputOwnedScope(function) orelse return false;
    for (self.semantic_editor.?.scope_history.source_owners) |binding|
        if (binding.scope == scope and binding.owner.tag == .arrow_function_expression) return true;
    return false;
}

/// A function that no function in the source stands for.
fn isGenerated(self: *Transformer, function: NodeIndex) bool {
    if (self.async_parameter_wrappers.contains(@backingInt(function))) return false;
    const scope = self.outputOwnedScope(function) orelse return true;
    return scope.toIndex() >= self.semantic_editor.?.scope_history.source_scopes.len;
}

/// `function () { … }` → `function () { … }.bind(this)`
fn bindThis(self: *Transformer, parents: *Parents, arrow: NodeIndex) Error!void {
    const parent = parents.get(@backingInt(arrow)) orelse return;
    const span = self.ast.getNode(arrow).span;
    const member = try es_helpers.makeStaticMember(self, arrow, try es_helpers.makePropertyName(self, "bind"), span);
    const bound = try es_helpers.makeCallExpr(self, member, &.{try es_helpers.makeThisExpr(self, span)}, span);
    if (!ast_walk.replaceChild(self.ast, parent, arrow, bound)) return giveUp(self, "lowered arrow lost its parent slot", .{});
    try parents.put(self.allocator, @backingInt(arrow), member);
    try parents.put(self.allocator, @backingInt(member), bound);
    try parents.put(self.allocator, @backingInt(bound), parent);
}

/// The source function whose `arguments` the code at `node` means, and the
/// generated functions between them, innermost first.
fn sourceFunction(self: *Transformer, parents: *const Parents, start: NodeIndex, moved: *std.ArrayList(Moved)) Error!?NodeIndex {
    var node = start;
    while (parents.get(@backingInt(node))) |parent| : (node = parent) {
        switch (self.ast.getNode(parent).tag) {
            .function_declaration, .function_expression, .function, .method_definition => {},
            else => continue,
        }
        const in_callback = moved.items.len != 0 and moved.items[moved.items.len - 1].call.isNone();
        const item = movedFunction(self, parents, parent, if (in_callback) moved.items[moved.items.len - 1].function else .none) orelse
            // A loop body or a class can also move into a generated function.
            if (isLoweredArrow(self, parent) or isGenerated(self, parent)) Moved{ .function = parent } else return parent;
        try moved.append(self.allocator, item);
    }
    return null;
}

/// `__async(function).call(this)`, `function.call(this)` in a function that
/// moved inside `__async`, or `__generator(this, function, …)`.
fn movedFunction(self: *Transformer, parents: *const Parents, function: NodeIndex, callback: NodeIndex) ?Moved {
    const ast = self.ast;
    if (ast.getNode(function).tag != .function_expression) return null;
    var member = parents.get(@backingInt(function)) orelse return null;
    if (ast.getNode(member).tag == .call_expression) {
        const callee = ast.readExtraNode(ast.getNode(member).data.extra, 0);
        if (async_functions.isHelper(self, callee, "__generator")) {
            const list = async_functions.callArguments(ast, member);
            return if (list.len > 1 and ast.readExtraNode(list.start, 1) == function) .{ .function = function } else null;
        }
        if (!async_functions.isHelper(self, callee, "__async")) return null;
        member = parents.get(@backingInt(member)) orelse return null;
    } else if (!runsAsyncBody(self, parents, function, callback)) return null;
    if (ast.getNode(member).tag != .static_member_expression) return null;
    const call = parents.get(@backingInt(member)) orelse return null;
    return if (ast.getNode(call).tag == .call_expression) .{ .function = function, .call = call } else null;
}

/// A generated generator, or the function around `__generator(this, callback)`.
/// A source generator passes itself to `__generator` as a third argument.
fn runsAsyncBody(self: *Transformer, parents: *const Parents, function: NodeIndex, callback: NodeIndex) bool {
    const ast = self.ast;
    if (!isGenerated(self, function)) return false;
    if (ast.readExtra(ast.getNode(function).data.extra, ast_mod.FunctionExtra.flags) & ast_mod.FunctionFlags.is_generator != 0) return true;
    if (callback.isNone()) return false;
    const call = parents.get(@backingInt(callback)) orelse return false;
    return ast.getNode(call).tag == .call_expression and async_functions.callArguments(ast, call).len == 2;
}

/// `var _a = arguments` at the start of the source function.
fn nameArguments(self: *Transformer, function: NodeIndex) Error!Alias {
    const span = self.ast.getNode(function).span;
    const scope = self.outputOwnedScope(function) orelse return giveUp(self, "function with a moved body has no scope", .{});
    const name = try unusedNameWithin(self, scope);
    const binding = try es_helpers.makeSyntheticBinding(self, name);
    const symbol = (try self.declareSyntheticInScope(binding, span, .variable_var, scope)).?;
    es_helpers.markStandaloneLateSyntheticTemp(self, symbol, scope);
    const value = switch (argumentsBinding(self, function, scope)) {
        .own => |owner| try semantic_edit.makeNativeArgumentsRef(self, owner, scope, span),
        .variable => |id| try self.makeSyntheticRefForSymbol(id, scope, .{ .read = true }),
    };
    try prependVariable(self, function, binding, value, span);
    return .{ .name = name, .symbol = symbol };
}

/// Functions number their temporaries from the start again, so the next name
/// can already belong to this function or to one inside it.
fn unusedNameWithin(self: *Transformer, scope: ScopeId) Error!Span {
    const editor = &self.semantic_editor.?;
    next: while (true) {
        const name = try es_helpers.makeTempVarSpan(self);
        es_helpers.consumeTempVarSpan(self, name);
        for (editor.scope_maps.items, 0..) |names, raw| {
            if (!names.contains(self.ast.getText(name))) continue;
            var cursor: ScopeId = @fromBackingInt(@as(u32, @intCast(raw)));
            while (!cursor.isNone()) : (cursor = editor.scopes.items[cursor.toIndex()].parent) if (cursor == scope) continue :next;
        }
        return name;
    }
}

fn declareArguments(self: *Transformer, function: NodeIndex, scope: ScopeId, alias: Alias) Error!void {
    const span = self.ast.getNode(function).span;
    const binding = try es_helpers.makeExactSyntheticBinding(self, "arguments");
    _ = try self.declareSyntheticInScope(binding, span, .variable_var, scope);
    // Only `eval` reads the variable, so nothing may remove or rename it.
    try semantic_edit.markInjectedDirectEvalScopeChain(self, scope);
    const value = try es_helpers.makeExactSyntheticRefFromSpan(self, alias.name);
    try self.addSyntheticRefInScope(value, alias.symbol, scope, .{ .read = true });
    try prependVariable(self, function, binding, value, span);
}

fn prependVariable(self: *Transformer, function: NodeIndex, binding: NodeIndex, value: NodeIndex, span: Span) Error!void {
    const declaration = try es_helpers.makeVarDeclaration(self, &.{try es_helpers.makeDeclarator(self, binding, value, span)}, .@"var", span);
    const body = self.ast.functionBodyBlock(self.ast.getNode(function)) orelse return giveUp(self, "function with a moved body has no block", .{});
    const list = self.ast.getNode(body).data.list;
    var statements: std.ArrayList(NodeIndex) = .empty;
    defer statements.deinit(self.allocator);
    for (0..list.len) |i| try statements.append(self.allocator, self.ast.readExtraNode(list.start, @intCast(i)));
    var at: usize = 0;
    while (at < statements.items.len and self.ast.getNode(statements.items[at]).tag == .directive) at += 1;
    try statements.insert(self.allocator, at, declaration);
    self.ast.nodes.items[@backingInt(body)].data.list = try self.ast.addNodeList(statements.items);
}

/// Turns each `….call(this)` into `….apply(this, arguments)`, outermost first.
fn forwardArguments(self: *Transformer, parents: *const Parents, source: NodeIndex, moved: []const Moved) Error!void {
    var caller = source;
    var i = moved.len;
    while (i > 0) {
        i -= 1;
        const call = self.ast.getNode(moved[i].call);
        const list = async_functions.callArguments(self.ast, moved[i].call);
        if (list.len == 1) {
            const owner = switch (argumentsBinding(self, caller, self.outputOwnedScope(caller) orelse return)) {
                .own => |scope| scope,
                .variable => return,
            };
            const passed = try semantic_edit.makeNativeArgumentsRef(self, owner, async_functions.enclosingScope(self, parents, moved[i].call), call.span);
            const values = try self.ast.addNodeList(&.{ self.ast.readExtraNode(list.start, 0), passed });
            self.ast.extra_data.items[call.data.extra + 1] = values.start;
            self.ast.extra_data.items[call.data.extra + 2] = values.len;
            const member = self.ast.getNode(self.ast.readExtraNode(call.data.extra, 0));
            self.ast.extra_data.items[member.data.extra + 1] = @backingInt(try es_helpers.makePropertyName(self, "apply"));
        }
        caller = moved[i].function;
    }
}

/// What the name `arguments` means in a function: its own arguments object and
/// the scope that holds it, or a parameter or variable of that name.
fn argumentsBinding(self: *Transformer, function: NodeIndex, body_scope: ScopeId) union(enum) { own: ScopeId, variable: SymbolId } {
    const params = self.ast.readExtraNode(self.ast.getNode(function).data.extra, ast_mod.FunctionExtra.params);
    const editor = &self.semantic_editor.?;
    for ([_]ScopeId{ body_scope, self.outputOwnedScope(params) orelse body_scope }) |scope| {
        const id = editor.scope_maps.items[scope.toIndex()].get("arguments") orelse continue;
        if (editor.symbols.items[id].synthetic_kind == .implicit_arguments) return .{ .own = scope };
        return .{ .variable = @fromBackingInt(@as(u32, @intCast(id))) };
    }
    return .{ .own = body_scope };
}
