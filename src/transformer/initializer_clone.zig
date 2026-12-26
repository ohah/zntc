//! Transformer ledger handoff for a typed clone of an already-built initializer.
const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const ast = @import("../parser/ast.zig");
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const SymbolId = @import("../semantic/symbol.zig").SymbolId;
const core = @import("../semantic/runtime_subtree_clone.zig");

/// Validate the analyzer's exact named-expression lexical boundary. Hidden
/// name scopes have no output owner node and must not be inferred from an
/// arbitrary ancestor chain.
pub fn namedExpressionScope(self: anytype, index: ast.NodeIndex, from: ScopeId) error{InvalidCloneOwnership}!ScopeId {
    if (index.isNone() or @backingInt(index) >= self.ast.nodes.items.len) return error.InvalidCloneOwnership;
    const node = self.ast.getNode(index);
    if (node.tag != .function_expression or !self.ast.hasExtra(node.data.extra, 0)) return error.InvalidCloneOwnership;
    const name = self.ast.readExtraNode(node.data.extra, 0);
    if (name.isNone() or @backingInt(name) >= self.ast.nodes.items.len or self.ast.getNode(name).tag != .binding_identifier) return error.InvalidCloneOwnership;
    const id = self.getSymbolIdAt(name) orelse return error.InvalidCloneOwnership;
    const editor = if (self.semantic_editor) |*value| value else return error.InvalidCloneOwnership;
    if (id >= editor.symbols.items.len) return error.InvalidCloneOwnership;
    const symbol = editor.symbols.items[id];
    const scope = symbol.scope_id;
    const body_scope = self.outputOwnedScope(index) orelse return error.InvalidCloneOwnership;
    if (!symbol.kind.isFunctionLike() or scope.isNone() or body_scope.isNone() or
        scope.toIndex() >= editor.scopes.items.len or body_scope.toIndex() >= editor.scopes.items.len or
        editor.scopes.items[scope.toIndex()].kind != .block or
        editor.scopes.items[body_scope.toIndex()].kind != .function or
        editor.scopes.items[scope.toIndex()].parent != from)
        return error.InvalidCloneOwnership;
    if (editor.scopes.items[body_scope.toIndex()].parent != scope) {
        // A kept non-simple parameter list is the one explicit intermediate
        // environment. Its actual AST carrier and both parent edges must agree.
        if (!self.ast.hasExtra(node.data.extra, ast.FunctionExtra.params)) return error.InvalidCloneOwnership;
        const params = self.ast.readExtraNode(node.data.extra, ast.FunctionExtra.params);
        if (params.isNone() or @backingInt(params) >= self.ast.nodes.items.len or
            self.ast.getNode(params).tag != .formal_parameters) return error.InvalidCloneOwnership;
        const parameter_scope = self.outputOwnedScope(params) orelse return error.InvalidCloneOwnership;
        if (parameter_scope.isNone() or parameter_scope == body_scope or parameter_scope == scope or
            parameter_scope.toIndex() >= editor.scopes.items.len or editor.scopes.items[parameter_scope.toIndex()].kind != .function or
            editor.scopes.items[body_scope.toIndex()].parent != parameter_scope or
            editor.scopes.items[parameter_scope.toIndex()].parent != scope) return error.InvalidCloneOwnership;
    }
    return scope;
}

/// The actual initializer-placement producer resolves only already-bound
/// capture frame/role edges before moving its fragment into the super site.
pub fn bindPendingCaptures(self: anytype, roots: []const ast.NodeIndex) @import("failure.zig").Error!void {
    if (!self.semantic_edit_enabled) return;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(self.allocator);
    var stack: std.ArrayList(ast.NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    try stack.appendSlice(self.allocator, roots);
    while (stack.pop()) |node| {
        if (node.isNone()) continue;
        const entry = try seen.getOrPut(self.allocator, @backingInt(node));
        if (entry.found_existing) continue;
        var children = @import("../parser/ast_walk.zig").children(self.ast, self.ast.getNode(node));
        while (children.next()) |child| try stack.append(self.allocator, child);
    }
    try bindPendingNodes(self, &seen);
}

fn bindPendingNodes(self: anytype, seen: *std.AutoHashMapUnmanaged(u32, void)) @import("failure.zig").Error!void {
    if (self.semantic_edit_enabled) {
        var reads = seen.keyIterator();
        while (reads.next()) |raw| {
            const node: ast.NodeIndex = @fromBackingInt(raw.*);
            if (self.getSymbolIdAt(node) != null) continue;
            const origin = self.reference_origin_map.get(raw.*) orelse raw.*;
            const index = self.capture_ref_by_origin.get(origin) orelse continue;
            const pending = self.capture_refs.items[index];
            const key = (@as(u64, pending.frame) << 2) | @backingInt(pending.kind);
            const id = self.capture_binding_ids.get(key) orelse return giveUp(self, "cloned capture has no producer binding", .{});
            self.addSyntheticRefInScope(node, @fromBackingInt(id), pending.scope, pending.flags) catch |err| switch (err) {
                error.OutOfMemory, error.LoweringFailed => |known| return known,
            };
        }
    }
}

const CloneMode = enum { initializer, worklet_class, worklet_method };

pub fn clone(self: anytype, roots: []const ast.NodeIndex, from: ScopeId, to: ScopeId) @import("failure.zig").Error!core.Result {
    return cloneImpl(self, roots, from, to, &.{}, .initializer);
}

pub fn cloneWithBindings(self: anytype, roots: []const ast.NodeIndex, from: ScopeId, to: ScopeId, boundary_bindings: []const core.BoundaryBinding) @import("failure.zig").Error!core.Result {
    return cloneImpl(self, roots, from, to, boundary_bindings, .worklet_class);
}

/// The accessor remains live. Copy its actual method environment under that
/// accessor's body rather than transferring the original owner to two nodes.
pub fn cloneWorkletMethod(self: anytype, method: ast.NodeIndex, to: ScopeId) @import("failure.zig").Error!core.Result {
    if (!self.semantic_edit_enabled) return cloneImpl(self, &.{method}, .none, .none, &.{}, .worklet_method);
    if (self.ast.getNode(method).tag != .method_definition) return giveUp(self, "worklet accessor clone has no method owner", .{});
    const editor = &self.semantic_editor.?;
    const source = self.outputOwnedScope(method) orelse return giveUp(self, "worklet accessor has no exact function scope", .{});
    if (source != to or source.isNone() or source.toIndex() >= editor.scopes.items.len or editor.scopes.items[source.toIndex()].kind != .function)
        return giveUp(self, "worklet accessor copy has a foreign actual target parent", .{});
    var parent = editor.scopes.items[source.toIndex()].parent;
    const params = self.ast.readExtraNode(self.ast.getNode(method).data.extra, ast.MethodExtra.params);
    if (self.outputOwnedScope(params)) |parameter_scope| {
        if (parameter_scope != source) {
            if (parameter_scope.isNone() or parameter_scope.toIndex() >= editor.scopes.items.len or
                editor.scopes.items[parameter_scope.toIndex()].kind != .function or parent != parameter_scope)
                return giveUp(self, "worklet accessor copy lost its exact formal environment", .{});
            parent = editor.scopes.items[parameter_scope.toIndex()].parent;
        }
    }
    if (parent.isNone() or parent.toIndex() >= editor.scopes.items.len) return giveUp(self, "worklet accessor copy has no lexical creation owner", .{});
    return cloneImpl(self, &.{method}, parent, to, &.{}, .worklet_method);
}

/// Members of an object that stays in place, copied under the function `to` that rebuilds it.
pub fn cloneWorkletMembers(self: anytype, members: []const ast.NodeIndex, from: ScopeId, to: ScopeId) @import("failure.zig").Error!core.Result {
    return cloneImpl(self, members, from, to, &.{}, .worklet_method);
}

fn cloneImpl(self: anytype, roots: []const ast.NodeIndex, from: ScopeId, to: ScopeId, boundary_bindings: []const core.BoundaryBinding, mode: CloneMode) @import("failure.zig").Error!core.Result {
    var owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer owners.deinit(self.allocator);
    const Work = struct { node: ast.NodeIndex, scope: ScopeId };
    var stack: std.ArrayList(Work) = .empty;
    var named_parents: std.AutoHashMapUnmanaged(u32, ScopeId) = .empty;
    defer named_parents.deinit(self.allocator);
    defer stack.deinit(self.allocator);
    for (roots) |root| try stack.append(self.allocator, .{ .node = root, .scope = from });
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(self.allocator);
    while (stack.pop()) |work| {
        const node = work.node;
        if (node.isNone()) continue;
        const gop = try seen.getOrPut(self.allocator, @backingInt(node));
        if (gop.found_existing) continue;
        if (self.outputOwnedScope(node)) |scope| try owners.put(self.allocator, @backingInt(node), @backingInt(scope));
        if (mode != .initializer and self.ast.getNode(node).tag == .function_expression)
            try named_parents.put(self.allocator, @backingInt(node), work.scope);
        const own_scope = self.outputOwnedScope(node) orelse work.scope;
        var children = @import("../parser/ast_walk.zig").children(self.ast, self.ast.getNode(node));
        while (children.next()) |child| {
            const scope = if (@import("transformer/semantic_edit.zig").childSkipsOutputScope(self.ast, @backingInt(node), @backingInt(child))) work.scope else own_scope;
            try stack.append(self.allocator, .{ .node = child, .scope = scope });
        }
    }
    try bindPendingNodes(self, &seen);
    // Named expression self bindings have a lexical-name scope without an
    // output AST owner. Admit only its exact creator shape, not an arbitrary
    // ancestor of a function body.
    var lexical_names: std.ArrayList(ScopeId) = .empty;
    defer lexical_names.deinit(self.allocator);
    if (self.semantic_editor != null) {
        var source_nodes = seen.keyIterator();
        while (source_nodes.next()) |raw| {
            const node = self.ast.getNode(@fromBackingInt(raw.*));
            if (node.tag != .function_expression) continue;
            const name = self.ast.readExtraNode(node.data.extra, 0);
            if (name.isNone()) continue;
            const scope = namedExpressionScope(self, @fromBackingInt(raw.*), named_parents.get(raw.*) orelse from) catch return giveUp(self, "named clone lost its exact lexical self scope", .{});
            try lexical_names.append(self.allocator, scope);
        }
    }
    var implicit: std.ArrayList(SymbolId) = .empty;
    defer implicit.deinit(self.allocator);
    var class_ids = self.class_self_symbol_map.valueIterator();
    while (class_ids.next()) |id| try implicit.append(self.allocator, @fromBackingInt(id.*));
    if (self.semantic_editor) |*editor| {
        for (editor.symbols.items, 0..) |symbol, raw| {
            if (symbol.synthetic_kind) |kind| switch (kind) {
                .implicit_arguments, .namespace_iife_parameter, .enum_iife_parameter => try implicit.append(self.allocator, @fromBackingInt(@as(u32, @intCast(raw)))),
                else => {},
            };
        }
    }
    const old_scope_count = if (self.semantic_editor) |*editor| editor.scopes.items.len else 0;
    const result = if (self.semantic_edit_enabled) blk: {
        const editor = if (self.semantic_editor) |*value| value else return giveUp(self, "typed initializer clone has no semantic owner", .{});
        break :blk core.cloneWithOptions(self.allocator, self.ast, editor, roots, &owners, lexical_names.items, implicit.items, from, to, .{ .boundary_bindings = boundary_bindings, .nested_lexical_name_parents = mode != .initializer }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return giveUp(self, "invalid typed initializer clone: {s}", .{@errorName(err)}),
        };
    } else core.cloneAst(self.allocator, self.ast, roots, from, to) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return giveUp(self, "invalid legacy initializer AST clone: {s}", .{@errorName(err)}),
    };
    errdefer {
        var failed = result;
        failed.deinit(self.allocator);
    }
    const old_slots = self.symbol_ids.items.len;
    if (old_slots < self.ast.nodes.items.len) {
        try self.symbol_ids.resize(self.allocator, self.ast.nodes.items.len);
        @memset(self.symbol_ids.items[old_slots..], null);
    }
    if (comptime @hasField(@TypeOf(self.*), "native_arguments_declaration_origins")) {
        // Only an owned SID present in the source ledger creates a cloned
        // engine declaration. External function engines stay on their owner.
        var symbols = result.symbols.iterator();
        while (symbols.next()) |entry| {
            const origin = self.native_arguments_declaration_origins.get(entry.key_ptr.*) orelse continue;
            const scope = result.scope(origin);
            const symbol = self.semantic_editor.?.symbols.items[@backingInt(entry.value_ptr.*)];
            if (scope == origin or symbol.scope_id != scope or symbol.synthetic_kind != .implicit_arguments)
                return giveUp(self, "cloned arguments engine lost its exact owned scope", .{});
            try self.native_arguments_declaration_origins.put(self.allocator, @backingInt(entry.value_ptr.*), scope);
            if (comptime @hasField(@TypeOf(self.*), "native_arguments_parameter_handoffs")) {
                if (self.native_arguments_parameter_handoffs.get(entry.key_ptr.*)) |plan| {
                    const params = result.nodes.get(@backingInt(plan.params)) orelse return giveUp(self, "cloned parameter engine lost its formal carrier", .{});
                    if (result.scope(plan.source_scope) == plan.source_scope or result.scope(plan.body_scope) == plan.body_scope)
                        return giveUp(self, "cloned parameter handoff lost its exact owned scopes", .{});
                    try self.native_arguments_parameter_handoffs.put(self.allocator, @backingInt(entry.value_ptr.*), .{
                        .params = params,
                        .source_scope = result.scope(plan.source_scope),
                        .body_scope = result.scope(plan.body_scope),
                    });
                }
            }
        }
    }
    var nodes = result.nodes.iterator();
    while (nodes.next()) |entry| {
        const original = entry.key_ptr.*;
        const node = entry.value_ptr.*;
        const raw = @backingInt(node);
        if (comptime @hasField(@TypeOf(self.*), "native_arguments_reference_origins")) {
            if (self.native_arguments_reference_origins.get(original)) |source_origin| {
                var origin = source_origin;
                origin.symbol_id = result.symbols.get(@backingInt(origin.symbol_id)) orelse origin.symbol_id;
                origin.owner_scope = result.scope(origin.owner_scope);
                origin.scope = result.scope(origin.scope);
                origin.stmt = @import("../semantic/symbol.zig").Reference.NO_STMT;
                origin.scope_stmt = @import("../semantic/symbol.zig").Reference.NO_STMT;
                if (self.semantic_editor.?.symbol_ids.items[raw] != @as(?u32, @backingInt(origin.symbol_id)))
                    return giveUp(self, "cloned native arguments reference lost its owned identity", .{});
                try self.native_arguments_reference_origins.put(self.allocator, raw, origin);
            }
        }
        if (self.generated_super_call_assignments.get(original)) |source| {
            if (!source.native and source.pending_result_producer_id != 0)
                return giveUp(self, "cloned super result has no published producer identity", .{});
            var copied = source;
            // source_call is an external original input anchor, not an owned
            // output edge. Only generated output nodes/scopes/SIDs remap.
            copied.constructor_scope = result.scope(source.constructor_scope);
            copied.use_scope = result.scope(source.use_scope);
            if (source.target_symbol) |id| copied.target_symbol = result.sid(id);
            if (source.callee_symbol) |id| copied.callee_symbol = result.sid(id);
            if (source.check_symbol) |id| copied.check_symbol = result.sid(id);
            if (source.result_symbol) |id| copied.result_symbol = result.sid(id);
            copied.result_scope = result.scope(source.result_scope);
            if (!source.result_assignment.isNone())
                copied.result_assignment = result.nodes.get(@backingInt(source.result_assignment)) orelse return giveUp(self, "cloned super binding lost its result producer", .{});
            if (!source.evaluation_sequence.isNone())
                copied.evaluation_sequence = result.nodes.get(@backingInt(source.evaluation_sequence)) orelse return giveUp(self, "cloned super binding lost its evaluation producer", .{});
            try self.generated_super_call_assignments.put(self.allocator, raw, copied);
        }
        if (self.synthetic_idents) |*set| if (set.contains(original)) try set.put(self.allocator, raw, {});
        if (self.runtime_helper_ref_index.contains(original)) {
            try self.helper_ref_nodes.append(self.allocator, raw);
            try self.runtime_helper_ref_index.put(self.allocator, raw, {});
        }
        if (!self.semantic_edit_enabled) {
            try self.copySymbolId(@fromBackingInt(original), node);
            continue;
        }
        const editor = &self.semantic_editor.?;
        const id = editor.symbol_ids.items[raw];
        self.symbol_ids.items[raw] = id;
        if (editor.scope_owner_map.get(raw)) |scope| {
            if (mode != .initializer) {
                const source_scope = owners.get(original) orelse return giveUp(self, "cloned worklet owner has no exact source owner", .{});
                const fresh = result.scopes.get(source_scope) orelse return giveUp(self, "cloned worklet owner has no fresh ScopeId", .{});
                if (@backingInt(fresh) != scope or scope < old_scope_count or scope == source_scope or self.scope_owner_origins.contains(raw))
                    return giveUp(self, "cloned worklet owner reused a foreign or duplicate ScopeId", .{});
                if (self.transformed_scope_owner_map.get(raw)) |existing| if (existing != scope)
                    return giveUp(self, "cloned worklet owner conflicts with a live ScopeId", .{});
                try self.scope_owner_origins.put(self.allocator, raw, raw);
            }
            try self.transformed_scope_owner_map.put(self.allocator, raw, scope);
        }
        if (self.class_self_symbol_map.get(original)) |old_id| try self.class_self_symbol_map.put(self.allocator, raw, @backingInt(result.sid(@fromBackingInt(old_id))));
        const source_node: ast.NodeIndex = @fromBackingInt(original);
        if (editor.node_scope_provenance.get(source_node)) |source| {
            var copied = source;
            copied.scope = result.scope(source.scope);
            // A class copy records these through its registered creator instead.
            if (mode == .worklet_method) if (source.source_external) |origin| {
                copied.source_external = try @import("../semantic/source_external_origin.zig").copiedRead(self.allocator, origin, node, source.source_node, source.scope, copied.scope, editor.scopes.items, editor.scope_history.epoch());
            };
            try editor.node_scope_provenance.put(self.allocator, node, copied);
            try self.transformed_node_scope_provenance.put(self.allocator, node, copied);
            self.node_scope_provenance_changed = true;
        }
        if (self.explicit_global_reference_nodes.contains(original) or
            (if (self.unresolved_reference_nodes) |set| set.contains(original) else false))
        {
            try self.explicit_global_reference_nodes.put(self.allocator, raw, {});
            try self.reference_origin_map.put(self.allocator, raw, self.reference_origin_map.get(original) orelse original);
        }
        if (self.tracked_runtime_helper_ref_index.get(original)) |tracked| {
            const source = self.tracked_runtime_helper_refs.items[tracked];
            if (id != source.symbol_id) return giveUp(self, "runtime helper clone changed its external SID", .{});
            const index = self.tracked_runtime_helper_refs.items.len;
            try self.tracked_runtime_helper_refs.append(self.allocator, .{ .node = node, .scope = result.scope(source.scope), .symbol_id = source.symbol_id });
            try self.tracked_runtime_helper_ref_index.put(self.allocator, raw, index);
        }
        if (editor.referenceForNode(node) catch return giveUp(self, "cloned initializer reference index is invalid", .{})) |row| {
            if (row.flags.declare) continue;
            const source = (editor.referenceForNode(source_node) catch return giveUp(self, "source initializer reference index is invalid", .{})) orelse return giveUp(self, "cloned initializer reference lost its source origin", .{});
            if (row.symbol_id != result.sid(source.symbol_id) or row.scope_id != result.scope(source.scope_id) or !std.meta.eql(row.flags, source.flags))
                return giveUp(self, "cloned initializer reference changed its exact source contract", .{});
            try self.trackExactOutputReferenceInScope(node, @backingInt(row.symbol_id), row.scope_id);
            // Initializer placements and worklet class copies have separate
            // publication owners. A class boundary cannot authorize a native
            // constructor's reference ledger.
            if (mode == .initializer)
                try @import("native_constructor_guard.zig").recordReference(self, node, row.symbol_id, row.flags);
            if (self.private_helper_symbol_ids.contains(self.getSymbolIdAt(source_node) orelse std.math.maxInt(u32)))
                try self.private_helper_symbol_ids.put(self.allocator, @backingInt(row.symbol_id), {});
        }
    }
    return result;
}
