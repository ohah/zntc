//! Preserve the strict evaluation context of class code moved into a script.
//! Class headers can suspend and deliberately do not use this initializer API.
const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const ast_mod = @import("../parser/ast.zig");
const es = @import("es_helpers.zig");
const NodeIndex = ast_mod.NodeIndex;
const ScopeId = @import("../semantic/scope.zig").ScopeId;

pub fn prependDirective(self: anytype, body_idx: NodeIndex) !void {
    const body = self.ast.getNode(body_idx);
    if (body.tag != .block_statement) return giveUp(self, "strict class context has no block body", .{});
    const list = body.data.list;
    if (list.len != 0) {
        const first = self.ast.getNode(@fromBackingInt(@intCast(self.ast.extra_data.items[list.start])));
        if (first.tag == .directive and (std.mem.eql(u8, self.ast.getText(first.span), "\"use strict\"") or
            std.mem.eql(u8, self.ast.getText(first.span), "'use strict'"))) return;
    }
    const text = try self.ast.addString("\"use strict\"");
    const directive = try self.ast.addNode(.{ .tag = .directive, .span = text, .data = .{ .none = 0 } });
    const originals = try self.allocator.dupe(u32, self.ast.extra_data.items[list.start .. list.start + list.len]);
    defer self.allocator.free(originals);
    var statements: std.ArrayList(NodeIndex) = .empty;
    defer statements.deinit(self.allocator);
    try statements.append(self.allocator, directive);
    for (originals) |raw| try statements.append(self.allocator, @fromBackingInt(@intCast(raw)));
    self.ast.nodes.items[@backingInt(body_idx)].data.list = try self.ast.addNodeList(statements.items);
}

/// Named functions can have unowned name/parameter scopes between their
/// function owner and the source class. Transplant that entire lexical root,
/// keeping every existing ScopeId and its binding/reference identities.
pub fn moveInitializerScopes(self: anytype, root: NodeIndex, source: ScopeId, previous_output: ScopeId, target: ScopeId) !void {
    return moveLexicalRoots(self, root, source, previous_output, target, false);
}

/// A generated class wrapper in a key must follow that key. Source closures,
/// however, can still read the class's inner name. Keep their source frame.
pub fn moveGeneratedKeyScopes(self: anytype, root: NodeIndex, source: ScopeId, target: ScopeId) !void {
    // Generated scopes are registered through the lazy semantic editor. A
    // literal key can be hoisted before the first edit, with no scope to move.
    if (self.semantic_editor == null) return;
    return moveLexicalRoots(self, root, source, source, target, true);
}

/// Inlining a zero-argument arrow moves its reads to its parent. For an
/// immediate call in a hoisted key, that parent is the key's evaluation
/// scope. Saved closures and arrows using a class-local name stay put.
fn moveKeyArrowCall(self: anytype, node: ast_mod.Node, source: ScopeId, target: ScopeId) !void {
    if (node.tag != .call_expression or self.readU32(node.data.extra, 2) != 0) return;
    var callee = self.readNodeIdx(node.data.extra, 0);
    while (!callee.isNone() and self.ast.getNode(callee).tag == .parenthesized_expression)
        callee = self.ast.getNode(callee).data.unary.operand;
    if (callee.isNone()) return;
    const arrow = self.ast.getNode(callee);
    if (arrow.tag != .arrow_function_expression or self.ast.functionParams(arrow).len != 0) return;
    const owned = self.outputOwnedScope(callee) orelse return;
    const editor = &self.semantic_editor.?;
    const frame = editor.scopes.items[owned.toIndex()];
    if (frame.parent != source or frame.blocksMangling()) return;
    const reads = try @import("../semantic/reference_walk.zig").collectIdentifierReferences(self.allocator, self.ast, callee);
    defer self.allocator.free(reads);
    for (reads) |read| {
        const id = self.getSymbolIdAt(read) orelse continue;
        if (id >= editor.symbols.items.len or editor.symbols.items[id].scope_id == source) return;
    }
    try self.reparentGeneratedScope(owned, target);
}

fn moveLexicalRoots(self: anytype, root: NodeIndex, source: ScopeId, previous_output: ScopeId, target: ScopeId, comptime generated_only: bool) !void {
    if (!self.semantic_edit_enabled) return;
    const editor = &self.semantic_editor.?;
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    try stack.append(self.allocator, root);
    while (stack.pop()) |idx| {
        if (idx.isNone()) continue;
        if (generated_only) try moveKeyArrowCall(self, self.ast.getNode(idx), source, target);
        if (self.outputOwnedScope(idx)) |owned| {
            if (owned != source and owned != previous_output and owned != target) {
                var lexical_root = owned;
                var hops: usize = 0;
                while (!lexical_root.isNone() and hops < editor.scopes.items.len) : (hops += 1) {
                    const parent = editor.scopes.items[lexical_root.toIndex()].parent;
                    if (parent == target) break;
                    if (parent == source or parent == previous_output) {
                        if (!generated_only or lexical_root.toIndex() >= self.scopes.len)
                            try self.reparentGeneratedScope(lexical_root, target);
                        break;
                    }
                    lexical_root = parent;
                }
            }
        }
        var children = @import("../parser/ast_walk.zig").children(self.ast, self.ast.getNode(idx));
        while (children.next()) |child| try stack.append(self.allocator, child);
    }
}

pub fn moveSourceReferences(self: anytype, root: NodeIndex, source: ScopeId, previous_output: ScopeId, target: ScopeId) !void {
    return moveSourceReferencesIntoFactory(self, root, source, previous_output, target, null);
}

/// A field initializer runs in a generated function or in the constructor, but the
/// temporaries its lowering allocates are declared with those of the code around the class.
pub const InitializerTemps = struct { function: ScopeId, owner: ScopeId };

/// For code moved into `function`, which was generated inside `outer`.
pub fn initializerTemps(self: anytype, function: ScopeId, outer: ?ScopeId) ?InitializerTemps {
    if (!self.semantic_edit_enabled) return null;
    // The class can stand in the initializer of another one.
    return .{ .function = function, .owner = temporaryScopeOf(self, outer orelse self.outputScopeParent(function)) };
}

pub fn temporaryScope(self: anytype) ScopeId {
    return temporaryScopeOf(self, self.current_scope);
}

pub fn temporaryScopeOf(self: anytype, scope: ScopeId) ScopeId {
    const nearest = self.nearestVarScope(scope);
    const moved: InitializerTemps = self.initializer_temps orelse return nearest;
    return if (nearest == moved.function) moved.owner else nearest;
}

const Factory = struct { owner: NodeIndex, parameters: NodeIndex, body: NodeIndex, epoch: u32 };
pub const PendingInitializer = struct { node: NodeIndex, source_node: NodeIndex, source_index: u32, from: ScopeId, to: ScopeId, move_index: usize };

fn carryDynamicEffects(self: anytype, source: ScopeId, target: ScopeId) !void {
    const editor = &self.semantic_editor.?;
    const original = editor.scopes.items[source.toIndex()];
    var completed = editor.scopes.items[target.toIndex()];
    completed.subtree_has_direct_eval = completed.subtree_has_direct_eval or original.subtree_has_direct_eval;
    completed.subtree_has_with = completed.subtree_has_with or original.subtree_has_with;
    editor.scope_history.recordOwnedFrame(self.allocator, self.ast, editor.scopes.items, &editor.scope_owner_map, target, completed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return giveUp(self, "strict initializer lost its actual dynamic frame", .{}),
    };
    editor.scopes.items[target.toIndex()] = completed;
}

pub fn moveStaticFieldReferences(self: anytype, root: NodeIndex, source: ScopeId, target: ScopeId) !void {
    if (!self.semantic_edit_enabled or root.isNone()) return;
    try carryDynamicEffects(self, source, target);
    try moveSourceReferencesIntoFactory(self, root, source, source, target, .{ .owner = .none, .parameters = .none, .body = .none, .epoch = 0 });
}

/// A class IIFE reserves its real frame before visiting fields, but publishes
/// the actual function owner only after its complete body exists.
pub fn completeReservedOwner(self: anytype, scope: ScopeId, owner: NodeIndex) !void {
    if (!self.semantic_edit_enabled or self.pending_static_initializer_transfers.items.len == 0) return;
    const editor = &self.semantic_editor.?;
    var index: usize = 0;
    while (index < self.pending_static_initializer_transfers.items.len) {
        const pending = self.pending_static_initializer_transfers.items[index];
        if (pending.to != scope) {
            index += 1;
            continue;
        }
        if (editor.node_scope_provenance.get(pending.node) == null) return giveUp(self, "class initializer lost its pending exact source carrier", .{});
        const function = self.ast.getNode(owner);
        if (function.tag != .function_expression) return giveUp(self, "class initializer has no actual class IIFE owner", .{});
        const ScopeMove = @import("../semantic/source_external_origin.zig").ScopeMove;
        var completed = false;
        // A lowering that reads the name twice (`zz ?? 1`, `zz **= 2`) copied this
        // pending move onto the second node, so every carrier is completed here.
        var carriers = editor.node_scope_provenance.iterator();
        while (carriers.next()) |carrier| {
            const entry = carrier.value_ptr;
            var origin = entry.source_external orelse continue;
            if (entry.source_node != pending.source_node or pending.move_index >= origin.scope_moves.len) continue;
            const recorded = origin.scope_moves[pending.move_index];
            if (recorded.reason != .lowerer_scope_relocation or recorded.node != pending.node or recorded.source_node != pending.source_node or
                recorded.from != pending.from or recorded.to != pending.to) continue;
            const moves = try self.allocator.dupe(ScopeMove, origin.scope_moves);
            moves[pending.move_index].reason = .class_initializer_environment_transfer;
            moves[pending.move_index].class_initializer = .{ .source_index = pending.source_index, .target_owner = (@import("../semantic/scope_frame_history.zig").Owner.capture(self.ast, owner) catch return giveUp(self, "class IIFE has an invalid actual owner", .{})).?, .parameters = self.ast.readExtraNode(function.data.extra, ast_mod.FunctionExtra.params), .body = self.ast.readExtraNode(function.data.extra, ast_mod.FunctionExtra.body), .owner_epoch = editor.scope_history.epoch() };
            origin.scope_moves = moves;
            entry.source_external = origin;
            try self.transformed_node_scope_provenance.put(self.allocator, carrier.key_ptr.*, entry.*);
            if (carrier.key_ptr.* == pending.node) completed = true;
        }
        if (!completed) return giveUp(self, "class initializer pending move changed its actual producer", .{});
        self.node_scope_provenance_changed = true;
        _ = self.pending_static_initializer_transfers.orderedRemove(index);
    }
}

fn moveSourceReferencesIntoFactory(self: anytype, root: NodeIndex, source: ScopeId, previous_output: ScopeId, target: ScopeId, factory: ?Factory) !void {
    if (!self.semantic_edit_enabled) return;
    const editor = try self.semanticEditor();
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    try stack.append(self.allocator, root);
    while (stack.pop()) |idx| {
        if (idx.isNone()) continue;
        var transferred = false;
        if (factory) |actual| if (editor.node_scope_provenance.get(idx)) |previous| {
            if (previous.scope == source) if (previous.source_external) |origin| {
                if (origin.execution_scope == source) {
                    var known: ?u32 = null;
                    for (editor.scope_history.source_initializers, 0..) |entry, index| {
                        // The read names its field by itself. `root` can be a copy here: a class
                        // decorator rebuilds its members before they are lowered.
                        if (entry.scope != source or entry.leaf.node != previous.source_node) continue;
                        if (known != null) return giveUp(self, "static initializer has duplicate original source carriers", .{});
                        known = @intCast(index);
                    }
                    const source_index = known orelse return giveUp(self, "static initializer lost its original field carrier", .{});
                    var moved = previous;
                    moved.scope = target;
                    const External = @import("../semantic/source_external_origin.zig");
                    if (actual.owner.isNone()) {
                        moved.source_external = try External.moved(self.allocator, origin, idx, previous.source_node, source, target, editor.scopes.items, editor.scope_history.epoch());
                        try self.pending_static_initializer_transfers.append(self.allocator, .{ .node = idx, .source_node = previous.source_node, .source_index = source_index, .from = source, .to = target, .move_index = moved.source_external.?.scope_moves.len - 1 });
                    } else moved.source_external = try External.transferredClassInitializer(self.allocator, origin, idx, previous.source_node, source, target, editor.scopes.items, editor.scope_history.epoch(), .{
                        .source_index = source_index,
                        .target_owner = (@import("../semantic/scope_frame_history.zig").Owner.capture(self.ast, actual.owner) catch return giveUp(self, "strict initializer factory has an invalid actual owner", .{})).?,
                        .parameters = actual.parameters,
                        .body = actual.body,
                        .owner_epoch = actual.epoch,
                    });
                    try editor.node_scope_provenance.put(self.allocator, idx, moved);
                    try self.transformed_node_scope_provenance.put(self.allocator, idx, moved);
                    self.node_scope_provenance_changed = true;
                    transferred = true;
                }
            };
        };
        if (!transferred) try self.relocateNodeScopeProvenance(idx, source, target);
        if (previous_output != source) try self.relocateNodeScopeProvenance(idx, previous_output, target);
        const existing = editor.referenceForNode(idx) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return giveUp(self, "strict initializer cannot inspect its source reference: {s}", .{@errorName(err)}),
        };
        if (existing) |reference| {
            // The class's own name is only visible inside the class. Visiting the moved
            // initializer replaces each such read with the captured class value.
            const replaced = @import("static_class_capture.zig").replacesClassSelfReference(self, idx);
            if (!replaced and !reference.flags.declare and (reference.scope_id == source or reference.scope_id == previous_output)) {
                const worklet_move = @import("worklet_class_clone.zig").prepareReferenceScopeMove(self, idx, reference, target) catch |err|
                    return giveUp(self, "initializer lost its worklet creation identity: {s}", .{@errorName(err)});
                if (self.tracked_runtime_helper_ref_index.contains(@backingInt(idx))) {
                    try self.relocateRuntimeHelperRef(idx, target);
                } else editor.moveReference(idx, target, reference.stmt_idx, reference.scope_stmt_idx) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return giveUp(self, "strict initializer lost its exact source reference: {s}", .{@errorName(err)}),
                };
                if (worklet_move) |move| @import("worklet_class_clone.zig").completeReferenceScopeMove(self, move) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return giveUp(self, "initializer lost its worklet scope handoff: {s}", .{@errorName(err)}),
                };
            }
        }
        var children = @import("../parser/ast_walk.zig").children(self.ast, self.ast.getNode(idx));
        while (children.next()) |child| try stack.append(self.allocator, child);
    }
}

/// Text, a number and the like, which need no function around them.
fn sameInSloppyCode(self: anytype, value: NodeIndex) bool {
    const node = self.ast.getNode(value);
    return switch (node.tag) {
        .string_literal, .numeric_literal, .bigint_literal, .boolean_literal, .null_literal => true,
        .array_expression, .object_expression => node.data.list.len == 0,
        else => false,
    };
}

/// Field initializers cannot suspend in their own evaluation context. A strict
/// zero-parameter factory preserves both evaluation errors and strictness of
/// functions created by the initializer (including non-simple parameter lists).
pub fn visitInitializer(self: anytype, source: NodeIndex, class_scope: ScopeId, output_scope: ScopeId) !NodeIndex {
    // The ES5 class IIFE supplies strictness, but the initializer still moves
    // from the source class environment into that exact output function.
    if (self.options.unsupported.class) {
        if (self.semantic_edit_enabled) {
            try moveInitializerScopes(self, source, class_scope, output_scope, output_scope);
            try moveStaticFieldReferences(self, source, class_scope, output_scope);
        }
        const saved_scope = self.current_scope;
        self.current_scope = output_scope;
        defer self.current_scope = saved_scope;
        const saved_temps = self.initializer_temps;
        defer self.initializer_temps = saved_temps;
        self.initializer_temps = initializerTemps(self, output_scope, null);
        return self.visitNode(source);
    }
    if (sameInSloppyCode(self, source)) return self.visitNode(source);
    const span = self.ast.getNode(source).span;
    const factory_scope = if (self.semantic_edit_enabled) try self.reserveGeneratedFunctionScope(output_scope) else output_scope;
    const body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = try self.ast.addNodeList(&.{}) } });
    const params = try self.ast.addFormalParameters(try self.ast.addNodeList(&.{}), span);
    const none = @backingInt(NodeIndex.none);
    const factory = try self.ast.addNode(.{
        .tag = .function_expression,
        .span = span,
        .data = .{ .extra = try self.ast.addExtras(&.{ none, @backingInt(params), @backingInt(body), 0, none }) },
    });
    if (self.semantic_edit_enabled) {
        try self.bindReservedFunctionOwner(factory_scope, factory);
        const owner_epoch = self.semantic_editor.?.scope_history.epoch();
        try carryDynamicEffects(self, class_scope, factory_scope);
        try moveInitializerScopes(self, source, class_scope, output_scope, factory_scope);
        try moveSourceReferencesIntoFactory(self, source, class_scope, output_scope, factory_scope, .{ .owner = factory, .parameters = params, .body = body, .epoch = owner_epoch });
    }
    const saved_scope = self.current_scope;
    self.current_scope = factory_scope;
    defer self.current_scope = saved_scope;
    const saved_temps = self.initializer_temps;
    defer self.initializer_temps = saved_temps;
    self.initializer_temps = initializerTemps(self, factory_scope, output_scope);
    const pending_top = self.pending_nodes.items.len;
    defer self.pending_nodes.shrinkRetainingCapacity(pending_top);
    const trailing_top = self.trailing_nodes.items.len;
    defer self.trailing_nodes.shrinkRetainingCapacity(trailing_top);
    const value = try self.visitNode(source);
    var statements: std.ArrayList(NodeIndex) = .empty;
    defer statements.deinit(self.allocator);
    try statements.appendSlice(self.allocator, self.pending_nodes.items[pending_top..]);
    var result = value;
    if (self.trailing_nodes.items.len != trailing_top) {
        const name = try es.resolveScopedSyntheticOutputName(self, "_staticValue", factory_scope);
        const binding = try es.makeExactSyntheticBinding(self, name.name);
        const id = try self.declareSyntheticInScope(binding, span, .variable_var, factory_scope);
        try statements.append(self.allocator, try es.makeVarDeclaration(self, &.{try es.makeDeclarator(self, binding, value, span)}, .@"var", span));
        try statements.appendSlice(self.allocator, self.trailing_nodes.items[trailing_top..]);
        result = try es.makeExactSyntheticRef(self, name.name);
        if (self.semantic_edit_enabled) {
            try self.addSyntheticRefInScope(result, id, factory_scope, .{ .read = true });
            try self.trackExactOutputReference(result, @backingInt(id.?));
        }
    }
    try statements.append(self.allocator, try self.ast.addNode(.{ .tag = .return_statement, .span = span, .data = .{ .unary = .{ .operand = result, .flags = 0 } } }));
    self.ast.nodes.items[@backingInt(body)].data.list = try self.ast.addNodeList(statements.items);
    try prependDirective(self, body);
    return es.makeCallExpr(self, factory, &.{}, span);
}
