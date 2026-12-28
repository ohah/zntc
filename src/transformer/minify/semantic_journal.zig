//! Exact producer events for in-place syntax minification. No spelling lookup,
//! binding resolution, or replacement SymbolId allocation happens here.
const std = @import("std");
const ast_mod = @import("../../parser/ast.zig");
const symbol_mod = @import("../../semantic/symbol.zig");
const Reference = symbol_mod.Reference;
const Scope = @import("../../semantic/scope.zig").Scope;
const SemanticEditor = @import("../../semantic/editor.zig").SemanticEditor;
const reference_walk = @import("../../semantic/reference_walk.zig");
const NodeProvenance = @import("../../semantic/node_scope_provenance.zig");
const RetirementReceipt = @import("../../semantic/function_retirement_receipt.zig");
const InlineBinding = @import("../../semantic/inlined_binding_retirement.zig");
const statement_coordinates = @import("../../semantic/statement_coordinates.zig");
const ast_walk = @import("../../parser/ast_walk.zig");

/// The initial rows are indices into the journal's immutable snapshot, in
/// source order. Only a copied or moved reference needs a mutable row. The
/// node index addresses the initial rows followed by the edits.
const LiveReferences = struct {
    const Row = struct { reference: Reference, origin: u32 };
    source: []const Reference = &.{},
    index: ast_walk.NodeMap(u32) = .empty,
    initial: std.ArrayList(u32) = .empty,
    edits: std.ArrayList(Row) = .empty,

    fn deinit(self: *LiveReferences, allocator: std.mem.Allocator) void {
        self.index.deinit(allocator);
        self.initial.deinit(allocator);
        self.edits.deinit(allocator);
        allocator.free(self.source);
    }

    fn at(self: *const LiveReferences, i: u32) Row {
        if (i >= self.initial.items.len) return self.edits.items[i - self.initial.items.len];
        const origin = self.initial.items[i];
        return .{ .reference = self.source[origin], .origin = origin };
    }

    fn row(self: *const LiveReferences, node: u32) ?Row {
        return self.at(self.index.get(node) orelse return null);
    }

    fn get(self: *const LiveReferences, node: u32) ?Reference {
        return if (self.row(node)) |found| found.reference else null;
    }

    fn appendEdit(self: *LiveReferences, allocator: std.mem.Allocator, value: Row) std.mem.Allocator.Error!u32 {
        const i = self.initial.items.len + self.edits.items.len;
        try self.edits.append(allocator, value);
        return @intCast(i);
    }

    fn put(self: *LiveReferences, allocator: std.mem.Allocator, node: u32, reference: Reference, origin: u32) std.mem.Allocator.Error!void {
        const i = try self.appendEdit(allocator, .{ .reference = reference, .origin = origin });
        try self.index.put(allocator, node, i);
    }

    fn replace(self: *LiveReferences, allocator: std.mem.Allocator, i: *u32, value: Row) std.mem.Allocator.Error!void {
        if (i.* < self.initial.items.len) {
            i.* = try self.appendEdit(allocator, value);
        } else {
            self.edits.items[i.* - self.initial.items.len] = value;
        }
    }
};

pub const SemanticJournal = struct {
    pub const Error = std.mem.Allocator.Error || error{ InvalidReferenceIdentity, ScopeOwnerConflict };
    pub const BaselineEdge = struct {
        reference: Reference,
        node: ast_mod.Node,
        attached_symbol: ?u32,
        reason: enum { absent_runtime_edge, replaced_symbol },
    };
    pub const IdentityMaps = struct {
        domain: *const ast_mod.Ast,
        root: ast_mod.NodeIndex,
        symbol_ids: []const ?u32,
        owners: *const std.AutoHashMapUnmanaged(u32, u32),
        expressions: *const NodeProvenance.Map,
        class_self: *const std.AutoHashMapUnmanaged(u32, u32),
        symbols: []const symbol_mod.Symbol,
        scopes: []const Scope,
        scope_maps: []const std.StringHashMapUnmanaged(usize),
        source_epoch: u32 = 0,
        source_scope_count: ?usize = null,
        /// What `root` contains, when the caller knows it already.
        program: ?*const reference_walk.Program = null,
    };
    pub const Event = struct {
        source: u32,
        target: u32,
        source_owner: ?u32,
        target_owner: ?u32,
        source_expression: ?NodeProvenance.Entry,
        source_class_self: ?u32,
        inline_scope: ?SemanticEditor.EmptyArrowScopeElision = null,
        source_payload: ast_mod.Node,
        target_payload: ast_mod.Node,
        source_reference: ?Reference,
    };
    pub const DiscardedOwner = struct { node: ast_mod.NodeIndex, scope: @import("../../semantic/scope.zig").ScopeId };
    pub const DiscardedCatch = struct { before: symbol_mod.Symbol, declaration: Reference, binding: ast_mod.Node };
    pub const DiscardedBranch = struct {
        branch: @import("../../semantic/generated_branch_retirement.zig").Branch,
        nodes: []const u32,
        owners: []const DiscardedOwner,
        catches: []const DiscardedCatch,
    };
    /// The row in `references.source` that declares a node.
    declarations: ast_walk.NodeMap(u32) = .empty,
    discarded_branches: std.ArrayList(DiscardedBranch) = .empty,
    allocator: std.mem.Allocator,
    domain: *const ast_mod.Ast,
    inactive_bindings: std.ArrayList(RetirementReceipt.InactiveBindingAnchor) = .empty,
    reference_steps: std.ArrayList(RetirementReceipt.ReferenceStep) = .empty,
    source_expressions: NodeProvenance.Map = .empty,
    baseline_edges: std.ArrayList(BaselineEdge) = .empty,
    events: std.ArrayList(Event) = .empty,
    function_name_elisions: std.ArrayList(@import("../../semantic/function_name_retirement.zig").Elision) = .empty,
    references: LiveReferences = .{},
    targets: std.AutoHashMapUnmanaged(u32, void) = .empty,
    inlined_bindings: std.ArrayList(InlineBinding.Event) = .empty,
    baseline_scopes: []const Scope = &.{},
    source_epoch: u32 = 0,
    source_scope_count: usize = 0,
    failure: ?Error = null,
    owners: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    expressions: NodeProvenance.Map = .empty,
    class_self: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    scopes: std.ArrayList(Scope) = .empty,
    symbols: []const symbol_mod.Symbol = &.{},
    scope_maps: []const std.StringHashMapUnmanaged(usize) = &.{},

    /// Sufficient for the reference checks in init when no edit is possible.
    /// Reject any shared anchor here, even between declarations and uses.
    /// Large indices and ambiguous cases still go through the full journal.
    pub fn hasDistinctAnchors(references: []const Reference, nodes: usize, ids: usize) bool {
        var occupied: std.StaticBitSet(256) = .empty;
        for (references) |ref| {
            const node = if (ref.flags.declare) ref.declaration_node_index else ref.node_index;
            if (node.isNone()) continue;
            const raw = @backingInt(node);
            if (raw >= nodes or raw >= ids or raw >= occupied.capacity() or occupied.isSet(raw)) return false;
            occupied.set(raw);
        }
        return true;
    }

    pub fn init(allocator: std.mem.Allocator, references: []const Reference, maps: IdentityMaps) Error!SemanticJournal {
        var self: SemanticJournal = .{ .allocator = allocator, .domain = maps.domain };
        errdefer self.deinit();
        self.references.source = try allocator.dupe(Reference, references);
        try self.declarations.ensureNodes(allocator, maps.domain.nodes.items.len);
        for (references, 0..) |row, i| if (row.flags.declare and !row.declaration_node_index.isNone()) {
            const entry = try self.declarations.getOrPut(allocator, @backingInt(row.declaration_node_index));
            if (entry.found_existing) return error.InvalidReferenceIdentity;
            entry.value_ptr.* = @intCast(i);
        };
        self.source_expressions = try maps.expressions.clone(allocator);
        var own: reference_walk.Program = .{};
        defer own.deinit(allocator);
        const program = maps.program orelse known: {
            own = try reference_walk.collectProgram(allocator, maps.domain, maps.root);
            break :known &own;
        };
        const runtime = &program.uses;
        try self.references.index.ensureNodes(allocator, maps.domain.nodes.items.len);
        try self.references.initial.ensureTotalCapacityPrecise(allocator, @min(references.len, runtime.count()));
        for (references, 0..) |reference, i| {
            if (reference.flags.declare or reference.node_index.isNone()) continue;
            const raw = @backingInt(reference.node_index);
            if (raw >= maps.domain.nodes.items.len or raw >= maps.symbol_ids.len) return error.InvalidReferenceIdentity;
            const attached = maps.symbol_ids[raw];
            if (!runtime.contains(raw) or attached != @as(?u32, @backingInt(reference.symbol_id))) {
                if (!reference.flags.type_context and !reference.flags.value_as_type) try self.baseline_edges.append(allocator, .{
                    .reference = reference,
                    .node = maps.domain.nodes.items[raw],
                    .attached_symbol = attached,
                    .reason = if (!runtime.contains(raw)) .absent_runtime_edge else .replaced_symbol,
                });
                continue;
            }
            if (self.references.index.contains(raw)) return error.InvalidReferenceIdentity;
            try self.references.index.put(allocator, raw, @intCast(self.references.initial.items.len));
            try self.references.initial.append(allocator, @intCast(i));
        }
        // Only source declaration-shaped anchors already detached before minify.
        // This is a snapshot, not permission to sweep unrelated inactive IDs.
        // Visit only holes in the reachable set. A caller may supply a
        // shorter set, in which case the tail is also detached. Most files
        // never need the extra index of historical reference rows.
        const limit = @min(maps.domain.nodes.items.len, maps.symbol_ids.len);
        var row_nodes: ?std.DynamicBitSet = null;
        defer if (row_nodes) |*rows| rows.deinit();
        var detached = program.reachable.present.iterator(.{ .kind = .unset });
        var tail = program.reachable.values.len;
        while (true) {
            const raw = detached.next() orelse blk: {
                if (tail >= limit) break;
                tail += 1;
                break :blk tail - 1;
            };
            if (raw >= limit) break;
            const sid = maps.symbol_ids[raw] orelse continue;
            if (sid >= maps.symbols.len) continue;
            const node = maps.domain.nodes.items[raw];
            const symbol = maps.symbols[sid];
            if ((symbol.kind != .variable_let and symbol.kind != .variable_const) or !std.meta.eql(node.span, symbol.name)) continue;
            switch (node.tag) {
                .binding_identifier, .identifier_reference => {},
                else => continue,
            }
            if (row_nodes == null) {
                row_nodes = try std.DynamicBitSet.initEmpty(allocator, limit);
                for (references) |row| {
                    if (!row.node_index.isNone() and @backingInt(row.node_index) < limit) row_nodes.?.set(@backingInt(row.node_index));
                    if (!row.declaration_node_index.isNone() and @backingInt(row.declaration_node_index) < limit) row_nodes.?.set(@backingInt(row.declaration_node_index));
                }
            }
            if (row_nodes.?.isSet(raw)) continue;
            try self.inactive_bindings.append(allocator, .{ .node = @fromBackingInt(@intCast(raw)), .symbol_id = @fromBackingInt(sid), .before_node = node });
        }
        self.owners = try maps.owners.clone(allocator);
        self.expressions = try maps.expressions.clone(allocator);
        self.class_self = try maps.class_self.clone(allocator);
        try self.scopes.appendSlice(allocator, maps.scopes);
        self.baseline_scopes = maps.scopes;
        self.source_epoch = maps.source_epoch;
        self.source_scope_count = maps.source_scope_count orelse maps.scopes.len;
        self.symbols = maps.symbols;
        self.scope_maps = maps.scope_maps;
        return self;
    }

    pub fn deinit(self: *SemanticJournal) void {
        self.declarations.deinit(self.allocator);
        for (self.discarded_branches.items) |source| {
            self.allocator.free(source.nodes);
            self.allocator.free(source.owners);
            self.allocator.free(source.catches);
        }
        self.discarded_branches.deinit(self.allocator);
        self.inactive_bindings.deinit(self.allocator);
        self.reference_steps.deinit(self.allocator);
        self.inlined_bindings.deinit(self.allocator);
        self.events.deinit(self.allocator);
        self.function_name_elisions.deinit(self.allocator);
        self.source_expressions.deinit(self.allocator);
        self.baseline_edges.deinit(self.allocator);
        self.references.deinit(self.allocator);
        self.targets.deinit(self.allocator);
        self.owners.deinit(self.allocator);
        self.expressions.deinit(self.allocator);
        self.class_self.deinit(self.allocator);
        self.scopes.deinit(self.allocator);
    }

    /// Actual name-slot producer event, captured before the slot is cleared.
    pub fn recordFunctionNameElision(self: *SemanticJournal, ast: *const ast_mod.Ast, owner: u32, ids: []const ?u32) bool {
        if (self.failure != null) return false;
        if (ast != self.domain or owner >= ast.nodes.items.len) {
            self.failure = error.InvalidReferenceIdentity;
            return false;
        }
        const node = ast.nodes.items[owner];
        if (node.tag != .function_expression or !ast.hasExtra(node.data.extra, ast_mod.FunctionExtra.flags)) {
            self.failure = error.InvalidReferenceIdentity;
            return false;
        }
        const name = ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name);
        if (name.isNone() or @backingInt(name) >= ids.len or ids[@backingInt(name)] == null) {
            self.failure = error.InvalidReferenceIdentity;
            return false;
        }
        self.function_name_elisions.append(self.allocator, .{ .owner = @fromBackingInt(owner), .owner_node = node, .name = name, .name_node = ast.getNode(name), .symbol_id = @fromBackingInt(ids[@backingInt(name)].?), .parameters = ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.params), .body = ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.body) }) catch |err| {
            self.failure = err;
            return false;
        };
        return true;
    }

    /// Capture only the declaration selected by tryInlineDecl, before either
    /// the read or statement is overwritten. Later cleanup consumes this tuple.
    pub fn recordInlinedLocalBinding(self: *SemanticJournal, ast: *const ast_mod.Ast, statement: u32, declarator: u32, binding: u32, initializer: u32, read: u32, sid: u32, wrapped: bool, ids: []const ?u32) bool {
        if (self.failure != null) return false;
        self.captureInlinedLocalBinding(ast, statement, declarator, binding, initializer, read, sid, wrapped, ids) catch |err| {
            self.failure = err;
            return false;
        };
        return true;
    }

    fn captureInlinedLocalBinding(self: *SemanticJournal, ast: *const ast_mod.Ast, statement: u32, declarator: u32, binding: u32, initializer: u32, read: u32, sid: u32, wrapped: bool, ids: []const ?u32) Error!void {
        if (ast != self.domain or sid >= self.symbols.len) return error.InvalidReferenceIdentity;
        for ([_]u32{ statement, declarator, binding, initializer, read }) |raw| if (raw >= ast.nodes.items.len) return error.InvalidReferenceIdentity;
        if (binding >= ids.len or ids[binding] != sid or read >= ids.len or ids[read] != sid) return error.InvalidReferenceIdentity;
        const before = self.symbols[sid];
        if ((before.kind != .variable_let and before.kind != .variable_const) or before.isExported() or before.write_count != 0 or before.scope_id.isNone() or before.scope_id.toIndex() >= self.baseline_scopes.len) return error.InvalidReferenceIdentity;
        const actual_read = self.references.get(read) orelse return error.InvalidReferenceIdentity;
        if (@backingInt(actual_read.symbol_id) != sid or !actual_read.flags.read or actual_read.flags.write or actual_read.flags.declare or actual_read.scope_id.isNone() or actual_read.scope_id.toIndex() >= self.baseline_scopes.len or ast.nodes.items[read].tag != .identifier_reference) return error.InvalidReferenceIdentity;
        var declaration: ?Reference = null;
        for (self.references.source) |row| {
            if (@backingInt(row.symbol_id) != sid or !row.flags.declare) continue;
            if (declaration != null or !row.node_index.isNone() or @backingInt(row.declaration_node_index) != binding or row.scope_id != before.scope_id or !std.meta.eql(row.flags, @as(symbol_mod.ReferenceFlags, .{ .declare = true }))) return error.InvalidReferenceIdentity;
            declaration = row;
        }
        const source_statement = ast.nodes.items[statement];
        if (source_statement.tag != .variable_declaration or ast.nodes.items[declarator].tag != .variable_declarator or ast.nodes.items[binding].tag != .binding_identifier or !ast.hasExtra(source_statement.data.extra, 2)) return error.InvalidReferenceIdentity;
        try self.inlined_bindings.append(self.allocator, .{
            .read_origin = self.originOf(read) orelse return error.InvalidReferenceIdentity,
            .read_step_count = self.reference_steps.items.len,
            .domain = ast,
            .symbol_id = @fromBackingInt(sid),
            .before = before,
            .statement = @fromBackingInt(statement),
            .statement_node = source_statement,
            .declaration = declaration orelse return error.InvalidReferenceIdentity,
            .binding = @fromBackingInt(binding),
            .binding_node = ast.nodes.items[binding],
            .initializer_node = ast.nodes.items[initializer],
            .wrapped_initializer = wrapped,
            .witness = .{
                .declarator = @fromBackingInt(declarator),
                .declarator_node = ast.nodes.items[declarator],
                .initializer = @fromBackingInt(initializer),
                .read = @fromBackingInt(read),
                .read_node = ast.nodes.items[read],
                .read_reference = actual_read,
                .statement_kind = ast.extra_data.items[source_statement.data.extra],
                .source_epoch = self.source_epoch,
                .source_frame = self.baseline_scopes[before.scope_id.toIndex()],
                .read_frame = self.baseline_scopes[actual_read.scope_id.toIndex()],
            },
        });
    }

    /// Called before the AST and its attached ID are overwritten. The map is
    /// updated in event order, so later copies can use an earlier target.
    /// Minify's existing void API records failure; the owner must call apply
    /// and propagate it before publishing candidate AST/graph/output.
    pub fn recordCopy(self: *SemanticJournal, ast: *const ast_mod.Ast, source: u32, target: u32, ids: []const ?u32) void {
        if (self.failure != null) return;
        if (ast != self.domain) {
            self.failure = error.InvalidReferenceIdentity;
            return;
        }
        if (source == target) return;
        self.recordCopyFallible(ast, source, target, ids) catch |err| {
            self.failure = err;
        };
    }

    fn recordCopyFallible(self: *SemanticJournal, ast: *const ast_mod.Ast, source: u32, target: u32, ids: []const ?u32) Error!void {
        if (source >= ast.nodes.items.len or target >= ast.nodes.items.len or source >= ids.len or target >= ids.len)
            return error.InvalidReferenceIdentity;
        const node = ast.nodes.items[source];
        const is_reference = node.tag == .identifier_reference or node.tag == .assignment_target_identifier or node.tag == .jsx_identifier;
        const source_reference = if (is_reference) self.references.get(source) else null;
        var next: ?Reference = null;
        if (is_reference) {
            if (ids[source]) |id| {
                var reference = self.references.get(source) orelse return error.InvalidReferenceIdentity;
                if (@backingInt(reference.symbol_id) != id) return error.InvalidReferenceIdentity;
                // Alias inlining keeps the target read's statement location.
                // A parent expression without a row inherits its child location.
                if (self.references.get(target)) |previous| {
                    reference.scope_id = previous.scope_id;
                    reference.stmt_idx = previous.stmt_idx;
                    reference.scope_stmt_idx = previous.scope_stmt_idx;
                }
                reference.node_index = @fromBackingInt(target);
                next = reference;
            } else if (source_reference != null) return error.InvalidReferenceIdentity;
        }
        const origin = if (source_reference != null) self.references.row(source).?.origin else 0;
        const read_origin = if (source_reference != null) self.references.source[origin] else null;
        try self.reference_steps.append(self.allocator, .{ .kind = .copy, .source = @fromBackingInt(source), .target = @fromBackingInt(target), .source_reference = source_reference, .target_reference = self.references.get(target), .result_reference = next, .read_origin = read_origin });
        const source_owner = self.owners.get(source);
        const target_owner = self.owners.get(target);
        if (target_owner != null and target_owner != source_owner) return error.ScopeOwnerConflict;
        const source_expression = self.expressions.get(@fromBackingInt(source));
        const source_class_self = self.class_self.get(source);
        try self.events.append(self.allocator, .{ .source = source, .target = target, .source_owner = source_owner, .target_owner = target_owner, .source_expression = source_expression, .source_class_self = source_class_self, .source_payload = node, .target_payload = ast.nodes.items[target], .source_reference = source_reference });
        if (source_owner) |owner| try self.owners.put(self.allocator, target, owner) else _ = self.owners.remove(target);
        if (source_expression) |entry| try self.expressions.put(self.allocator, @fromBackingInt(target), entry) else _ = self.expressions.remove(@fromBackingInt(target));
        if (source_class_self) |id| try self.class_self.put(self.allocator, target, id) else _ = self.class_self.remove(target);
        try self.targets.put(self.allocator, target, {});
        if (next) |reference| try self.references.put(self.allocator, target, reference, origin) else _ = self.references.index.remove(target);
    }

    fn originOf(self: *const SemanticJournal, node: u32) ?Reference {
        return if (self.references.row(node)) |found| self.references.source[found.origin] else null;
    }

    /// Consume the actual selected read when a compound wrap emits no copy.
    pub fn recordReadConsumption(self: *SemanticJournal, ast: *const ast_mod.Ast, read: u32, ids: []const ?u32) void {
        if (self.failure != null) return;
        self.recordReadConsumptionFallible(ast, read, ids) catch |err| {
            self.failure = err;
        };
    }

    fn recordReadConsumptionFallible(self: *SemanticJournal, ast: *const ast_mod.Ast, read: u32, ids: []const ?u32) Error!void {
        if (ast != self.domain or read >= ids.len or read >= ast.nodes.items.len) return error.InvalidReferenceIdentity;
        const before = self.references.get(read) orelse return error.InvalidReferenceIdentity;
        const origin = self.originOf(read).?;
        if (ids[read] != @as(?u32, @backingInt(before.symbol_id)) or ast.nodes.items[read].tag != .identifier_reference or !before.flags.read or before.flags.write or before.flags.declare) return error.InvalidReferenceIdentity;
        try self.reference_steps.append(self.allocator, .{ .kind = .consume, .source = @fromBackingInt(read), .target = @fromBackingInt(read), .source_reference = before, .target_reference = before, .result_reference = null, .read_origin = origin });
        _ = self.references.index.remove(read);
    }

    /// A parameterless, synchronous, non-dynamic arrow with no own binding
    /// can disappear while preserving its inherited lexical environment.
    /// Failure to prove this is an optional-optimization refusal, not an error.
    pub fn recordInlineArrow(self: *SemanticJournal, ast: *const ast_mod.Ast, owner: u32, target: u32) bool {
        if (self.failure != null) return false;
        if (ast != self.domain) {
            self.failure = error.InvalidReferenceIdentity;
            return false;
        }
        const scope = self.owners.get(owner) orelse return false;
        if (scope >= self.scopes.items.len or scope >= self.scope_maps.len or owner >= ast.nodes.items.len) return false;
        const source = ast.nodes.items[owner];
        if (source.tag != .arrow_function_expression or ast.functionParams(source).len != 0 or
            !ast.hasExtra(source.data.extra, ast_mod.ArrowExtra.flags) or
            ast.readExtra(source.data.extra, ast_mod.ArrowExtra.flags) & ast_mod.ArrowFlags.is_async != 0) return false;
        const frame = self.scopes.items[scope];
        if (frame.parent.isNone() or frame.parent.toIndex() >= self.scopes.items.len or
            frame.kind != .function or frame.blocksMangling() or frame.symbol_count != 0 or
            self.scope_maps[scope].count() != 0 or
            frame.is_strict != self.scopes.items[frame.parent.toIndex()].is_strict) return false;
        for (self.symbols) |symbol| if (symbol.scope_id.toIndex() == scope) return false;
        var references = self.references.index.iterator();
        while (references.next()) |entry| {
            const reference = self.references.at(entry.value_ptr.*).reference;
            if (reference.scope_id.toIndex() != scope) continue;
            if (@backingInt(reference.symbol_id) >= self.symbols.len) return false;
            const binding_scope = self.symbols[@backingInt(reference.symbol_id)].scope_id;
            var cursor = frame.parent;
            var visible = false;
            var hops: usize = 0;
            while (!cursor.isNone() and cursor.toIndex() < self.scopes.items.len and hops < self.scopes.items.len) : (hops += 1) {
                if (cursor == binding_scope) {
                    visible = true;
                    break;
                }
                cursor = self.scopes.items[cursor.toIndex()].parent;
            }
            if (!visible) return false;
        }
        const plan: SemanticEditor.EmptyArrowScopeElision = .{ .owner = @fromBackingInt(owner), .scope = @fromBackingInt(scope), .parent = frame.parent, .source = source };
        self.events.append(self.allocator, .{ .source = owner, .target = target, .source_owner = scope, .target_owner = null, .source_expression = null, .source_class_self = null, .inline_scope = plan, .source_payload = source, .target_payload = ast.nodes.items[target], .source_reference = null }) catch |err| {
            self.failure = err;
            return false;
        };
        _ = self.owners.remove(owner);
        for (self.scopes.items) |*child| if (child.parent.toIndex() == scope) {
            child.parent = frame.parent;
        };
        references = self.references.index.iterator();
        while (references.next()) |entry| {
            var row = self.references.at(entry.value_ptr.*);
            if (row.reference.scope_id.toIndex() != scope) continue;
            const before = row.reference;
            row.reference.scope_id = frame.parent;
            self.references.replace(self.allocator, entry.value_ptr, row) catch |err| {
                self.failure = err;
                return false;
            };
            self.reference_steps.append(self.allocator, .{ .kind = .empty_arrow_elide, .source = before.node_index, .target = before.node_index, .source_reference = before, .target_reference = before, .result_reference = row.reference, .read_origin = self.references.source[row.origin], .scope = @fromBackingInt(scope), .parent = frame.parent }) catch |err| {
                self.failure = err;
                return false;
            };
        }
        var expressions = self.expressions.valueIterator();
        while (expressions.next()) |entry| if (entry.scope.toIndex() == scope) {
            entry.scope = frame.parent;
        };
        return true;
    }

    /// Called by the actual foldIf producer before its controlling edge is
    /// overwritten. A missing retirement proof prevents only that edit.
    pub fn recordDiscardedBranch(self: *SemanticJournal, ast: *const ast_mod.Ast, control: u32, dropped: ast_mod.NodeIndex, kept: ast_mod.NodeIndex, truthy: bool) bool {
        if (self.failure != null) return false;
        return self.recordDiscardedBranchFallible(ast, control, dropped, kept, truthy) catch |err| {
            self.failure = err;
            return false;
        };
    }

    /// Retiring such a branch needs its whole subtree dead, so no declaration can be left behind.
    pub fn ownsGeneratedScope(self: *SemanticJournal, ast: *const ast_mod.Ast, root: ast_mod.NodeIndex) bool {
        const nodes = @import("../../parser/ast_walk.zig").collectReachableNodeIndicesFrom(self.allocator, ast, root) catch return true;
        defer self.allocator.free(nodes);
        for (nodes) |raw| if (self.owners.get(raw)) |scope| if (scope >= self.source_scope_count) return true;
        return false;
    }

    fn recordDiscardedBranchFallible(self: *SemanticJournal, ast: *const ast_mod.Ast, control: u32, dropped: ast_mod.NodeIndex, kept: ast_mod.NodeIndex, truthy: bool) Error!bool {
        const Generated = @import("../../semantic/generated_branch_retirement.zig");
        const Drop = @import("../../semantic/source_drop_registry.zig");
        if (ast != self.domain or control >= ast.nodes.items.len) return error.InvalidReferenceIdentity;
        if (dropped.isNone()) return true;
        const control_node = ast.nodes.items[control];
        if (control_node.tag != .if_statement or
            (if (truthy) control_node.data.ternary.c else control_node.data.ternary.b) != dropped or
            (if (truthy) control_node.data.ternary.b else control_node.data.ternary.c) != kept) return error.InvalidReferenceIdentity;
        const nodes = try @import("../../parser/ast_walk.zig").collectReachableNodeIndicesFrom(self.allocator, ast, dropped);
        errdefer self.allocator.free(nodes);
        var owners: std.ArrayList(DiscardedOwner) = .empty;
        errdefer owners.deinit(self.allocator);
        var catches: std.ArrayList(DiscardedCatch) = .empty;
        errdefer catches.deinit(self.allocator);
        for (nodes) |raw| {
            if (self.owners.get(raw)) |scope| try owners.append(self.allocator, .{ .node = @fromBackingInt(raw), .scope = @fromBackingInt(scope) });
            const declaration = self.references.source[self.declarations.get(raw) orelse continue];
            const sid = @backingInt(declaration.symbol_id);
            if (sid >= self.symbols.len) return error.InvalidReferenceIdentity;
            const before = self.symbols[sid];
            if (before.kind != .catch_binding or before.synthetic_name.len == 0) continue;
            try catches.append(self.allocator, .{ .before = before, .declaration = declaration, .binding = ast.nodes.items[raw] });
        }
        var generated_owner = false;
        for (owners.items) |owner| if (owner.scope.toIndex() >= self.source_scope_count) {
            generated_owner = true;
            break;
        };
        if (!generated_owner) {
            self.allocator.free(nodes);
            owners.deinit(self.allocator);
            catches.deinit(self.allocator);
            return true;
        }
        const root_scope = self.owners.get(@backingInt(dropped)) orelse {
            self.allocator.free(nodes);
            owners.deinit(self.allocator);
            catches.deinit(self.allocator);
            return false;
        };
        const condition = Drop.Node.capture(ast, control_node.data.ternary.a) orelse return error.InvalidReferenceIdentity;
        const actual = (try Generated.literalTruthiness(self.allocator, ast, condition)) orelse {
            self.allocator.free(nodes);
            owners.deinit(self.allocator);
            catches.deinit(self.allocator);
            return false;
        };
        if (actual != truthy or ast.getNode(dropped).tag != .block_statement) return error.InvalidReferenceIdentity;
        const control_snapshot = Drop.Node.capture(ast, @fromBackingInt(control)) orelse return error.InvalidReferenceIdentity;
        const source: DiscardedBranch = .{
            .branch = .{ .control = control_snapshot, .condition = condition, .dropped = Drop.Node.capture(ast, dropped) orelse return error.InvalidReferenceIdentity, .kept = if (kept.isNone()) null else Drop.Node.capture(ast, kept) orelse return error.InvalidReferenceIdentity, .control_after = control_snapshot, .source_epoch = self.source_epoch, .root_scope = @fromBackingInt(root_scope), .truthy = truthy },
            .nodes = nodes,
            .owners = try owners.toOwnedSlice(self.allocator),
            .catches = try catches.toOwnedSlice(self.allocator),
        };
        errdefer self.allocator.free(source.owners);
        errdefer self.allocator.free(source.catches);
        try self.discarded_branches.append(self.allocator, source);
        return true;
    }

    /// Phase 1 has already consumed the exact removed runtime references.
    /// Retire only the catch declarations and generated owners selected by
    /// real discarded-edge receipts; stable symbol/scope rows remain intact.
    pub fn retireDiscardedGeneratedBranches(self: *const SemanticJournal, editor: *SemanticEditor, root: ast_mod.NodeIndex, receipt: RetirementReceipt.ApplicationReceipt) !void {
        if (self.discarded_branches.items.len == 0) return;
        if (receipt.domain != self.domain or editor.ast != self.domain) return error.InvalidReferenceIdentity;
        const Generated = @import("../../semantic/generated_branch_retirement.zig");
        const Drop = @import("../../semantic/source_drop_registry.zig");
        const History = @import("../../semantic/scope_frame_history.zig");
        const live_nodes = try @import("../../parser/ast_walk.zig").collectReachableNodeIndicesFrom(self.allocator, editor.ast, root);
        defer self.allocator.free(live_nodes);
        var live = try std.DynamicBitSet.initEmpty(self.allocator, editor.ast.nodes.items.len);
        defer live.deinit();
        for (live_nodes) |raw| live.set(raw);
        var removal_capacity: usize = 0;
        for (self.discarded_branches.items) |source| removal_capacity += source.owners.len;
        try editor.scope_history.events.ensureUnusedCapacity(editor.allocator, removal_capacity);
        var history = editor.scopeHistoryView();
        var index = try History.validateAndIndex(self.allocator, editor.ast, editor.scopes.items, &editor.scope_owner_map, &history, null);
        defer index.deinit(self.allocator);
        if (!index.valid) return error.ScopeOwnerConflict;
        for (self.discarded_branches.items) |source| {
            var branch = source.branch;
            branch.control_after = Drop.Node.capture(editor.ast, branch.control.index) orelse return error.InvalidReferenceIdentity;
            var prepared = (try Generated.prepare(self.allocator, editor.ast, branch, &live, &index)) orelse return error.InvalidReferenceIdentity;
            defer prepared.deinit(self.allocator);
            for (source.nodes) |raw| if (raw >= live.capacity() or live.isSet(raw)) return error.InvalidReferenceIdentity;
            for (source.catches) |caught| {
                const sid = @backingInt(caught.declaration.symbol_id);
                if (editor.source_owned_retirements.contains(sid)) continue;
                const scope = caught.before.scope_id;
                if (scope.isNone() or scope.toIndex() < history.source_scopes.len or scope.toIndex() >= editor.scopes.items.len or
                    caught.before.origin_scope != scope or editor.scopes.items[scope.toIndex()].kind != .catch_clause or
                    sid >= editor.symbols.items.len) return error.InvalidReferenceIdentity;
                const binding = caught.declaration.declaration_node_index;
                if (binding.isNone() or @backingInt(binding) >= editor.symbol_ids.items.len or
                    editor.symbol_ids.items[@backingInt(binding)] != sid or !prepared.members.contains(@backingInt(binding))) return error.InvalidReferenceIdentity;
                var catch_owner: ?Drop.Node = null;
                for (source.owners) |owner| {
                    if (owner.scope != scope) continue;
                    const snapshot = Drop.Node.capture(editor.ast, owner.node) orelse return error.InvalidReferenceIdentity;
                    if (snapshot.tag != .catch_clause or Generated.node(snapshot).data.binary.left != binding or
                        editor.scope_owner_map.get(@backingInt(owner.node)) != @as(?u32, @backingInt(scope)) or catch_owner != null) return error.ScopeOwnerConflict;
                    catch_owner = snapshot;
                }
                const owner = catch_owner orelse return error.ScopeOwnerConflict;
                if (!Generated.ownerAt(&index, scope, owner.index, branch.source_epoch)) return error.ScopeOwnerConflict;
                var expected = caught.before;
                expected.reference_count = 0;
                expected.write_count = 0;
                if (!@import("../../semantic/source_owned_retirement.zig").equalSymbol(expected, editor.symbols.items[sid])) return error.InvalidReferenceIdentity;
                for (editor.references.items) |row| if (@backingInt(row.symbol_id) == sid and !row.flags.declare) return error.InvalidReferenceIdentity;
                const frame = index.frameAt(scope, branch.source_epoch) orelse return error.ScopeOwnerConflict;
                const witness: @import("../../semantic/source_owned_retirement.zig").Witness = .{
                    .symbol_id = caught.declaration.symbol_id,
                    .before = caught.before,
                    .declaration = caught.declaration,
                    .declaration_node = caught.binding,
                    .source_owner = branch.dropped.index,
                    .source_owner_node = Generated.node(branch.dropped),
                    .source_scope = scope,
                    .source_parent = frame.parent,
                    .source_name = binding,
                    .source_name_symbol = caught.declaration.symbol_id,
                    .closure_scope = scope,
                    .closure_parent = frame.parent,
                    .reason = .generated_branch,
                    .generated_branch = .{ .branch = branch, .catch_owner = owner, .catch_scope = scope },
                };
                try editor.source_owned_retirements.ensureUnusedCapacity(editor.allocator, 1);
                _ = try editor.removeDeclarationAtNode(binding, caught.declaration.symbol_id);
                editor.symbol_ids.items[@backingInt(binding)] = null;
                var keys: std.ArrayList([]const u8) = .empty;
                defer keys.deinit(self.allocator);
                var names = editor.scope_maps.items[scope.toIndex()].iterator();
                while (names.next()) |name| if (name.value_ptr.* == sid) try keys.append(self.allocator, name.key_ptr.*);
                if (keys.items.len == 0 or editor.scopes.items[scope.toIndex()].symbol_count == 0) return error.ScopeOwnerConflict;
                for (keys.items) |key| _ = editor.scope_maps.items[scope.toIndex()].remove(key);
                editor.scopes.items[scope.toIndex()].symbol_count -= 1;
                _ = editor.node_scope_provenance.remove(binding);
                editor.source_owned_retirements.putAssumeCapacity(sid, witness);
            }
            for (source.owners) |owner| {
                if (owner.scope.toIndex() < history.source_scopes.len) continue;
                if (editor.scope_owner_map.get(@backingInt(owner.node))) |scope| {
                    if (scope != @backingInt(owner.scope) or editor.scope_maps.items[scope].count() != 0) return error.ScopeOwnerConflict;
                    _ = try editor.removeScopeOwner(owner.node);
                }
            }
            // Build the selected scope set once; alias rejection is linear in
            // this receipt plus current owners, never owners times owners.
            var retired_scopes: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer retired_scopes.deinit(self.allocator);
            for (source.owners) |owner| {
                if (owner.scope.toIndex() >= history.source_scopes.len)
                    try retired_scopes.put(self.allocator, @backingInt(owner.scope), {});
            }
            var remaining = editor.scope_owner_map.iterator();
            while (remaining.next()) |entry| {
                if (retired_scopes.contains(entry.value_ptr.*)) return error.ScopeOwnerConflict;
            }
        }
    }

    /// Drain into the caller's candidate editor. Original inputs remain owned
    /// by the caller. A failure must discard this candidate, never reanalyze it.
    pub fn apply(self: *const SemanticJournal, editor: *SemanticEditor, root: ast_mod.NodeIndex, origins: ?*std.AutoHashMapUnmanaged(u32, u32), class_self: ?*std.AutoHashMapUnmanaged(u32, u32)) !void {
        var program = try reference_walk.collectProgram(self.allocator, editor.ast, root);
        defer program.deinit(self.allocator);
        const receipt = try self.applyReferenceAndOwnerEdits(editor, root, &program, origins, class_self);
        defer self.freeApplicationReceipt(receipt);
        try self.retireDiscardedGeneratedBranches(editor, root, receipt);
        try self.retireInlinedBindings(editor, root, receipt);
        try self.retireDeadDeclarationAnchors(editor, &program.reachable, class_self);
    }

    /// Phase 1 leaves every declaration row intact. A source-owned function
    /// consumer must run between this phase and generic declaration retirement.
    /// `program` is what `root` contains after minification, also for the steps that follow.
    pub fn applyReferenceAndOwnerEdits(self: *const SemanticJournal, editor: *SemanticEditor, root: ast_mod.NodeIndex, program: *const reference_walk.Program, origins: ?*std.AutoHashMapUnmanaged(u32, u32), class_self: ?*std.AutoHashMapUnmanaged(u32, u32)) !RetirementReceipt.ApplicationReceipt {
        if (self.failure) |err| return err;
        if (editor.ast != self.domain or editor.references.items.len != self.references.source.len) return error.InvalidReferenceIdentity;
        for (editor.references.items, self.references.source) |current, source| {
            if (!std.meta.eql(current, source)) return error.InvalidReferenceIdentity;
        }
        const ast = editor.ast;
        const live = &program.uses;
        const reachable = &program.reachable;
        var gone: std.ArrayList(ast_mod.NodeIndex) = .empty;
        defer gone.deinit(self.allocator);
        for (editor.references.items) |reference| {
            if (reference.flags.declare or reference.node_index.isNone()) continue;
            const raw = @backingInt(reference.node_index);
            if (!live.contains(raw) or self.targets.contains(raw) or raw >= editor.symbol_ids.items.len or
                editor.symbol_ids.items[raw] != @as(?u32, @backingInt(reference.symbol_id))) try gone.append(self.allocator, reference.node_index);
        }
        try editor.removeReferences(gone.items);
        var targets = self.targets.keyIterator();
        while (targets.next()) |target| {
            if (!live.contains(target.*)) continue;
            if (self.references.get(target.*)) |reference| {
                try editor.addCopiedReference(@fromBackingInt(target.*), reference.symbol_id, reference.scope_id, reference.flags, reference.stmt_idx, reference.scope_stmt_idx);
            }
        }
        if (origins) |map| for (self.events.items) |event| {
            const origin = map.get(event.source) orelse event.source;
            if (event.target != origin) try map.put(self.allocator, event.target, origin) else _ = map.remove(event.target);
        };
        for (self.events.items) |event| {
            if (event.inline_scope) |plan| {
                try editor.elideEmptyArrowScopeOwner(plan);
                continue;
            }
            const source_node: ast_mod.NodeIndex = @fromBackingInt(event.source);
            const target_node: ast_mod.NodeIndex = @fromBackingInt(event.target);
            if (event.source_owner) |owner| {
                if (editor.scope_owner_map.get(event.source) != owner) return error.ScopeOwnerConflict;
                if (reachable.contains(event.source)) {
                    if (@import("builtin").is_test) ast.emitDiagnostic(.raw, "R1_OWNER_ALIAS source={d}:{s} target={d}:{s} owner={d} program={s}\n", .{ event.source, @tagName(ast.nodes.items[event.source].tag), event.target, @tagName(ast.nodes.items[event.target].tag), owner, ast.source });
                    return error.ScopeOwnerConflict;
                }
                try editor.remapScopeOwnerAfterInPlaceRewrite(source_node, target_node);
            }
            if (event.source_expression) |entry| {
                if (editor.node_scope_provenance.get(target_node)) |existing| {
                    if (!std.meta.eql(existing, entry)) return error.InvalidReferenceIdentity;
                } else try editor.node_scope_provenance.put(editor.allocator, target_node, entry);
            } else _ = editor.node_scope_provenance.remove(target_node);
            if (!reachable.contains(event.source)) _ = editor.node_scope_provenance.remove(source_node);
            if (class_self) |map| {
                if (event.source_class_self) |id| {
                    if (map.get(event.target)) |existing| {
                        if (existing != id) return error.InvalidReferenceIdentity;
                    } else try map.put(editor.allocator, event.target, id);
                } else _ = map.remove(event.target);
                if (!reachable.contains(event.source)) _ = map.remove(event.source);
            } else if (event.source_class_self != null) return error.InvalidReferenceIdentity;
        }
        const own_positions: []const ?statement_coordinates.Context = if (program.positions == null) try statement_coordinates.collect(self.allocator, ast, root) else &.{};
        defer self.allocator.free(own_positions);
        const positions = program.positions orelse own_positions;
        for (editor.references.items) |reference| {
            if (reference.flags.declare or reference.node_index.isNone()) continue;
            const raw = @backingInt(reference.node_index);
            if (raw >= positions.len) return error.InvalidReferenceIdentity;
            const position = positions[raw] orelse return error.InvalidReferenceIdentity;
            try editor.moveReference(reference.node_index, reference.scope_id, position.stmt_idx, position.scope_stmt_idx);
        }
        // Remove only actual dead expression entries, retaining their immutable
        // before tuples in the receipt for the source-owned closure consumer.
        var stale_provenance: std.ArrayList(ast_mod.NodeIndex) = .empty;
        defer stale_provenance.deinit(self.allocator);
        var provenance_nodes = editor.node_scope_provenance.keyIterator();
        while (provenance_nodes.next()) |node| if (!reachable.contains(@backingInt(node.*))) try stale_provenance.append(self.allocator, node.*);
        for (stale_provenance.items) |node| _ = editor.node_scope_provenance.remove(node);
        var reference_changes: std.ArrayList(RetirementReceipt.ReferenceChange) = .empty;
        defer reference_changes.deinit(self.allocator);
        for (self.references.source) |before| {
            if (before.flags.declare or before.node_index.isNone()) continue;
            const after = try editor.referenceForNode(before.node_index);
            if (after == null or !std.meta.eql(before, after.?)) try reference_changes.append(self.allocator, .{ .before = before, .after = after });
        }
        var source_nodes: ast_walk.NodeMap(void) = .empty;
        defer source_nodes.deinit(self.allocator);
        try source_nodes.ensureNodes(self.allocator, ast.nodes.items.len);
        for (self.references.source) |row| if (!row.flags.declare and !row.node_index.isNone()) try source_nodes.put(self.allocator, @backingInt(row.node_index), {});
        for (editor.references.items) |after| {
            if (after.flags.declare or after.node_index.isNone() or source_nodes.contains(@backingInt(after.node_index))) continue;
            try reference_changes.append(self.allocator, .{ .before = null, .after = after });
        }
        var owner_changes: std.ArrayList(RetirementReceipt.OwnerChange) = .empty;
        defer owner_changes.deinit(self.allocator);
        var copies: std.ArrayList(RetirementReceipt.Copy) = .empty;
        defer copies.deinit(self.allocator);
        for (self.events.items) |event| {
            if (event.inline_scope) |plan| {
                try owner_changes.append(self.allocator, .{ .source_owner = plan.owner, .scope = plan.scope, .target_owner = null, .effect = .empty_arrow_elide, .parent = plan.parent });
            } else {
                if (event.source_owner) |scope| try owner_changes.append(self.allocator, .{ .source_owner = @fromBackingInt(event.source), .scope = @fromBackingInt(scope), .target_owner = @as(ast_mod.NodeIndex, @fromBackingInt(event.target)), .effect = .move, .parent = null });
                try copies.append(self.allocator, .{
                    .source = @fromBackingInt(event.source),
                    .target = @fromBackingInt(event.target),
                    .source_node = event.source_payload,
                    .target_node = event.target_payload,
                    .source_reference = event.source_reference,
                    .source_owner = if (event.source_owner) |scope| @as(@import("../../semantic/scope.zig").ScopeId, @fromBackingInt(scope)) else null,
                    .source_reachable = reachable.contains(event.source),
                    .target_reachable = reachable.contains(event.target),
                });
            }
        }
        var provenance_changes: std.ArrayList(RetirementReceipt.ProvenanceChange) = .empty;
        defer provenance_changes.deinit(self.allocator);
        var originals = self.source_expressions.iterator();
        while (originals.next()) |entry| {
            const after = editor.node_scope_provenance.get(entry.key_ptr.*);
            if (after == null or !std.meta.eql(entry.value_ptr.*, after.?)) try provenance_changes.append(self.allocator, .{ .node = entry.key_ptr.*, .before = entry.value_ptr.*, .after = after });
        }
        var current_entries = editor.node_scope_provenance.iterator();
        while (current_entries.next()) |entry| if (!self.source_expressions.contains(entry.key_ptr.*)) {
            try provenance_changes.append(self.allocator, .{ .node = entry.key_ptr.*, .before = null, .after = entry.value_ptr.* });
        };
        const references_owned = try reference_changes.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(references_owned);
        const owners_owned = try owner_changes.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owners_owned);
        const provenance_owned = try provenance_changes.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(provenance_owned);
        const copies_owned = try copies.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(copies_owned);
        const names_owned = try self.allocator.dupe(@import("../../semantic/function_name_retirement.zig").Elision, self.function_name_elisions.items);
        errdefer self.allocator.free(names_owned);
        const inlined_owned = try self.allocator.dupe(InlineBinding.Event, self.inlined_bindings.items);
        errdefer self.allocator.free(inlined_owned);
        // Preserve the original order and scope even for reads since
        // overwritten, removed, or moved to an enclosing arrow's parent.
        const baseline_owned = try self.allocator.alloc(Reference, self.references.initial.items.len);
        errdefer self.allocator.free(baseline_owned);
        for (baseline_owned, self.references.initial.items) |*row, origin| row.* = self.references.source[origin];
        const steps_owned = try self.allocator.dupe(RetirementReceipt.ReferenceStep, self.reference_steps.items);
        errdefer self.allocator.free(steps_owned);
        const inactive_owned = try self.allocator.dupe(RetirementReceipt.InactiveBindingAnchor, self.inactive_bindings.items);
        return .{ .inactive_bindings = inactive_owned, .identity_baseline = baseline_owned, .reference_steps = steps_owned, .inlined_bindings = inlined_owned, .domain = self.domain, .reference_changes = references_owned, .owner_changes = owners_owned, .provenance_changes = provenance_owned, .copies = copies_owned, .function_name_elisions = names_owned };
    }

    pub fn retireInlinedBindings(self: *const SemanticJournal, editor: *SemanticEditor, root: ast_mod.NodeIndex, receipt: RetirementReceipt.ApplicationReceipt) !void {
        if (editor.ast != self.domain or receipt.domain != self.domain) return error.InvalidReferenceIdentity;
        _ = try editor.retireInlinedLocalBindings(receipt.inlined_bindings, root, receipt);
    }

    /// `class_self` forgets the classes that are gone.
    pub fn retireDeadDeclarationAnchors(self: *const SemanticJournal, editor: *SemanticEditor, reachable: *const ast_walk.NodeMap(void), class_self: ?*std.AutoHashMapUnmanaged(u32, u32)) !void {
        if (editor.ast != self.domain) return error.InvalidReferenceIdentity;
        try editor.removeUnreachableDeclarations(reachable, class_self);
    }

    pub fn freeApplicationReceipt(self: *const SemanticJournal, receipt: RetirementReceipt.ApplicationReceipt) void {
        self.allocator.free(receipt.inactive_bindings);
        self.allocator.free(receipt.identity_baseline);
        self.allocator.free(receipt.reference_steps);
        self.allocator.free(receipt.reference_changes);
        self.allocator.free(receipt.owner_changes);
        self.allocator.free(receipt.provenance_changes);
        self.allocator.free(receipt.copies);
        self.allocator.free(receipt.function_name_elisions);
        self.allocator.free(receipt.inlined_bindings);
    }

    /// An old aggregate is consumable only when every counted old edge has
    /// a before tuple and an actual phase-1 removal for this physical domain.
    /// No delta is used to choose a SymbolId or invent a missing reference.
    pub fn accountsForBaselineDeltas(self: *const SemanticJournal, receipt: RetirementReceipt.ApplicationReceipt, deltas: []const u32) !bool {
        if (receipt.domain != self.domain) return error.InvalidReferenceIdentity;
        if (deltas.len != 0 and deltas.len != self.symbols.len) return false;
        const counts = try self.allocator.alloc(u32, self.symbols.len);
        defer self.allocator.free(counts);
        @memset(counts, 0);
        for (self.baseline_edges.items) |edge| {
            const sid = @backingInt(edge.reference.symbol_id);
            if (sid >= counts.len) return error.InvalidReferenceIdentity;
            var accounted = false;
            for (receipt.reference_changes) |change| {
                const before = change.before orelse continue;
                if (!std.meta.eql(before, edge.reference)) continue;
                if (change.after) |after| {
                    if (after.symbol_id == before.symbol_id) return false;
                }
                if (accounted) return error.InvalidReferenceIdentity;
                accounted = true;
            }
            if (!accounted) return false;
            counts[sid] = std.math.add(u32, counts[sid], 1) catch return error.InvalidReferenceIdentity;
        }
        for (counts, 0..) |count, sid| if (count != (if (deltas.len == 0) @as(u32, 0) else deltas[sid])) return false;
        return true;
    }
};
