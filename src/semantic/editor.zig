//! 변환 중 AST 변경과 함께 의미 정보를 갱신하는 명시적 편집기 (#4819).
//!
//! SymbolId는 한 번 부여하면 이 편집기의 수명 동안 재배정하지 않는다. 이름이나
//! 소스 위치로 바인딩을 다시 찾지 않고, 생성자가 넘긴 scope와 SymbolId를 사용한다.

const std = @import("std");
const Scanner = @import("../lexer/scanner.zig").Scanner;
const ast_mod = @import("../parser/ast.zig");
const scope_mod = @import("scope.zig");
const symbol_mod = @import("symbol.zig");
const scope_owner_proof = @import("scope_owner_proof.zig");

const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const Span = @import("../lexer/token.zig").Span;
const Scope = scope_mod.Scope;
const ScopeId = scope_mod.ScopeId;
const ScopeKind = scope_mod.ScopeKind;
const Symbol = symbol_mod.Symbol;
const SymbolId = symbol_mod.SymbolId;
const SymbolKind = symbol_mod.SymbolKind;
const SyntheticKind = symbol_mod.SyntheticKind;
const Reference = symbol_mod.Reference;
const ReferenceFlags = symbol_mod.ReferenceFlags;

pub const Error = std.mem.Allocator.Error || error{
    InvalidScope,
    InvalidSymbol,
    InvalidNode,
    ScopeOwnerConflict,
    DuplicateBinding,
    AlreadyBound,
    ReferenceNotFound,
};

/// Captured by a producer from its actual source graph before detaching AST.
pub const KnownUnreachableFunction = struct {
    owner: NodeIndex,
    scope: ScopeId,
    params: NodeIndex,
    body: NodeIndex,
    body_scope: ScopeId,
};

/// Arena-owned immutable source graph captured before an in-place producer.
/// Its domain is the actual stable candidate header, never an equal clone.
pub const SourceOwnedFunction = struct {
    domain: *const Ast,
    source_backing: []const u8,
    source: *const Ast,
    graph: *const SemanticEditor,
    functions: []const KnownUnreachableFunction,
    /// Empty for selection only. A complete retirement needs the exact
    /// disjoint union of the selected functions' source nodes.
    subtree: []const u32,

    /// Select from the original tree. A partially live or transferred parent
    /// must not hide a nested candidate. Only accepted roots claim nodes.
    pub fn selectDead(self: *const SourceOwnedFunction, allocator: std.mem.Allocator, live: *const @import("../parser/ast_walk.zig").NodeMap(void), receipt: @import("function_retirement_receipt.zig").ApplicationReceipt) ![]NodeIndex {
        var selected: std.ArrayList(NodeIndex) = .empty;
        errdefer selected.deinit(allocator);
        // Most folds leave every function alive.
        const first = for (self.functions, 0..) |known, i| {
            if (!live.contains(@backingInt(known.owner))) break i;
        } else return &.{};
        var selected_nodes = try std.DynamicBitSet.initEmpty(allocator, self.source.nodes.items.len);
        defer selected_nodes.deinit();
        var walker: ?@import("../parser/ast_walk.zig").SubtreeWalker = null;
        defer if (walker) |*w| w.deinit();
        candidates: for (self.functions[first..]) |known| {
            const raw = @backingInt(known.owner);
            if (live.contains(raw) or selected_nodes.isSet(raw)) continue;
            if (walker == null) walker = try @import("../parser/ast_walk.zig").SubtreeWalker.init(allocator, self.source);
            const closure = try walker.?.walk(known.owner);
            for (closure) |child| if (live.contains(child)) continue :candidates;
            // Moved or elided owners have already been consumed by the journal.
            for (receipt.owner_changes) |change| if (walker.?.contains(change.source_owner)) continue :candidates;
            try selected.append(allocator, known.owner);
            for (closure) |child| selected_nodes.set(child);
        }
        return selected.toOwnedSlice(allocator);
    }
};

fn sameRetirementNodePayload(a: ast_mod.Node, b: ast_mod.Node) bool {
    if (a.tag != b.tag or !std.meta.eql(a.span, b.span)) return false;
    const width = a.tag.dataWidth();
    return std.mem.eql(u8, std.mem.asBytes(&a.data)[0..width], std.mem.asBytes(&b.data)[0..width]);
}

fn sameInlineBindingEvent(a: @import("inlined_binding_retirement.zig").Event, b: @import("inlined_binding_retirement.zig").Event) bool {
    if (a.domain != b.domain or a.symbol_id != b.symbol_id or !@import("source_owned_retirement.zig").equalSymbol(a.before, b.before) or
        !std.meta.eql(a.declaration, b.declaration) or !std.meta.eql(a.read_origin, b.read_origin) or a.read_step_count != b.read_step_count or a.statement != b.statement or a.binding != b.binding or
        !sameRetirementNodePayload(a.statement_node, b.statement_node) or !sameRetirementNodePayload(a.binding_node, b.binding_node) or
        !sameRetirementNodePayload(a.initializer_node, b.initializer_node) or a.wrapped_initializer != b.wrapped_initializer) return false;
    const x = a.witness;
    const y = b.witness;
    return x.declarator == y.declarator and x.initializer == y.initializer and x.read == y.read and
        sameRetirementNodePayload(x.declarator_node, y.declarator_node) and
        sameRetirementNodePayload(x.read_node, y.read_node) and std.meta.eql(x.read_reference, y.read_reference) and
        x.statement_kind == y.statement_kind and x.source_epoch == y.source_epoch and std.meta.eql(x.source_frame, y.source_frame) and
        std.meta.eql(x.read_frame, y.read_frame);
}

/// 기존 analyzer 결과를 복사해 가변 상태로 보관한다. 원본 slice는 변경하지 않는다.
/// allocator는 모듈 arena여야 한다. 생성한 이름은 최종 출력까지 살아 있어야 한다.
fn isLiteral(node: ast_mod.Node) bool {
    return switch (node.tag) {
        .numeric_literal, .string_literal, .boolean_literal, .null_literal, .bigint_literal => true,
        else => false,
    };
}

/// A reference that is gone, wherever it stood.
const RemovedRead = struct {
    node: NodeIndex,
    symbol: SymbolId,
    flags: ReferenceFlags,

    fn of(row: Reference) RemovedRead {
        return .{ .node = row.node_index, .symbol = row.symbol_id, .flags = row.flags };
    }
};

/// Arrow functions that lost their scope, and the scope that has their names since.
const ElidedScopes = struct {
    const Step = struct { parent: ScopeId, order: usize };
    steps: std.AutoHashMapUnmanaged(ScopeId, Step) = .empty,

    /// One step outwards. `order` keeps to the order in which the scopes went.
    fn leave(self: *const ElidedScopes, scope: *ScopeId, order: *usize) bool {
        const step = self.steps.get(scope.*) orelse return false;
        if (step.order < order.*) return false;
        scope.* = step.parent;
        order.* = step.order + 1;
        return true;
    }
};

/// Whether the node itself stands for a symbol.
fn isName(node: ast_mod.Node) bool {
    return switch (node.tag) {
        .identifier_reference, .binding_identifier, .assignment_target_identifier => true,
        else => false,
    };
}

/// Whether a function among `nodes` has these parameters and this span.
fn functionWithParameters(ast: *const Ast, nodes: []const u32, parameters: u32, span: Span) bool {
    for (nodes) |raw| {
        const node = ast.nodes.items[raw];
        if (node.tag != .function_expression and node.tag != .function_declaration) continue;
        if (node.span.start == span.start and node.span.end == span.end and ast.hasExtra(node.data.extra, ast_mod.FunctionExtra.params) and
            @backingInt(ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.params)) == parameters) return true;
    }
    return false;
}

/// The parameters of an arrow function are read as an expression first.
fn isBindingNode(node: ast_mod.Node) bool {
    return node.tag == .binding_identifier or node.tag == .assignment_target_identifier;
}

pub const SemanticEditor = struct {
    allocator: std.mem.Allocator,
    ast: *Ast,
    symbols: std.ArrayList(Symbol) = .empty,
    scopes: std.ArrayList(Scope) = .empty,
    scope_maps: std.ArrayList(std.StringHashMapUnmanaged(usize)) = .empty,
    scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    node_scope_provenance: @import("node_scope_provenance.zig").Map = .empty,
    helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty,
    references: std.ArrayList(Reference) = .empty,
    reference_index: @import("../parser/ast_walk.zig").NodeMap(u32) = .empty,
    reference_index_built: bool = false,
    declaration_rows: @import("declaration_rows.zig").DeclarationRows = .{},
    symbol_ids: std.ArrayList(?u32) = .empty,
    scope_reparented: bool = false,
    /// What the output contains, when the caller of `finish` knows it already.
    output_nodes: ?*const std.DynamicBitSetUnmanaged = null,
    source_owned_retirements: @import("source_owned_retirement.zig").Map = .empty,
    scope_history: @import("scope_frame_history.zig").Recorder = .{},

    /// 편집 완료 후 번들러 모듈 또는 단일 파일 출력 경로에 넘길 소유 데이터.
    /// 모든 slice는 init에 전달한 모듈 arena가 소유한다.
    pub const Result = struct {
        symbols: std.ArrayList(Symbol),
        source_owned_retirements: @import("source_owned_retirement.zig").Map = .empty,
        scope_history: @import("scope_frame_history.zig").History = .{},
        scopes: []Scope,
        scope_maps: []std.StringHashMapUnmanaged(usize),
        scope_owner_map: std.AutoHashMapUnmanaged(u32, u32),
        node_scope_provenance: @import("node_scope_provenance.zig").Map = .empty,
        helper_scope_map: std.StringHashMapUnmanaged(usize),
        references: []Reference,
        symbol_ids: []?u32,
    };

    pub fn init(
        allocator: std.mem.Allocator,
        ast: *Ast,
        symbols: []const Symbol,
        scopes: []const Scope,
        scope_maps: []const std.StringHashMapUnmanaged(usize),
        scope_owner_map: std.AutoHashMapUnmanaged(u32, u32),
        references: []const Reference,
        symbol_ids: []const ?u32,
        helper_scope_map: std.StringHashMapUnmanaged(usize),
    ) Error!SemanticEditor {
        if (scopes.len != scope_maps.len) return error.InvalidScope;
        var self: SemanticEditor = .{ .allocator = allocator, .ast = ast };
        errdefer self.deinit();
        try self.symbols.ensureTotalCapacityPrecise(allocator, symbols.len);
        self.symbols.appendSliceAssumeCapacity(symbols);
        try self.scopes.ensureTotalCapacityPrecise(allocator, scopes.len);
        self.scopes.appendSliceAssumeCapacity(scopes);
        try self.scope_maps.ensureTotalCapacityPrecise(allocator, scope_maps.len);
        for (scope_maps) |source_map| self.scope_maps.appendAssumeCapacity(try source_map.clone(allocator));
        self.scope_owner_map = try scope_owner_map.clone(allocator);
        self.helper_scope_map = try helper_scope_map.clone(allocator);
        try self.references.ensureTotalCapacityPrecise(allocator, references.len);
        self.references.appendSliceAssumeCapacity(references);
        try self.symbol_ids.ensureTotalCapacityPrecise(allocator, symbol_ids.len);
        self.symbol_ids.appendSliceAssumeCapacity(symbol_ids);
        return self;
    }

    pub fn deinit(self: *SemanticEditor) void {
        for (self.scope_maps.items) |*map| map.deinit(self.allocator);
        self.scope_maps.deinit(self.allocator);
        self.scope_owner_map.deinit(self.allocator);
        self.node_scope_provenance.deinit(self.allocator);
        self.helper_scope_map.deinit(self.allocator);
        self.symbols.deinit(self.allocator);
        self.scopes.deinit(self.allocator);
        self.references.deinit(self.allocator);
        self.reference_index.deinit(self.allocator);
        self.declaration_rows.deinit(self.allocator);
        self.symbol_ids.deinit(self.allocator);
        self.source_owned_retirements.deinit(self.allocator);
        self.scope_history.deinit(self.allocator);
    }

    /// An edit that may be refused needs the checks in every build.
    pub fn finish(self: *SemanticEditor) Error!Result {
        try self.validate();
        return self.take();
    }

    /// An edit that has to succeed. What the checks find in it is a fault of the compiler, and
    /// builds with safety look for those.
    pub fn finishTrusted(self: *SemanticEditor) Error!Result {
        if (std.debug.runtime_safety) try self.validate();
        return self.take();
    }

    fn validate(self: *SemanticEditor) Error!void {
        const provenance_root = self.ast.transformed_root orelse if (self.ast.nodes.items.len == 0) NodeIndex.none else @as(NodeIndex, @fromBackingInt(@as(u32, @intCast(self.ast.nodes.items.len - 1))));
        // Every reachable source import expression must retain its actual use
        // scope. Expression provenance is never inferred from scope ownership.
        const has_uses = self.node_scope_provenance.count() > 0 or for (self.ast.nodes.items) |node| {
            if (node.tag == .import_expression) break true;
        } else false;
        if (has_uses and !try @import("../transformer/symbol_coverage.zig").validateNodeScopeProvenance(self.allocator, self.ast, provenance_root, &self.scope_owner_map, &self.node_scope_provenance, self.output_nodes)) return error.InvalidScope;
        var uses = self.node_scope_provenance.iterator();
        while (uses.next()) |entry| {
            if (entry.key_ptr.isNone() or @backingInt(entry.key_ptr.*) >= self.ast.nodes.items.len) return error.InvalidNode;
            if (!self.validScope(entry.value_ptr.scope)) return error.InvalidScope;
        }
        if (self.scope_reparented) {
            for (self.references.items) |ref| {
                if (!self.visibleFrom(ref.symbol_id, ref.scope_id)) return error.InvalidScope;
            }
        }
    }

    fn take(self: *SemanticEditor) Error!Result {
        // Generated owner child carriers can follow the last identifier in
        // the AST. Publish their actual domain as null slots too, so cached
        // History edges share the same bound as this graph's dense ID table.
        if (self.symbol_ids.items.len < self.ast.nodes.items.len)
            try self.symbol_ids.appendNTimes(self.allocator, null, self.ast.nodes.items.len - self.symbol_ids.items.len);
        const scope_history = self.scope_history.finish(self.allocator) catch |err| return historyError(err);
        const scopes = try self.scopes.toOwnedSlice(self.allocator);
        const scope_maps = try self.scope_maps.toOwnedSlice(self.allocator);
        const references = try self.references.toOwnedSlice(self.allocator);
        const symbol_ids = try self.symbol_ids.toOwnedSlice(self.allocator);
        const retirements = self.source_owned_retirements;
        const symbols = self.symbols;
        // Rewrites remove as many owners as they add. The slots they leave
        // behind make every later miss walk the table, so close them once.
        if (self.scope_owner_map.capacity() != 0) self.scope_owner_map.rehash(std.hash_map.AutoContext(u32){});
        const scope_owner_map = self.scope_owner_map;
        const node_scope_provenance = self.node_scope_provenance;
        const helper_scope_map = self.helper_scope_map;
        self.symbols = .empty;
        self.source_owned_retirements = .empty;
        self.scope_owner_map = .empty;
        self.node_scope_provenance = .empty;
        self.helper_scope_map = .empty;
        return .{
            .symbols = symbols,
            .source_owned_retirements = retirements,
            .scope_history = scope_history,
            .scopes = scopes,
            .scope_maps = scope_maps,
            .scope_owner_map = scope_owner_map,
            .node_scope_provenance = node_scope_provenance,
            .helper_scope_map = helper_scope_map,
            .references = references,
            .symbol_ids = symbol_ids,
        };
    }

    pub fn importSourceOwnedRetirements(self: *SemanticEditor, source: @import("source_owned_retirement.zig").Map) Error!void {
        var entries = source.iterator();
        while (entries.next()) |entry| {
            if (self.source_owned_retirements.contains(entry.key_ptr.*)) return error.InvalidSymbol;
            try self.source_owned_retirements.put(self.allocator, entry.key_ptr.*, entry.value_ptr.*);
        }
    }

    pub fn scopeHistoryView(self: *const SemanticEditor) @import("scope_frame_history.zig").History {
        return .{ .source_scopes = self.scope_history.source_scopes, .source_owners = self.scope_history.source_owners, .source_initializers = self.scope_history.source_initializers, .source_computed_awaits = self.scope_history.source_computed_awaits, .worklet_class_creators = self.scope_history.worklet_class_creators.items, .lowered_worklet_classes = self.scope_history.lowered_worklet_classes.items, .source_class_keys = self.scope_history.source_class_keys, .source_dropped_statements = self.scope_history.source_dropped_statements.items, .source_drop_edges = self.scope_history.source_drop_edges.items, .events = self.scope_history.events.items };
    }

    pub fn importScopeHistory(self: *SemanticEditor, source: @import("scope_frame_history.zig").History) Error!void {
        if (self.scope_history.enabled) return error.InvalidScope;
        self.scope_history = @import("scope_frame_history.zig").Recorder.fromHistory(self.allocator, source) catch |err| return historyError(err);
    }

    fn historyError(err: @import("scope_frame_history.zig").Error) Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidNode => error.InvalidNode,
            else => error.InvalidScope,
        };
    }

    pub fn importNodeScopeProvenance(self: *SemanticEditor, source: @import("node_scope_provenance.zig").Map) Error!void {
        var entries = source.iterator();
        while (entries.next()) |entry| {
            if (!self.scope_history.enabled and entry.value_ptr.source_external != null) {
                self.scope_history = @import("scope_frame_history.zig").Recorder.init(self.allocator, self.ast, self.scopes.items, &self.scope_owner_map) catch |err| return historyError(err);
            }
            try self.node_scope_provenance.put(self.allocator, entry.key_ptr.*, entry.value_ptr.*);
        }
    }

    pub fn recordNodeScopeProvenance(self: *SemanticEditor, node: NodeIndex, scope: ScopeId) Error!void {
        if (!self.validScope(scope)) return error.InvalidScope;
        if (node.isNone() or @backingInt(node) >= self.ast.nodes.items.len) return error.InvalidNode;
        var entry = self.node_scope_provenance.get(node) orelse @import("node_scope_provenance.zig").Entry{ .scope = scope, .source_node = node };
        if (!self.validScope(entry.scope)) return error.InvalidScope;
        if (entry.source_external) |origin| {
            entry.source_external = try @import("source_external_origin.zig").moved(self.allocator, origin, node, entry.source_node, entry.scope, scope, self.scopes.items, self.scope_history.epoch());
        }
        entry.scope = scope;
        try self.node_scope_provenance.put(self.allocator, node, entry);
    }

    /// `recordNodeScopeProvenance` for a copy of a read whose original stays where it is.
    pub fn recordCopiedRead(self: *SemanticEditor, node: NodeIndex, scope: ScopeId) Error!void {
        if (!self.validScope(scope)) return error.InvalidScope;
        var entry = self.node_scope_provenance.get(node) orelse return error.InvalidNode;
        const origin = entry.source_external orelse return error.InvalidNode;
        if (!self.validScope(entry.scope)) return error.InvalidScope;
        entry.source_external = try @import("source_external_origin.zig").copiedRead(self.allocator, origin, node, entry.source_node, entry.scope, scope, self.scopes.items, self.scope_history.epoch());
        entry.scope = scope;
        try self.node_scope_provenance.put(self.allocator, node, entry);
    }

    pub fn copyNodeScopeProvenance(self: *SemanticEditor, source: NodeIndex, target: NodeIndex) Error!void {
        const scope = self.node_scope_provenance.get(source) orelse return error.InvalidScope;
        if (!self.validScope(scope.scope) or target.isNone() or @backingInt(target) >= self.ast.nodes.items.len) return error.InvalidScope;
        try self.node_scope_provenance.put(self.allocator, target, scope);
    }

    fn validScope(self: *const SemanticEditor, id: ScopeId) bool {
        return !id.isNone() and id.toIndex() < self.scopes.items.len;
    }

    fn validSymbol(self: *const SemanticEditor, id: SymbolId) bool {
        return !id.isNone() and @backingInt(id) < self.symbols.items.len;
    }

    fn validTextSpan(self: *const SemanticEditor, span: Span) bool {
        const start_is_string = span.start & Ast.STRING_TABLE_BIT != 0;
        const end_is_string = span.end & Ast.STRING_TABLE_BIT != 0;
        if (start_is_string != end_is_string) return false;
        const start: usize = @intCast(span.start & ~Ast.STRING_TABLE_BIT);
        const end: usize = @intCast(span.end & ~Ast.STRING_TABLE_BIT);
        const limit = if (start_is_string) self.ast.string_table.items.len else self.ast.source.len;
        return start <= end and end <= limit;
    }

    pub fn visibleFrom(self: *const SemanticEditor, symbol: SymbolId, scope: ScopeId) bool {
        if (!self.validSymbol(symbol) or !self.validScope(scope)) return false;
        const target = self.symbols.items[@backingInt(symbol)].scope_id;
        var current = scope;
        var hops: usize = 0;
        while (hops < self.scopes.items.len) : (hops += 1) {
            if (current == target) return true;
            current = self.scopes.items[current.toIndex()].parent;
            if (current.isNone() or !self.validScope(current)) return false;
        }
        return false;
    }

    /// Move an existing binding to its emitted storage scope. The SymbolId and
    /// its references remain unchanged; the caller must also move any source
    /// scopes whose live references now execute beneath the new storage scope.
    pub fn relocateSymbol(self: *SemanticEditor, id: SymbolId, target: ScopeId) Error!void {
        if (!self.validSymbol(id)) return error.InvalidSymbol;
        const symbol = &self.symbols.items[@backingInt(id)];
        const name = if (symbol.synthetic_name.len > 0) symbol.synthetic_name else self.ast.getText(symbol.name);
        try self.relocateSymbolWithName(id, target, name, null);
    }

    /// Move and attach an existing binding using its exact emitted name. This
    /// keeps the SymbolId while rekeying the scope map for transforms that
    /// lower distinct same-text bindings into one storage scope with unique
    /// output names.
    fn relocateToOutputBindingName(self: *SemanticEditor, id: SymbolId, target: ScopeId, output_binding: NodeIndex) Error!usize {
        if (!self.validSymbol(id)) return error.InvalidSymbol;
        if (!self.validScope(target)) return error.InvalidScope;
        if (output_binding.isNone() or @backingInt(output_binding) >= self.ast.nodes.items.len) return error.InvalidNode;
        const node = self.ast.getNode(output_binding);
        if (node.tag != .binding_identifier) return error.InvalidNode;
        const output_name_span = node.data.string_ref;
        if (!self.validTextSpan(output_name_span)) return error.InvalidNode;
        if (self.ast.getText(output_name_span).len == 0) return error.InvalidNode;
        const slot = try self.ensureNodeSlot(output_binding);
        if (self.symbol_ids.items[slot]) |existing| {
            if (existing != @backingInt(id)) return error.AlreadyBound;
        }
        const output_name = self.ast.getText(output_name_span);
        const stable_output_name = try self.ast.getTextStable(self.allocator, output_name_span);
        try self.relocateSymbolWithName(id, target, output_name, stable_output_name);
        return slot;
    }

    pub fn relocateSymbolAsPreservingAnchors(self: *SemanticEditor, id: SymbolId, target: ScopeId, output_binding: NodeIndex) Error!void {
        const slot = try self.relocateToOutputBindingName(id, target, output_binding);
        self.symbol_ids.items[slot] = @backingInt(id);
    }

    pub fn relocateSymbolAs(self: *SemanticEditor, id: SymbolId, target: ScopeId, output_binding: NodeIndex) Error!void {
        const slot = try self.relocateToOutputBindingName(id, target, output_binding);
        // Repeated declarations (`var x; var x;`) each keep their own row. The
        // output binding replaces only one of them, the one at its own source
        // position when it can be told apart.
        const output_span = self.ast.getNode(output_binding).span;
        var replaced: ?usize = null;
        for (self.references.items, 0..) |*reference, index| {
            if (reference.symbol_id != id or !reference.flags.declare) continue;
            reference.scope_id = target;
            const anchor = reference.declaration_node_index;
            if (anchor == output_binding) {
                replaced = index;
                break;
            }
            const same_position = !anchor.isNone() and @backingInt(anchor) < self.ast.nodes.items.len and
                std.meta.eql(self.ast.getNode(anchor).span, output_span);
            if (replaced == null or same_position) replaced = index;
        }
        if (replaced) |index| {
            for (self.references.items[index..]) |*reference| {
                if (reference.symbol_id == id and reference.flags.declare) reference.scope_id = target;
            }
            self.references.items[index].declaration_node_index = output_binding;
        } else try self.ensureDeclarationAtNode(id, target, output_binding);
        self.symbol_ids.items[slot] = @backingInt(id);
    }

    fn relocateSymbolWithName(self: *SemanticEditor, id: SymbolId, target: ScopeId, target_name: []const u8, stable_output_name: ?[]const u8) Error!void {
        if (!self.validSymbol(id)) return error.InvalidSymbol;
        if (!self.validScope(target)) return error.InvalidScope;
        const symbol = &self.symbols.items[@backingInt(id)];
        const source = symbol.scope_id;
        if (!self.validScope(source)) return error.InvalidScope;
        const name = if (symbol.synthetic_name.len > 0) symbol.synthetic_name else self.ast.getText(symbol.name);
        if (source == target and std.mem.eql(u8, name, target_name)) return;
        const decoded_name = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, name);
        defer if (decoded_name.ptr != name.ptr) self.allocator.free(decoded_name);
        const source_map = &self.scope_maps.items[source.toIndex()];
        if (source_map.get(name) != @as(?usize, @backingInt(id))) return error.InvalidSymbol;
        const target_map = &self.scope_maps.items[target.toIndex()];
        if (target_map.get(target_name)) |existing| {
            if (existing != @backingInt(id)) return error.DuplicateBinding;
            if (source != target) return error.DuplicateBinding;
        }
        if (source != target and (self.scopes.items[target.toIndex()].symbol_count == std.math.maxInt(u16) or
            self.scopes.items[source.toIndex()].symbol_count == 0)) return error.InvalidScope;
        // A generated output name can point into Ast.string_table, which may
        // reallocate during later transforms. Store the owned copy when the
        // emitted binding was string-table backed.
        try target_map.put(self.allocator, stable_output_name orelse target_name, @backingInt(id));
        _ = source_map.remove(name);
        // 같은 스코프에서 디코딩된 이름으로 바꾸는 경우, 그 별칭이 곧 방금 넣은 새 키다.
        const alias_is_target = source == target and std.mem.eql(u8, target_name, decoded_name);
        if (!alias_is_target) if (self.takeDecodedAlias(source, name, decoded_name, @backingInt(id))) |alias| {
            // 같은 표기로 옮길 때만 디코딩 별칭도 따라간다. 새 이름으로 바뀌면 별칭은 더 이상 맞지 않는다.
            if (std.mem.eql(u8, target_name, name) and target_map.get(alias) == null) {
                try target_map.put(self.allocator, alias, @backingInt(id));
            }
        };
        if (source != target) {
            self.scopes.items[source.toIndex()].symbol_count -= 1;
            self.scopes.items[target.toIndex()].symbol_count += 1;
        }
        if (stable_output_name) |output_name| symbol.synthetic_name = output_name;
        symbol.scope_id = target;
        symbol.origin_scope = target;
        // The declaration record represents the binding site too. When the
        // declaration is moved with its SymbolId, keep that record in the
        // destination scope so finish() can validate the relocated graph.
        for (self.references.items) |*reference| {
            if (reference.symbol_id == id and reference.flags.declare)
                reference.scope_id = target;
        }
        self.scope_reparented = true;
    }

    /// Reserve the emitted spelling before lowering parameter initializers.
    /// The source graph can contain both a parameter and a later same-named
    /// body function (or repeated functions), with the scope map pointing only
    /// at the final body function. Rekey each exact SID without removing that
    /// distinct winner until its own emitted spelling is reserved.
    /// This is not a general escape hatch for inconsistent scope maps.
    pub fn renameParameterEnvironmentBinding(self: *SemanticEditor, id: SymbolId, output_name: []const u8) Error!void {
        try self.renameParameterEnvironmentBindingImpl(id, output_name, false);
    }

    /// A dynamic body wrapper gives a colliding body `var` its own local
    /// binding. In that one proven case, rename the parameter side even though
    /// body `eval` marks its parent parameter scope as un-mangleable.
    pub fn renameParameterEnvironmentBindingForDynamicBody(
        self: *SemanticEditor,
        id: SymbolId,
        output_name: []const u8,
    ) Error!void {
        try self.renameParameterEnvironmentBindingImpl(id, output_name, true);
    }

    fn renameParameterEnvironmentBindingImpl(
        self: *SemanticEditor,
        id: SymbolId,
        output_name: []const u8,
        allow_dynamic_body_var_shadow: bool,
    ) Error!void {
        if (!self.validSymbol(id)) return error.InvalidSymbol;
        const symbol = &self.symbols.items[@backingInt(id)];
        if (!self.validScope(symbol.scope_id)) return error.InvalidScope;
        const scope = self.scopes.items[symbol.scope_id.toIndex()];
        if (scope.kind != .function or
            (scope.blocksMangling() and
                (!allow_dynamic_body_var_shadow or
                    (!self.hasDynamicBodyVarShadow(id) and !self.hasDynamicBodyFunctionShadow(id))))) return error.InvalidScope;
        if (symbol.kind != .parameter and symbol.kind != .variable_var and
            symbol.kind != .variable_let and symbol.kind != .variable_const and
            symbol.kind != .class_decl and !symbol.kind.isFunctionLike()) return error.InvalidSymbol;
        if (output_name.len == 0) return error.InvalidNode;
        const map = &self.scope_maps.items[symbol.scope_id.toIndex()];
        const old_name = if (symbol.synthetic_name.len > 0) symbol.synthetic_name else self.ast.getText(symbol.name);
        const old_id = map.get(old_name) orelse return error.InvalidSymbol;
        if (old_id != @backingInt(id)) {
            if ((symbol.kind != .parameter and !symbol.kind.isFunctionLike()) or old_id >= self.symbols.items.len) return error.InvalidSymbol;
            const body_symbol = self.symbols.items[old_id];
            if (!body_symbol.kind.isFunctionLike() or body_symbol.scope_id != symbol.scope_id) return error.InvalidSymbol;
            const body_name = if (body_symbol.synthetic_name.len > 0) body_symbol.synthetic_name else self.ast.getText(body_symbol.name);
            if (!Scanner.identifierNamesEqual(body_name, old_name)) return error.InvalidSymbol;
        } else if (symbol.kind == .parameter) {
            // Parameter expressions and a non-simple function body now have
            // distinct source scopes. When the corresponding body map still
            // contains this spelling, it is valid evidence only for the
            // function declaration alias that used to share the map entry.
            if (self.parameterBodyFunctionScope(symbol.scope_id)) |body_scope| {
                if (self.scope_maps.items[body_scope.toIndex()].get(old_name)) |body_id| {
                    if (body_id != @backingInt(id)) {
                        if (body_id >= self.symbols.items.len) return error.InvalidSymbol;
                        const body_symbol = self.symbols.items[body_id];
                        // A body `var` with the parameter's spelling is a distinct
                        // binding once parameter expressions split the environments;
                        // lowering copies the parameter value into it (#5452).
                        const valid_body_alias = body_symbol.kind.isFunctionLike() or
                            body_symbol.kind == .variable_var;
                        if (!valid_body_alias or body_symbol.scope_id != body_scope)
                            return error.InvalidSymbol;
                        const body_name = if (body_symbol.synthetic_name.len > 0) body_symbol.synthetic_name else self.ast.getText(body_symbol.name);
                        if (!Scanner.identifierNamesEqual(body_name, old_name)) return error.InvalidSymbol;
                    }
                }
            }
        }
        if (map.contains(output_name)) return error.DuplicateBinding;
        const decoded_name = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, old_name);
        defer if (decoded_name.ptr != old_name.ptr) self.allocator.free(decoded_name);
        const stable_name = try self.allocator.dupe(u8, output_name);
        try map.put(self.allocator, stable_name, @backingInt(id));
        if (old_id == @backingInt(id)) _ = map.remove(old_name);
        _ = self.takeDecodedAlias(symbol.scope_id, old_name, decoded_name, @backingInt(id));
        symbol.synthetic_name = stable_name;
        const declaration_node = self.bindingNodeForSymbol(id) orelse .none;
        try self.ensureDeclarationAtNode(id, symbol.scope_id, declaration_node);
    }

    fn hasDynamicBodyVarShadow(self: *const SemanticEditor, id: SymbolId) bool {
        if (!self.validSymbol(id)) return false;
        const parameter = self.symbols.items[@backingInt(id)];
        if (parameter.kind != .parameter) return false;
        const body_scope = self.parameterBodyFunctionScope(parameter.scope_id) orelse return false;
        if (!self.scopes.items[body_scope.toIndex()].blocksMangling()) return false;
        const name = if (parameter.synthetic_name.len > 0) parameter.synthetic_name else self.ast.getText(parameter.name);
        // Analyzer maps may retain both cooked and escaped spellings; every
        // matching alias must still identify the same body binding.
        var body_raw: ?usize = null;
        var bindings = self.scope_maps.items[body_scope.toIndex()].iterator();
        while (bindings.next()) |entry| {
            if (!Scanner.identifierNamesEqual(entry.key_ptr.*, name)) continue;
            if (body_raw) |existing| {
                if (existing != entry.value_ptr.*) return false;
            } else {
                body_raw = entry.value_ptr.*;
            }
        }
        const selected_body_raw = body_raw orelse return false;
        if (selected_body_raw >= self.symbols.items.len or selected_body_raw == @backingInt(id)) return false;
        const body_var = self.symbols.items[selected_body_raw];
        const body_name = if (body_var.synthetic_name.len > 0) body_var.synthetic_name else self.ast.getText(body_var.name);
        return body_var.kind == .variable_var and body_var.scope_id == body_scope and
            Scanner.identifierNamesEqual(body_name, name);
    }

    /// A body function that owns the parameter's source spelling in the same
    /// scope is what a dynamic lookup finds, before and after the parameter
    /// moves to another name.
    fn hasDynamicBodyFunctionShadow(self: *const SemanticEditor, id: SymbolId) bool {
        if (!self.validSymbol(id)) return false;
        const parameter = self.symbols.items[@backingInt(id)];
        if (parameter.kind != .parameter or !self.validScope(parameter.scope_id)) return false;
        const name = self.ast.getText(parameter.name);
        var found = false;
        // Maps may keep both the cooked and the escaped spelling.
        var bindings = self.scope_maps.items[parameter.scope_id.toIndex()].iterator();
        while (bindings.next()) |entry| {
            if (!Scanner.identifierNamesEqual(entry.key_ptr.*, name)) continue;
            const raw = entry.value_ptr.*;
            if (raw == @backingInt(id) or raw >= self.symbols.items.len) return false;
            const function = self.symbols.items[raw];
            if (function.scope_id != parameter.scope_id or !function.kind.isFunctionLike()) return false;
            found = true;
        }
        return found;
    }

    fn parameterBodyFunctionScope(self: *const SemanticEditor, parameter_scope: ScopeId) ?ScopeId {
        if (!self.validScope(parameter_scope)) return null;
        for (self.ast.nodes.items, 0..) |function, raw| {
            const slot: u32 = switch (function.tag) {
                .arrow_function_expression => 0,
                .function_declaration, .function_expression, .function, .method_definition => 1,
                else => continue,
            };
            if (!self.ast.hasExtra(function.data.extra, slot)) continue;
            const params_raw = self.ast.extra_data.items[function.data.extra + slot];
            if (params_raw == @backingInt(NodeIndex.none) or
                self.scope_owner_map.get(params_raw) != @as(?u32, @backingInt(parameter_scope))) continue;
            const body_raw = self.scope_owner_map.get(@intCast(raw)) orelse continue;
            if (body_raw >= self.scopes.items.len) continue;
            const body_scope: ScopeId = @fromBackingInt(@intCast(body_raw));
            if (self.scopes.items[body_raw].kind == .function and self.scopes.items[body_raw].parent == parameter_scope)
                return body_scope;
        }
        return null;
    }

    pub fn attachExistingBinding(self: *SemanticEditor, node: NodeIndex, id: SymbolId) Error!void {
        return self.attachCopiedBinding(.none, node, id);
    }

    /// `node` replaces the declaration at `source`. Of several declarations of
    /// one binding only that one moves.
    pub fn attachCopiedBinding(self: *SemanticEditor, source: NodeIndex, node: NodeIndex, id: SymbolId) Error!void {
        if (!self.validSymbol(id)) return error.InvalidSymbol;
        const slot = try self.ensureNodeSlot(node);
        if (self.ast.getNode(node).tag != .binding_identifier) return error.InvalidNode;
        if (self.symbol_ids.items[slot]) |existing| {
            if (existing != @backingInt(id)) return error.AlreadyBound;
        } else {
            self.symbol_ids.items[slot] = @backingInt(id);
        }
        if (source.isNone()) return self.reanchorDeclaration(id, node);
        // Nearly every declaration is found in the index. It may miss rows only if code outside
        // of this file has removed some, and then the search below has the last word.
        var rows = try self.declaration_rows.of(self.allocator, self.references.items, @backingInt(id));
        var moved = false;
        while (rows.next()) |row| moved = moveDeclaration(&self.references.items[row], source, node, id) or moved;
        if (moved) return;
        for (self.references.items) |*reference| moved = moveDeclaration(reference, source, node, id) or moved;
        if (!moved) self.reanchorDeclaration(id, node);
    }

    fn moveDeclaration(reference: *Reference, source: NodeIndex, node: NodeIndex, id: SymbolId) bool {
        if (reference.symbol_id != id or !reference.flags.declare or
            (reference.declaration_node_index != source and reference.declaration_node_index != node)) return false;
        reference.declaration_node_index = node;
        return true;
    }

    /// Attach a generated `var` redeclaration to its existing var-scope
    /// identity. Source analysis merges these declarations without replacing
    /// the original declaration reference, so keep that behavior here too.
    pub fn attachVarRedeclaration(self: *SemanticEditor, node: NodeIndex, id: SymbolId, lexical_scope: ScopeId) Error!void {
        if (!self.validSymbol(id)) return error.InvalidSymbol;
        const slot = try self.ensureNodeSlot(node);
        const binding = self.ast.getNode(node);
        if (binding.tag != .binding_identifier) return error.InvalidNode;
        const target = try self.bindingScope(lexical_scope, .variable_var);
        const symbol = self.symbols.items[@backingInt(id)];
        if (symbol.scope_id != target) return error.InvalidScope;
        const compatible_kind = symbol.kind == .parameter or symbol.kind == .variable_var or symbol.kind.isFunctionLike();
        if (!compatible_kind) return error.DuplicateBinding;
        const existing_name = if (symbol.synthetic_name.len > 0) symbol.synthetic_name else self.ast.getText(symbol.name);
        const incoming_name = self.ast.getText(binding.data.string_ref);
        if (!Scanner.identifierNamesEqual(existing_name, incoming_name)) return error.InvalidSymbol;
        if (self.symbol_ids.items[slot]) |existing| {
            if (existing != @backingInt(id)) return error.AlreadyBound;
        } else {
            // The analyzer records each duplicate `var` declaration as a
            // declaration row so tree shaking keeps its initializer write.
            // Parameter merges intentionally have no extra declaration row.
            if (symbol.kind == .variable_var or symbol.kind.isFunctionLike()) {
                try self.references.append(self.allocator, .{
                    .node_index = .none,
                    .declaration_node_index = node,
                    .scope_id = target,
                    .symbol_id = id,
                    .stmt_idx = Reference.NO_STMT,
                    .scope_stmt_idx = Reference.NO_STMT,
                    .flags = .{ .declare = true },
                });
            }
            self.symbol_ids.items[slot] = @backingInt(id);
        }
    }

    /// Change the exact identity of an output binding after a lowering splits
    /// one source binding into separate storage and callback bindings.
    pub fn rebindBinding(self: *SemanticEditor, node: NodeIndex, id: SymbolId) Error!void {
        if (!self.validSymbol(id)) return error.InvalidSymbol;
        const slot = try self.ensureNodeSlot(node);
        const binding = self.ast.getNode(node);
        if (binding.tag != .binding_identifier) return error.InvalidNode;
        const symbol = self.symbols.items[@backingInt(id)];
        const expected_name = if (symbol.synthetic_name.len > 0) symbol.synthetic_name else self.ast.getText(symbol.name);
        if (!std.mem.eql(u8, self.ast.getText(binding.data.string_ref), expected_name)) return error.InvalidSymbol;
        self.symbol_ids.items[slot] = @backingInt(id);
        self.reanchorDeclaration(id, node);
    }

    fn reanchorDeclaration(self: *SemanticEditor, id: SymbolId, binding: NodeIndex) void {
        // One var-scope binding can have several declarations (`function f`
        // twice, `var f` + `function f`), each anchoring its own row (#5803).
        // A rebound copy keeps its source name's span, so move only the rows
        // anchored at that source position; a lone row moves as before.
        var rows: usize = 0;
        for (self.references.items) |reference| {
            if (reference.symbol_id == id and reference.flags.declare) rows += 1;
        }
        const binding_span = self.ast.getNode(binding).span;
        for (self.references.items) |*reference| {
            if (reference.symbol_id != id or !reference.flags.declare) continue;
            if (rows > 1 and !reference.declaration_node_index.isNone() and
                @backingInt(reference.declaration_node_index) < self.ast.nodes.items.len and
                !std.meta.eql(self.ast.getNode(reference.declaration_node_index).span, binding_span)) continue;
            reference.declaration_node_index = binding;
        }
    }

    /// Give one emitted storage binding a fresh SymbolId while retaining the
    /// source SymbolId for a callback parameter that represents each iteration.
    pub fn splitBindingIdentity(
        self: *SemanticEditor,
        node: NodeIndex,
        expected: SymbolId,
        lexical_scope: ScopeId,
        kind: SymbolKind,
        declaration_span: Span,
    ) Error!SymbolId {
        const slot = try self.ensureNodeSlot(node);
        const binding = self.ast.getNode(node);
        if (binding.tag != .binding_identifier) return error.InvalidNode;
        const old_span = binding.data.string_ref;
        // 출력 바인딩은 디코딩한 이름으로 선언한다 — `\u0078` 원문 키만 두면 `x` 로 쓴 참조가
        // 이 심볼을 scope map 에서 찾지 못한다 (#5667). 같은 식별자라 출력 의미는 같다.
        const raw_name = self.ast.getText(old_span);
        const name = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, raw_name);
        defer if (name.ptr != raw_name.ptr) self.allocator.free(name);
        // A copied output binding can already carry the exact ID in the
        // Transformer's side table while this editor's lazy copy still has an
        // empty slot. Attach that caller-verified identity before splitting.
        if (self.symbol_ids.items[slot]) |existing| {
            if (existing != @backingInt(expected)) return error.InvalidSymbol;
        } else {
            self.symbol_ids.items[slot] = @backingInt(expected);
        }
        const target = try self.bindingScope(lexical_scope, kind);
        if (self.scope_maps.items[target.toIndex()].get(name)) |existing_raw| {
            if (existing_raw >= self.symbols.items.len) return error.InvalidSymbol;
            const existing = self.symbols.items[existing_raw];
            const existing_name = if (existing.synthetic_name.len > 0) existing.synthetic_name else self.ast.getText(existing.name);
            // Multiple emitted `var` declarations with the same function
            // scope and name are one JavaScript binding. Preserve that exact
            // runtime identity instead of manufacturing a duplicate map key.
            if (kind == .variable_var and existing.kind == .variable_var and
                existing.scope_id == target and Scanner.identifierNamesEqual(existing_name, name))
            {
                const existing_id: SymbolId = @fromBackingInt(@intCast(@as(u32, @intCast(existing_raw))));
                self.symbol_ids.items[slot] = @backingInt(existing_id);
                return existing_id;
            }
            // Block function declarations can share one analyzer SymbolId
            // through aliases in sibling lexical scopes. If output emission
            // splits those declarations into distinct block bindings, replace
            // only this alias before declaring the output identity.
            if (existing_raw == @backingInt(expected) and existing.scope_id != target) {
                _ = self.scope_maps.items[target.toIndex()].remove(name);
            } else {
                return error.DuplicateBinding;
            }
        }
        const name_span = try self.ast.addString(name);
        self.ast.nodes.items[@backingInt(node)].data.string_ref = name_span;
        self.symbol_ids.items[slot] = null;
        return self.declare(node, name_span, declaration_span, lexical_scope, kind, Reference.NO_STMT, Reference.NO_STMT) catch |err| {
            self.ast.nodes.items[@backingInt(node)].data.string_ref = old_span;
            self.symbol_ids.items[slot] = @backingInt(expected);
            return err;
        };
    }

    pub fn symbolVisibleFrom(self: *const SemanticEditor, symbol: SymbolId, scope: ScopeId) bool {
        return self.visibleFrom(symbol, scope);
    }

    fn requireIdentifier(self: *const SemanticEditor, idx: NodeIndex) Error!void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return error.InvalidNode;
        switch (self.ast.getNode(idx).tag) {
            .binding_identifier, .identifier_reference, .assignment_target_identifier, .jsx_identifier => {},
            else => return error.InvalidNode,
        }
    }

    fn ensureNodeSlot(self: *SemanticEditor, idx: NodeIndex) Error!usize {
        try self.requireIdentifier(idx);
        const i = @backingInt(idx);
        if (self.symbol_ids.items.len <= i) {
            try self.symbol_ids.appendNTimes(self.allocator, null, i + 1 - self.symbol_ids.items.len);
        }
        return i;
    }

    fn ensureHelperImportSlot(self: *SemanticEditor, idx: NodeIndex) Error!usize {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return error.InvalidNode;
        const i: usize = @intCast(@backingInt(idx));
        if (self.symbol_ids.items.len <= i) {
            try self.symbol_ids.appendNTimes(self.allocator, null, i + 1 - self.symbol_ids.items.len);
        }
        return i;
    }

    fn appendReference(self: *SemanticEditor, ref: Reference) Error!void {
        if (self.reference_index_built and !ref.node_index.isNone()) {
            const key = @backingInt(ref.node_index);
            if (self.reference_index.contains(key)) return error.AlreadyBound;
            try self.reference_index.put(self.allocator, key, @intCast(self.references.items.len));
            errdefer _ = self.reference_index.remove(key);
        }
        try self.references.append(self.allocator, ref);
    }

    fn ensureReferenceIndex(self: *SemanticEditor) Error!void {
        if (self.reference_index_built) return;
        try self.reference_index.ensureNodes(self.allocator, self.ast.nodes.items.len);
        for (self.references.items, 0..) |ref, i| {
            if (ref.node_index.isNone()) continue;
            const row = try self.reference_index.getOrPut(self.allocator, @backingInt(ref.node_index));
            if (!row.found_existing) row.value_ptr.* = @intCast(i);
        }
        self.reference_index_built = true;
    }

    /// Return the single stored reference for this node, building the index on
    /// first use. Transform finalizers use this before relocating live copies.
    pub fn referenceForNode(self: *SemanticEditor, node: NodeIndex) Error!?Reference {
        if (node.isNone()) return null;
        try self.ensureReferenceIndex();
        const index = self.reference_index.get(@backingInt(node)) orelse return null;
        return self.references.items[index];
    }

    pub const EmptyArrowScopeElision = struct {
        owner: NodeIndex,
        scope: ScopeId,
        parent: ScopeId,
        /// Exact arrow payload captured by the producer before its call is folded.
        source: @import("../parser/ast.zig").Node,
    };

    /// Retire a proven empty arrow frame after an in-place IIFE fold. Existing
    /// symbols keep their IDs/storage scopes; only uses and child owners cross
    /// this exact now-absent lexical boundary. No name resolution happens here.
    pub fn elideEmptyArrowScopeOwner(self: *SemanticEditor, plan: EmptyArrowScopeElision) Error!void {
        if (plan.owner.isNone() or @backingInt(plan.owner) >= self.ast.nodes.items.len or
            !self.validScope(plan.scope) or !self.validScope(plan.parent) or
            self.scope_owner_map.get(@backingInt(plan.owner)) != @backingInt(plan.scope)) return error.InvalidScope;
        const source = plan.source;
        const actual_source = self.ast.getNode(plan.owner);
        if (source.tag != actual_source.tag or source.tag != .arrow_function_expression or
            !std.meta.eql(source.span, actual_source.span) or source.data.extra != actual_source.data.extra) return error.InvalidNode;
        if (source.tag != .arrow_function_expression or self.ast.functionParams(source).len != 0 or
            !self.ast.hasExtra(source.data.extra, @import("../parser/ast.zig").ArrowExtra.flags) or
            self.ast.readExtra(source.data.extra, @import("../parser/ast.zig").ArrowExtra.flags) & @import("../parser/ast.zig").ArrowFlags.is_async != 0) return error.InvalidNode;
        const frame = self.scopes.items[plan.scope.toIndex()];
        if (frame.parent != plan.parent or frame.kind != .function or frame.blocksMangling() or
            frame.symbol_count != 0 or self.scope_maps.items[plan.scope.toIndex()].count() != 0 or
            frame.is_strict != self.scopes.items[plan.parent.toIndex()].is_strict) return error.InvalidScope;
        for (self.symbols.items) |symbol| if (symbol.scope_id == plan.scope) return error.InvalidScope;
        for (self.references.items) |reference| {
            if (reference.scope_id == plan.scope and !self.visibleFrom(reference.symbol_id, plan.parent)) return error.InvalidScope;
        }
        var provenance = self.node_scope_provenance.valueIterator();
        while (provenance.next()) |entry| if (entry.scope == plan.scope and entry.with_environment) return error.InvalidScope;
        // Prepare immutable use-scope receipts before changing any graph row.
        const PreparedOrigin = struct { node: NodeIndex, entry: @import("node_scope_provenance.zig").Entry };
        var prepared_origins: std.ArrayList(PreparedOrigin) = .empty;
        defer prepared_origins.deinit(self.allocator);
        var origin_entries = self.node_scope_provenance.iterator();
        while (origin_entries.next()) |entry| {
            if (entry.value_ptr.scope != plan.scope) continue;
            var next = entry.value_ptr.*;
            if (next.source_external) |origin| next.source_external = try @import("source_external_origin.zig").elided(self.allocator, origin, entry.key_ptr.*, next.source_node, plan.scope, plan.parent, self.scopes.items, plan.owner, plan.source, self.scope_history.epoch());
            next.scope = plan.parent;
            try prepared_origins.append(self.allocator, .{ .node = entry.key_ptr.*, .entry = next });
        }
        // Each actual child reparent has its own trigger scope; propagated
        // strict/dynamic rows are recorded by the same operation.
        for (self.scopes.items, 0..) |child, raw| {
            if (child.parent == plan.scope) try self.reparentScope(@fromBackingInt(@as(u32, @intCast(raw))), plan.parent);
        }
        for (self.references.items) |*reference| if (reference.scope_id == plan.scope) {
            reference.scope_id = plan.parent;
        };
        for (prepared_origins.items) |prepared| self.node_scope_provenance.getPtr(prepared.node).?.* = prepared.entry;
        _ = try self.removeScopeOwner(plan.owner);
        self.scope_reparented = true;
    }

    /// Publish only the supplied actual scope-owner edge. Recording happens
    /// before the map mutation; no final-map reconciliation creates history.
    pub fn putScopeOwner(self: *SemanticEditor, owner: NodeIndex, scope: ScopeId) Error!void {
        if (!self.validScope(scope) or owner.isNone() or @backingInt(owner) >= self.ast.nodes.items.len) return error.InvalidScope;
        const raw = @backingInt(owner);
        const before = self.scope_owner_map.get(raw);
        if (before == @backingInt(scope)) return;
        const epoch = self.scope_history.events.items.len;
        errdefer self.scope_history.events.shrinkRetainingCapacity(epoch);
        if (before) |old| self.scope_history.recordOwner(self.allocator, self.ast, @fromBackingInt(old), self.scopes.items[old], owner, .none, .{}) catch |err| return historyError(err);
        self.scope_history.recordOwner(self.allocator, self.ast, scope, self.scopes.items[scope.toIndex()], .none, owner, .{}) catch |err| return historyError(err);
        try self.scope_owner_map.put(self.allocator, raw, @backingInt(scope));
    }

    pub fn removeScopeOwner(self: *SemanticEditor, owner: NodeIndex) Error!bool {
        const raw = @backingInt(owner);
        const scope = self.scope_owner_map.get(raw) orelse return false;
        self.scope_history.recordOwner(self.allocator, self.ast, @fromBackingInt(scope), self.scopes.items[scope], owner, .none, .{}) catch |err| return historyError(err);
        return self.scope_owner_map.remove(raw);
    }

    /// AST가 새 어휘 경계를 만들 때 호출한다. strict는 부모에서 자식으로 전파된다.
    pub fn addScope(self: *SemanticEditor, parent: ScopeId, owner: NodeIndex, kind: ScopeKind, is_strict: bool) Error!ScopeId {
        if (!parent.isNone() and !self.validScope(parent)) return error.InvalidScope;
        if (parent.isNone() and self.scopes.items.len != 0) return error.InvalidScope;
        if (!owner.isNone() and @backingInt(owner) >= self.ast.nodes.items.len) return error.InvalidNode;
        const intrinsically_strict = kind == .module or kind == .class_body or kind == .class_static_block;
        const strict = is_strict or intrinsically_strict or
            (if (parent.isNone()) false else self.scopes.items[parent.toIndex()].is_strict);
        const id: ScopeId = @fromBackingInt(@intCast(@as(u32, @intCast(self.scopes.items.len))));
        const frame: Scope = .{ .parent = parent, .kind = kind, .is_strict = strict };
        const epoch = self.scope_history.events.items.len;
        errdefer self.scope_history.events.shrinkRetainingCapacity(epoch);
        self.scope_history.recordBirth(self.allocator, self.ast, id, frame, owner, .{}) catch |err| return historyError(err);
        try self.scopes.append(self.allocator, frame);
        errdefer _ = self.scopes.pop();
        try self.scope_maps.append(self.allocator, .empty);
        if (!owner.isNone()) try self.scope_owner_map.put(self.allocator, @backingInt(owner), @backingInt(id));
        return id;
    }

    /// 동일한 어휘 경계를 가진 노드를 트랜스포머가 복사했을 때 소유자를 새 AST 노드로 옮긴다.
    /// 기존 노드를 재방문해도 scope_id를 새로 만들지 않는다.
    pub fn remapScopeOwner(self: *SemanticEditor, old_owner: NodeIndex, new_owner: NodeIndex) Error!void {
        if (old_owner.isNone() or new_owner.isNone() or
            @backingInt(old_owner) >= self.ast.nodes.items.len or
            @backingInt(new_owner) >= self.ast.nodes.items.len) return error.InvalidNode;
        const old_key = @backingInt(old_owner);
        const new_key = @backingInt(new_owner);
        const old_tag = self.ast.getNode(old_owner).tag;
        const new_tag = self.ast.getNode(new_owner).tag;
        if (old_tag != new_tag and
            !(old_tag == .arrow_function_expression and new_tag == .function_expression) and
            !(old_tag == .for_of_statement and new_tag == .for_statement) and
            !(old_tag == .for_await_of_statement and new_tag == .while_statement) and
            !(old_tag == .block_statement and new_tag == .while_statement) and
            !(old_tag == .class_declaration and new_tag == .class_expression) and
            !(old_tag == .class_expression and new_tag == .class_declaration) and
            !(old_tag == .function_declaration and new_tag == .function_expression) and
            !(old_tag == .function_expression and new_tag == .method_definition) and
            !(old_tag == .method_definition and (new_tag == .function_declaration or new_tag == .function_expression)))
            return error.InvalidNode;
        const scope_id = self.scope_owner_map.get(old_key) orelse return error.InvalidScope;
        if (old_key == new_key) return;
        if (scope_id >= self.scopes.items.len) return error.InvalidScope;
        if (self.scope_owner_map.get(new_key)) |existing| {
            if (existing != scope_id) return error.ScopeOwnerConflict;
        }
        // Preserve the actual copy edge as one ordered transition. A pair of
        // independent insertion/removal events loses its source-owner lineage.
        try self.scope_owner_map.ensureUnusedCapacity(self.allocator, 1);
        self.scope_history.recordOwner(self.allocator, self.ast, @fromBackingInt(scope_id), self.scopes.items[scope_id], old_owner, new_owner, .{}) catch |err| return historyError(err);
        _ = self.scope_owner_map.remove(old_key);
        self.scope_owner_map.putAssumeCapacity(new_key, scope_id);
    }

    /// A destructuring for initializer becomes a statement region while the
    /// original header scope remains its lexical owner. This is deliberately
    /// separate from the generic copied-owner tag transitions.
    pub fn publishIteratorForRegion(self: *SemanticEditor, source: NodeIndex, initializer: NodeIndex, region: NodeIndex, ready: NodeIndex, loop: NodeIndex, expected_scope: ScopeId) Error!void {
        for ([_]NodeIndex{ source, initializer, region, ready, loop }) |node| {
            if (node.isNone() or @backingInt(node) >= self.ast.nodes.items.len) return error.InvalidNode;
        }
        const before = self.ast.getNode(source);
        const after = self.ast.getNode(region);
        const prepared = self.ast.getNode(ready);
        const iteration = self.ast.getNode(loop);
        if (before.tag != .for_statement or after.tag != .block_statement or
            prepared.tag != .block_statement or iteration.tag != .for_statement) return error.InvalidNode;
        const extras = self.ast.extra_data.items.len;
        if (before.data.extra > extras or extras - before.data.extra < 4 or
            iteration.data.extra > extras or extras - iteration.data.extra < 4 or
            after.data.list.start > extras or after.data.list.len > extras - after.data.list.start) return error.InvalidNode;
        if (self.ast.readExtraNode(before.data.extra, 0) != initializer or
            !self.ast.readExtraNode(iteration.data.extra, 0).isNone()) return error.InvalidNode;
        const scope = self.scope_owner_map.get(@backingInt(source)) orelse return error.InvalidScope;
        if (scope != @backingInt(expected_scope) or scope >= self.scopes.items.len or
            self.scopes.items[scope].kind != .block) return error.InvalidScope;
        // Recorder captures these immutable rows in source-node order. Query
        // that index rather than rescanning every owner for each loop.
        const owners = self.scope_history.source_owners;
        var low: usize = 0;
        var high = owners.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (@backingInt(owners[middle].owner.node) < @backingInt(source)) low = middle + 1 else high = middle;
        }
        if (low == owners.len or owners[low].owner.node != source or
            owners[low].scope != expected_scope or owners[low].owner.tag != .for_statement) return error.InvalidNode;
        const ready_scope = self.scope_owner_map.get(@backingInt(ready)) orelse return error.InvalidScope;
        const loop_scope = self.scope_owner_map.get(@backingInt(loop)) orelse return error.InvalidScope;
        if (ready_scope >= self.scopes.items.len or loop_scope >= self.scopes.items.len or
            self.scopes.items[ready_scope].parent != expected_scope or
            self.scopes.items[loop_scope].parent != expected_scope) return error.InvalidScope;
        if (after.data.list.len < 2 or
            self.ast.readExtraNode(after.data.list.start, after.data.list.len - 2) != ready or
            self.ast.readExtraNode(after.data.list.start, after.data.list.len - 1) != loop) return error.InvalidNode;
        for (0..after.data.list.len - 2) |offset| {
            const declaration_node = self.ast.readExtraNode(after.data.list.start, @intCast(offset));
            if (declaration_node.isNone() or @backingInt(declaration_node) >= self.ast.nodes.items.len) return error.InvalidNode;
            const declaration = self.ast.getNode(declaration_node);
            if (declaration.tag != .variable_declaration or declaration.data.extra > extras or extras - declaration.data.extra < 3) return error.InvalidNode;
            if (self.ast.readExtra(declaration.data.extra, 0) != @backingInt(ast_mod.VariableDeclarationKind.@"var")) return error.InvalidNode;
            const start = self.ast.readExtra(declaration.data.extra, 1);
            const count = self.ast.readExtra(declaration.data.extra, 2);
            if (start > extras or count > extras - start) return error.InvalidNode;
            for (0..count) |entry| {
                const declarator_node = self.ast.readExtraNode(start, @intCast(entry));
                if (declarator_node.isNone() or @backingInt(declarator_node) >= self.ast.nodes.items.len) return error.InvalidNode;
                const declarator = self.ast.getNode(declarator_node);
                if (declarator.tag != .variable_declarator or declarator.data.extra > extras or extras - declarator.data.extra < 3 or
                    !self.ast.readExtraNode(declarator.data.extra, 2).isNone()) return error.InvalidNode;
                const binding = self.ast.readExtraNode(declarator.data.extra, 0);
                if (binding.isNone() or @backingInt(binding) >= self.ast.nodes.items.len or
                    self.ast.getNode(binding).tag != .binding_identifier) return error.InvalidNode;
            }
        }
        if (self.scope_owner_map.contains(@backingInt(region))) return error.ScopeOwnerConflict;
        try self.scope_owner_map.ensureUnusedCapacity(self.allocator, 1);
        self.scope_history.recordOwner(self.allocator, self.ast, expected_scope, self.scopes.items[scope], source, region, .{}) catch |err| return historyError(err);
        _ = self.scope_owner_map.remove(@backingInt(source));
        self.scope_owner_map.putAssumeCapacity(@backingInt(region), scope);
    }

    /// A source for header keeps its condition/update slots and exact ScopeId.
    /// The producer-owned cleanup region adds a fresh parent/try body without
    /// replacing the source loop owner or its initializer publication lane.
    pub fn publishIteratorForReferenceRegion(self: *SemanticEditor, source: NodeIndex, source_label: NodeIndex, region: NodeIndex, body: NodeIndex, loop: NodeIndex, expected_scope: ScopeId) Error!void {
        for ([_]NodeIndex{ source, region, body, loop }) |index|
            if (index.isNone() or @backingInt(index) >= self.ast.nodes.items.len) return error.InvalidNode;
        const before = self.ast.getNode(source);
        const after = self.ast.getNode(region);
        const try_body = self.ast.getNode(body);
        const iteration = self.ast.getNode(loop);
        const extras = self.ast.extra_data.items.len;
        if (before.tag != .for_statement or after.tag != .block_statement or
            try_body.tag != .block_statement or iteration.tag != .for_statement or source != loop or
            before.data.extra != iteration.data.extra or !std.meta.eql(before.span, iteration.span)) return error.InvalidNode;
        if (before.data.extra > extras or extras - before.data.extra < 4 or
            after.data.list.start > extras or after.data.list.len > extras - after.data.list.start or
            try_body.data.list.start > extras or try_body.data.list.len > extras - try_body.data.list.start or
            after.data.list.len == 0 or try_body.data.list.len != 1) return error.InvalidNode;
        const child = self.ast.readExtraNode(try_body.data.list.start, 0);
        if (source_label.isNone()) {
            if (child != loop) return error.InvalidNode;
        } else {
            if (@backingInt(source_label) >= self.ast.nodes.items.len or child.isNone() or @backingInt(child) >= self.ast.nodes.items.len) return error.InvalidNode;
            const source_labeled = self.ast.getNode(source_label);
            const output_labeled = self.ast.getNode(child);
            if (source_labeled.tag != .labeled_statement or source_labeled.data.binary.right != source or
                output_labeled.tag != .labeled_statement or output_labeled.data.binary.left != source_labeled.data.binary.left or
                output_labeled.data.binary.right != loop) return error.InvalidNode;
        }
        const statement_index = self.ast.readExtraNode(after.data.list.start, after.data.list.len - 1);
        if (statement_index.isNone() or @backingInt(statement_index) >= self.ast.nodes.items.len) return error.InvalidNode;
        const statement = self.ast.getNode(statement_index);
        if (statement.tag != .try_statement or statement.data.ternary.a != body or
            statement.data.ternary.b.isNone() or statement.data.ternary.c.isNone()) return error.InvalidNode;
        const scope = self.scope_owner_map.get(@backingInt(source)) orelse return error.InvalidScope;
        const body_scope = self.scope_owner_map.get(@backingInt(body)) orelse return error.InvalidScope;
        const region_scope = self.scope_owner_map.get(@backingInt(region)) orelse return error.InvalidScope;
        if (scope != @backingInt(expected_scope) or scope >= self.scopes.items.len or
            body_scope >= self.scopes.items.len or region_scope >= self.scopes.items.len or
            region_scope < self.scope_history.source_scopes.len or body_scope < self.scope_history.source_scopes.len or
            self.scopes.items[scope].kind != .block or self.scopes.items[body_scope].kind != .block or
            self.scopes.items[region_scope].kind != .block or self.scopes.items[body_scope].parent != @as(ScopeId, @fromBackingInt(region_scope)) or
            self.scopes.items[region_scope].parent != self.scopes.items[scope].parent) return error.InvalidScope;
        const owners = self.scope_history.source_owners;
        var low: usize = 0;
        var high = owners.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (@backingInt(owners[middle].owner.node) < @backingInt(source)) low = middle + 1 else high = middle;
        }
        if (low == owners.len or owners[low].owner.node != source or
            owners[low].scope != expected_scope or owners[low].owner.tag != .for_statement) return error.InvalidNode;
        // Prefix writes reset only exact generated temporary references. No
        // user expression or physical source declaration can enter this lane.
        for (0..after.data.list.len - 1) |offset| {
            const prefix_index = self.ast.readExtraNode(after.data.list.start, @intCast(offset));
            if (prefix_index.isNone() or @backingInt(prefix_index) >= self.ast.nodes.items.len) return error.InvalidNode;
            const prefix = self.ast.getNode(prefix_index);
            if (prefix.tag != .expression_statement) return error.InvalidNode;
            const assignment_index = prefix.data.unary.operand;
            if (assignment_index.isNone() or @backingInt(assignment_index) >= self.ast.nodes.items.len) return error.InvalidNode;
            const assignment = self.ast.getNode(assignment_index);
            if (assignment.tag != .assignment_expression) return error.InvalidNode;
            const reference = (try self.referenceForNode(assignment.data.binary.left)) orelse return error.ReferenceNotFound;
            if (!reference.flags.write or reference.flags.read or reference.scope_id != @as(ScopeId, @fromBackingInt(region_scope)) or
                reference.symbol_id.isNone() or @backingInt(reference.symbol_id) >= self.symbols.items.len or
                self.symbols.items[@backingInt(reference.symbol_id)].kind != .variable_var or
                self.symbols.items[@backingInt(reference.symbol_id)].name.start & Ast.STRING_TABLE_BIT == 0 or
                self.symbols.items[@backingInt(reference.symbol_id)].synthetic_name.len == 0) return error.InvalidSymbol;
            const value_index = assignment.data.binary.right;
            if (value_index.isNone() or @backingInt(value_index) >= self.ast.nodes.items.len) return error.InvalidNode;
            const value = self.ast.getNode(value_index);
            if (value.tag == .boolean_literal and value.data.none == 0) continue;
            if (value.tag != .unary_expression or value.data.extra > extras or extras - value.data.extra < 2 or
                self.ast.readExtra(value.data.extra, 1) != @backingInt(@import("../lexer/token.zig").Kind.kw_void)) return error.InvalidNode;
            const zero_index = self.ast.readExtraNode(value.data.extra, 0);
            if (zero_index.isNone() or @backingInt(zero_index) >= self.ast.nodes.items.len) return error.InvalidNode;
            const zero = self.ast.getNode(zero_index);
            if (zero.tag != .numeric_literal or !std.mem.eql(u8, self.ast.getText(zero.span), "0")) return error.InvalidNode;
        }
        try self.reparentScope(expected_scope, @fromBackingInt(body_scope));
    }

    /// Transfer an owner after a controlled in-place rewrite changed the old
    /// node's tag before semantic edits are finalized. The caller must have
    /// recorded this exact replacement; all node, scope, and conflict checks
    /// still apply here.
    pub fn remapScopeOwnerAfterInPlaceRewrite(self: *SemanticEditor, old_owner: NodeIndex, new_owner: NodeIndex) Error!void {
        if (old_owner.isNone() or new_owner.isNone() or
            @backingInt(old_owner) >= self.ast.nodes.items.len or
            @backingInt(new_owner) >= self.ast.nodes.items.len) return error.InvalidNode;
        const old_key = @backingInt(old_owner);
        const new_key = @backingInt(new_owner);
        const scope_id = self.scope_owner_map.get(old_key) orelse return error.InvalidScope;
        if (old_key == new_key) return;
        if (self.scope_owner_map.get(new_key)) |existing| {
            if (existing != scope_id) return error.ScopeOwnerConflict;
        } else {
            try self.putScopeOwner(new_owner, @fromBackingInt(scope_id));
        }
        _ = try self.removeScopeOwner(old_owner);
    }

    /// Remove an empty generated block boundary after a lowering flattens its
    /// owner node out of the output AST. Children keep their own scopes and
    /// are reparented to the removed scope's parent; a scope with bindings or
    /// references cannot be elided.
    pub fn elideEmptyGeneratedScopeOwner(self: *SemanticEditor, owner: NodeIndex) Error!bool {
        if (owner.isNone() or @backingInt(owner) >= self.ast.nodes.items.len) return error.InvalidNode;
        const owner_raw = @backingInt(owner);
        const scope_raw = self.scope_owner_map.get(owner_raw) orelse return false;
        if (scope_raw >= self.scopes.items.len) return error.InvalidScope;
        const scope_id: ScopeId = @fromBackingInt(@intCast(scope_raw));
        const scope = self.scopes.items[scope_raw];
        if (scope.kind != .block and scope.kind != .switch_block) return false;
        if (scope.parent.isNone() or !self.validScope(scope.parent)) return error.InvalidScope;
        if (scope.symbol_count != 0 or self.scope_maps.items[scope_raw].count() != 0) return false;
        for (self.symbols.items) |symbol| {
            if (symbol.scope_id == scope_id or symbol.origin_scope == scope_id) return false;
        }
        for (self.references.items) |reference| {
            if (reference.scope_id == scope_id) return false;
        }
        var owner_iter = self.scope_owner_map.iterator();
        while (owner_iter.next()) |entry| {
            if (entry.key_ptr.* != owner_raw and entry.value_ptr.* == scope_raw) return false;
        }

        const parent = scope.parent;
        const prepared_scopes = try self.allocator.dupe(Scope, self.scopes.items);
        defer self.allocator.free(prepared_scopes);
        prepared_scopes[parent.toIndex()].subtree_has_direct_eval =
            prepared_scopes[parent.toIndex()].subtree_has_direct_eval or scope.subtree_has_direct_eval;
        prepared_scopes[parent.toIndex()].subtree_has_with =
            prepared_scopes[parent.toIndex()].subtree_has_with or scope.subtree_has_with;
        self.scope_history.recordFrames(self.allocator, self.ast, self.scopes.items, prepared_scopes, &self.scope_owner_map, scope_id, parent, .{}) catch |err| return historyError(err);
        @memcpy(self.scopes.items, prepared_scopes);
        for (self.scopes.items, 0..) |child, child_index| {
            if (child.parent == scope_id) try self.reparentScope(@fromBackingInt(@intCast(@as(u32, @intCast(child_index)))), parent);
        }
        _ = try self.removeScopeOwner(owner);
        return true;
    }

    /// AST 서브트리를 새 함수 안으로 옮길 때 기존 스코프 ID를 유지하며 부모만 바꾼다.
    /// 호출자는 이전 부모에만 보이던 참조를 finish 전에 재바인딩하거나 제거해야 한다.
    pub fn reparentScope(self: *SemanticEditor, scope: ScopeId, new_parent: ScopeId) Error!void {
        if (!self.validScope(scope) or !self.validScope(new_parent)) return error.InvalidScope;
        if (self.scopes.items[scope.toIndex()].parent.isNone()) return error.InvalidScope;
        var cursor = new_parent;
        var hops: usize = 0;
        while (!cursor.isNone()) : (hops += 1) {
            if (hops >= self.scopes.items.len or !self.validScope(cursor) or cursor == scope) return error.InvalidScope;
            cursor = self.scopes.items[cursor.toIndex()].parent;
        }
        if (self.scopes.items[scope.toIndex()].parent == new_parent) return;

        if (self.scope_history.enabled) {
            const before = try self.allocator.dupe(Scope, self.scopes.items);
            defer self.allocator.free(before);
            const epoch = self.scope_history.events.items.len;
            const before_reparented = self.scope_reparented;
            // This recorder is disabled only inside the existing deterministic
            // operation; the original before array is restored on any error.
            self.scope_history.enabled = false;
            self.reparentScope(scope, new_parent) catch |err| {
                @memcpy(self.scopes.items, before);
                self.scope_reparented = before_reparented;
                self.scope_history.enabled = true;
                return err;
            };
            self.scope_history.enabled = true;
            self.scope_history.recordFrames(self.allocator, self.ast, before, self.scopes.items, &self.scope_owner_map, scope, new_parent, .{}) catch |err| {
                @memcpy(self.scopes.items, before);
                self.scope_reparented = before_reparented;
                self.scope_history.events.shrinkRetainingCapacity(epoch);
                return historyError(err);
            };
            return;
        }
        const was_strict = self.scopes.items[scope.toIndex()].is_strict;
        self.scopes.items[scope.toIndex()].parent = new_parent;
        self.scope_reparented = true;
        const new_strict = self.scopes.items[new_parent.toIndex()].is_strict;
        if (new_strict and !was_strict) {
            for (self.scopes.items, 0..) |*candidate, i| {
                var ancestor: ScopeId = @fromBackingInt(@intCast(@as(u32, @intCast(i))));
                var depth: usize = 0;
                while (!ancestor.isNone() and depth < self.scopes.items.len) : (depth += 1) {
                    if (!self.validScope(ancestor)) return error.InvalidScope;
                    if (ancestor == scope) {
                        candidate.is_strict = true;
                        break;
                    }
                    ancestor = self.scopes.items[ancestor.toIndex()].parent;
                }
            }
        }
        const moved = self.scopes.items[scope.toIndex()];
        cursor = new_parent;
        hops = 0;
        while (!cursor.isNone() and hops < self.scopes.items.len) : (hops += 1) {
            const ancestor = &self.scopes.items[cursor.toIndex()];
            ancestor.subtree_has_direct_eval = ancestor.subtree_has_direct_eval or moved.subtree_has_direct_eval;
            ancestor.subtree_has_with = ancestor.subtree_has_with or moved.subtree_has_with;
            cursor = ancestor.parent;
        }
    }

    /// analyzer 는 escape 로 쓴 이름(`\u0078`)을 원문 키와 디코딩 키(`x`) 둘 다로 넣는다.
    /// 원문 키를 옮기거나 지울 때 디코딩 키가 옛 스코프에 남으면 `x` 참조가 이 심볼로
    /// 잘못 풀린다 (#5667). 디코딩 키가 같은 심볼을 가리키면 떼어내 그 키를 돌려준다.
    fn takeDecodedAlias(self: *SemanticEditor, scope: ScopeId, name: []const u8, decoded_name: []const u8, symbol_index: usize) ?[]const u8 {
        if (std.mem.eql(u8, decoded_name, name)) return null;
        const map = &self.scope_maps.items[scope.toIndex()];
        if (map.get(decoded_name) != symbol_index) return null;
        return (map.fetchRemove(decoded_name) orelse return null).key;
    }

    /// Move one exact binding when lowering replaces its lexical boundary with
    /// a generated boundary that encloses all surviving references.
    pub fn moveSymbolToScope(self: *SemanticEditor, symbol: SymbolId, new_scope: ScopeId) Error!void {
        if (!self.validSymbol(symbol) or !self.validScope(new_scope)) return error.InvalidScope;
        const symbol_index = @backingInt(symbol);
        const old_scope = self.symbols.items[symbol_index].scope_id;
        if (old_scope == new_scope) return;
        if (!self.validScope(old_scope)) return error.InvalidScope;
        // A renamed symbol (e.g. a split parameter) is keyed by its emitted spelling.
        const synthetic_name = self.symbols.items[symbol_index].synthetic_name;
        const name = if (synthetic_name.len > 0)
            synthetic_name
        else
            try self.ast.getTextStable(self.allocator, self.symbols.items[symbol_index].name);
        if (self.scope_maps.items[old_scope.toIndex()].get(name) != symbol_index) return error.InvalidScope;
        const decoded_name = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, name);
        defer if (decoded_name.ptr != name.ptr) self.allocator.free(decoded_name);
        if (self.scope_maps.items[new_scope.toIndex()].get(name)) |existing| {
            if (existing != symbol_index) return error.DuplicateBinding;
        } else {
            try self.scope_maps.items[new_scope.toIndex()].put(self.allocator, name, symbol_index);
        }
        _ = self.scope_maps.items[old_scope.toIndex()].remove(name);
        if (self.takeDecodedAlias(old_scope, name, decoded_name, symbol_index)) |alias| {
            if (self.scope_maps.items[new_scope.toIndex()].get(alias) == null) {
                try self.scope_maps.items[new_scope.toIndex()].put(self.allocator, alias, symbol_index);
            }
        }
        std.debug.assert(self.scopes.items[old_scope.toIndex()].symbol_count > 0);
        self.scopes.items[old_scope.toIndex()].symbol_count -= 1;
        self.scopes.items[new_scope.toIndex()].symbol_count +|= 1;
        self.symbols.items[symbol_index].scope_id = new_scope;
        for (self.references.items) |*reference| {
            if (reference.symbol_id == symbol and reference.flags.declare) reference.scope_id = new_scope;
        }
    }

    /// 서브트리 이전 시 기존 참조가 새 바인딩을 가리키도록 바꾼다.
    pub fn rebindReference(self: *SemanticEditor, node: NodeIndex, symbol: SymbolId) Error!void {
        if (!self.validSymbol(symbol)) return error.InvalidSymbol;
        try self.ensureReferenceIndex();
        const slot = try self.ensureNodeSlot(node);
        const i = self.reference_index.get(@backingInt(node)) orelse return error.ReferenceNotFound;
        const ref = &self.references.items[i];
        if (ref.flags.declare) return error.InvalidNode;
        if (!self.visibleFrom(symbol, ref.scope_id)) return error.InvalidScope;
        self.removeCounts(ref.symbol_id, ref.flags);
        ref.symbol_id = symbol;
        self.symbol_ids.items[slot] = @backingInt(symbol);
        self.addCounts(symbol, ref.flags);
    }

    /// 참조의 위치와 대상을 함께 바꾼다. 이전 대상은 새 스코프에서 보이지 않고
    /// 새 대상은 이전 스코프에서 보이지 않는 경우에도 최종 쌍만 유효하면 이동한다.
    /// 오류가 나면 Reference, SymbolId, 사용 횟수는 변경하지 않는다.
    pub fn relocateReference(
        self: *SemanticEditor,
        node: NodeIndex,
        scope: ScopeId,
        symbol: SymbolId,
        stmt_idx: u32,
        scope_stmt_idx: u32,
    ) Error!void {
        if (!self.validScope(scope)) return error.InvalidScope;
        if (!self.validSymbol(symbol)) return error.InvalidSymbol;
        try self.requireIdentifier(node);
        if (self.ast.getNode(node).tag == .binding_identifier) return error.InvalidNode;
        try self.ensureReferenceIndex();
        const i = self.reference_index.get(@backingInt(node)) orelse return error.ReferenceNotFound;
        const current = self.references.items[i];
        if (current.flags.declare or (!current.flags.read and !current.flags.write)) return error.InvalidNode;
        if (!self.validScope(current.scope_id)) return error.InvalidScope;
        if (!self.validSymbol(current.symbol_id)) return error.InvalidSymbol;
        const slot = @backingInt(node);
        if (slot >= self.symbol_ids.items.len or self.symbol_ids.items[slot] != @as(?u32, @backingInt(current.symbol_id)))
            return error.InvalidSymbol;
        if (!self.visibleFrom(symbol, scope)) return error.InvalidScope;

        if (current.symbol_id != symbol and countsAsValue(current.flags)) {
            const source_counts = self.symbols.items[@backingInt(current.symbol_id)];
            const target_counts = self.symbols.items[@backingInt(symbol)];
            if (source_counts.reference_count == 0 or target_counts.reference_count == std.math.maxInt(u32))
                return error.InvalidSymbol;
            if (current.flags.write and
                (source_counts.write_count == 0 or target_counts.write_count == std.math.maxInt(u32)))
                return error.InvalidSymbol;
        }

        if (current.symbol_id != symbol) {
            self.removeCounts(current.symbol_id, current.flags);
            self.addCounts(symbol, current.flags);
        }
        self.references.items[i].scope_id = scope;
        self.references.items[i].symbol_id = symbol;
        self.references.items[i].stmt_idx = stmt_idx;
        self.references.items[i].scope_stmt_idx = scope_stmt_idx;
        self.symbol_ids.items[slot] = @backingInt(symbol);
    }

    /// AST 복사가 만든 새 식별자에 원본 참조의 대상과 read/write 플래그를 복제한다.
    /// 원본 노드가 최종 AST에서 사라졌다면 caller가 removeReference로 정리한다.
    pub fn cloneReference(self: *SemanticEditor, source: NodeIndex, clone: NodeIndex, scope: ScopeId, stmt_idx: u32, scope_stmt_idx: u32) Error!void {
        try self.ensureReferenceIndex();
        const source_i = self.reference_index.get(@backingInt(source)) orelse return error.ReferenceNotFound;
        const ref = self.references.items[source_i];
        if (ref.flags.declare) return error.InvalidNode;
        return self.addCopiedReference(clone, ref.symbol_id, scope, ref.flags, stmt_idx, scope_stmt_idx);
    }

    pub fn cloneReferenceAtSameLocation(self: *SemanticEditor, source: NodeIndex, clone: NodeIndex) Error!void {
        try self.ensureReferenceIndex();
        const i = self.reference_index.get(@backingInt(source)) orelse return error.ReferenceNotFound;
        const ref = self.references.items[i];
        return self.cloneReference(source, clone, ref.scope_id, ref.stmt_idx, ref.scope_stmt_idx);
    }

    fn bindingScope(self: *const SemanticEditor, lexical_scope: ScopeId, kind: SymbolKind) Error!ScopeId {
        if (!self.validScope(lexical_scope)) return error.InvalidScope;
        if (kind != .variable_var) return lexical_scope;
        var scope = lexical_scope;
        var hops: usize = 0;
        while (hops < self.scopes.items.len) : (hops += 1) {
            if (self.scopes.items[scope.toIndex()].kind.isVarScope()) return scope;
            scope = self.scopes.items[scope.toIndex()].parent;
            if (scope.isNone() or !self.validScope(scope)) return error.InvalidScope;
        }
        return error.InvalidScope;
    }

    /// Reserve a generated `var` identity before its final declaration node
    /// exists. The hoister later attaches the emitted binding to this SymbolId.
    pub fn reserveSyntheticTempSymbol(
        self: *SemanticEditor,
        name_span: Span,
        declaration_span: Span,
        lexical_scope: ScopeId,
    ) Error!SymbolId {
        if (name_span.start & Ast.STRING_TABLE_BIT == 0) return error.InvalidNode;
        const target = try self.bindingScope(lexical_scope, .variable_var);
        const name = try self.ast.getTextStable(self.allocator, name_span);
        if (self.scope_maps.items[target.toIndex()].contains(name)) return error.DuplicateBinding;

        const id: SymbolId = @fromBackingInt(@intCast(@as(u32, @intCast(self.symbols.items.len))));
        try self.symbols.append(self.allocator, .{
            .name = name_span,
            .scope_id = target,
            .origin_scope = lexical_scope,
            .kind = .variable_var,
            .decl_flags = SymbolKind.variable_var.declFlags(),
            .declaration_span = declaration_span,
            .synthetic_name = name,
        });
        errdefer _ = self.symbols.pop();
        try self.scope_maps.items[target.toIndex()].put(self.allocator, name, @backingInt(id));
        errdefer _ = self.scope_maps.items[target.toIndex()].remove(name);
        try self.references.append(self.allocator, .{
            .node_index = .none,
            .declaration_node_index = .none,
            .scope_id = target,
            .symbol_id = id,
            .stmt_idx = Reference.NO_STMT,
            .scope_stmt_idx = Reference.NO_STMT,
            .flags = .{ .declare = true },
        });
        self.scopes.items[target.toIndex()].symbol_count +|= 1;
        return id;
    }

    /// 새 합성 바인딩을 선언한다. name_span은 AST string table의 이름이어야 한다.
    /// stmt_idx는 최상위 문장, scope_stmt_idx는 직접 소속된 스코프의 문장 인덱스다.
    pub fn declare(
        self: *SemanticEditor,
        binding: NodeIndex,
        name_span: Span,
        declaration_span: Span,
        lexical_scope: ScopeId,
        kind: SymbolKind,
        stmt_idx: u32,
        scope_stmt_idx: u32,
    ) Error!SymbolId {
        const node_slot = try self.ensureNodeSlot(binding);
        if (self.ast.getNode(binding).tag != .binding_identifier) return error.InvalidNode;
        if (name_span.start & Ast.STRING_TABLE_BIT == 0) return error.InvalidNode;
        if (!std.mem.eql(u8, self.ast.getText(self.ast.getNode(binding).data.string_ref), self.ast.getText(name_span))) return error.InvalidNode;
        if (self.symbol_ids.items[node_slot] != null) return error.AlreadyBound;
        const target = try self.bindingScope(lexical_scope, kind);
        const name = try self.ast.getTextStable(self.allocator, name_span);
        if (self.scope_maps.items[target.toIndex()].get(name)) |_| {
            return error.DuplicateBinding;
        }
        const id: SymbolId = @fromBackingInt(@intCast(@as(u32, @intCast(self.symbols.items.len))));
        try self.symbols.append(self.allocator, .{
            .name = name_span,
            .scope_id = target,
            .origin_scope = lexical_scope,
            .kind = kind,
            .decl_flags = kind.declFlags(),
            .declaration_span = declaration_span,
            .synthetic_name = name,
        });
        try self.scope_maps.items[target.toIndex()].put(self.allocator, name, @backingInt(id));
        try self.references.append(self.allocator, .{
            .node_index = .none,
            .declaration_node_index = binding,
            .scope_id = target,
            .symbol_id = id,
            .stmt_idx = stmt_idx,
            .scope_stmt_idx = scope_stmt_idx,
            .flags = .{ .declare = true },
        });
        self.symbol_ids.items[node_slot] = @backingInt(id);
        self.scopes.items[target.toIndex()].symbol_count +|= 1;
        return id;
    }

    /// A helper import gives its scope-map name to a user binding with the same
    /// spelling. Once that binding is gone, the name belongs to the helper again.
    fn restoreHelperBinding(self: *SemanticEditor, scope: ScopeId, name: []const u8) Error!void {
        const helper = self.helper_scope_map.get(name) orelse return;
        if (helper >= self.symbols.items.len or self.symbols.items[helper].scope_id != scope) return;
        const map = &self.scope_maps.items[scope.toIndex()];
        if (map.contains(name)) return;
        try map.put(self.allocator, self.symbols.items[helper].synthetic_name, helper);
        self.scopes.items[scope.toIndex()].symbol_count +|= 1;
    }

    /// 헬퍼 import의 local은 parser reference 노드거나 default specifier 노드다.
    /// 사용자 동명 선언과 충돌해도 별도 helper_scope_map에 보관한다.
    pub fn declareHelperImport(self: *SemanticEditor, local: NodeIndex, name_span: Span, declaration_span: Span, scope: ScopeId) Error!SymbolId {
        if (!self.validScope(scope)) return error.InvalidScope;
        if (name_span.start & Ast.STRING_TABLE_BIT == 0) return error.InvalidNode;
        const slot = try self.ensureHelperImportSlot(local);
        switch (self.ast.getNode(local).tag) {
            .identifier_reference, .import_default_specifier => {},
            else => return error.InvalidNode,
        }
        if (self.symbol_ids.items[slot] != null) return error.AlreadyBound;
        if (self.helper_scope_map.contains(self.ast.getText(name_span))) return error.DuplicateBinding;
        const id = try self.reserveRuntimeHelperSymbol(name_span, declaration_span, scope, false, false);
        try self.attachRuntimeHelperImport(local, id, declaration_span);
        return id;
    }

    /// Reserve a helper SymbolId as soon as its first generated reference is
    /// created. The later import specifier attaches to this same ID; the local
    /// spelling only interns the helper declaration in helper_scope_map.
    pub fn reserveRuntimeHelperSymbol(
        self: *SemanticEditor,
        name_span: Span,
        declaration_span: Span,
        scope: ScopeId,
        is_preamble: bool,
        defer_import_name: bool,
    ) Error!SymbolId {
        if (!self.validScope(scope)) return error.InvalidScope;
        if (name_span.start & Ast.STRING_TABLE_BIT == 0) return error.InvalidNode;
        const name = try self.ast.getTextStable(self.allocator, name_span);
        if (self.helper_scope_map.get(name)) |raw_id| {
            if (raw_id >= self.symbols.items.len) return error.InvalidSymbol;
            const existing = self.symbols.items[raw_id];
            const expected_kind: ?SyntheticKind = if (is_preamble)
                .runtime_helper_preamble
            else if (defer_import_name)
                .runtime_helper_import
            else
                null;
            if (existing.scope_id != scope or existing.kind != .import_binding or
                !std.mem.eql(u8, existing.synthetic_name, name) or
                existing.synthetic_kind != expected_kind)
                return error.DuplicateBinding;
            return @fromBackingInt(@intCast(raw_id));
        }

        const id: SymbolId = @fromBackingInt(@intCast(@as(u32, @intCast(self.symbols.items.len))));
        try self.symbols.append(self.allocator, .{
            .name = name_span,
            .scope_id = scope,
            .origin_scope = scope,
            .kind = .import_binding,
            .decl_flags = SymbolKind.import_binding.declFlags(),
            .declaration_span = declaration_span,
            .synthetic_kind = if (is_preamble) .runtime_helper_preamble else if (defer_import_name) .runtime_helper_import else null,
            .synthetic_name = name,
            .output_name_hint = if (defer_import_name and !is_preamble) name else "",
        });
        errdefer _ = self.symbols.pop();
        try self.helper_scope_map.put(self.allocator, name, @backingInt(id));
        errdefer _ = self.helper_scope_map.remove(name);
        var added_scope_binding = false;
        if (!self.scope_maps.items[scope.toIndex()].contains(name)) {
            try self.scope_maps.items[scope.toIndex()].put(self.allocator, name, @backingInt(id));
            self.scopes.items[scope.toIndex()].symbol_count +|= 1;
            added_scope_binding = true;
        }
        errdefer if (added_scope_binding) {
            _ = self.scope_maps.items[scope.toIndex()].remove(name);
            self.scopes.items[scope.toIndex()].symbol_count -= 1;
        };
        try self.references.append(self.allocator, .{
            .node_index = .none,
            .scope_id = scope,
            .symbol_id = id,
            .stmt_idx = Reference.NO_STMT,
            .scope_stmt_idx = Reference.NO_STMT,
            .flags = .{ .declare = true },
        });
        return id;
    }

    /// Attach the generated import's local node to a helper ID reserved by an
    /// earlier call. This does not create a second declaration or SymbolId.
    pub fn attachRuntimeHelperImport(self: *SemanticEditor, local: NodeIndex, id: SymbolId, declaration_span: Span) Error!void {
        if (!self.validSymbol(id)) return error.InvalidSymbol;
        const slot = try self.ensureHelperImportSlot(local);
        switch (self.ast.getNode(local).tag) {
            .identifier_reference, .import_default_specifier => {},
            else => return error.InvalidNode,
        }
        if (self.symbol_ids.items[slot] != null) return error.AlreadyBound;
        const symbol = &self.symbols.items[@backingInt(id)];
        if (symbol.kind != .import_binding or symbol.synthetic_kind == .runtime_helper_preamble)
            return error.InvalidSymbol;
        const local_name = try self.ast.getTextStable(self.allocator, self.ast.getNode(local).data.string_ref);
        if (!std.mem.eql(u8, symbol.synthetic_name, local_name) or
            self.helper_scope_map.get(local_name) != @as(?usize, @backingInt(id)))
            return error.InvalidSymbol;
        var declaration_reference: ?*Reference = null;
        for (self.references.items) |*reference| {
            if (reference.symbol_id != id or !reference.flags.declare) continue;
            if (!reference.declaration_node_index.isNone() and reference.declaration_node_index != local)
                return error.InvalidSymbol;
            declaration_reference = reference;
            break;
        }
        const declaration = declaration_reference orelse return error.ReferenceNotFound;
        self.symbol_ids.items[slot] = @backingInt(id);
        symbol.name = self.ast.getNode(local).data.string_ref;
        symbol.declaration_span = declaration_span;
        declaration.declaration_node_index = local;
    }

    /// 단일 파일 출력의 AST 밖 런타임 helper 선언을 helper 심볼로 등록한다.
    /// 이름은 최종 preamble이 출력할 alias이며, AST 노드 대신 helper_scope_map으로 연결한다.
    pub fn declareRuntimeHelperPreamble(self: *SemanticEditor, name_span: Span, declaration_span: Span, scope: ScopeId) Error!SymbolId {
        if (!self.validScope(scope)) return error.InvalidScope;
        if (name_span.start & Ast.STRING_TABLE_BIT == 0) return error.InvalidNode;
        const name = self.ast.getText(name_span);
        if (self.helper_scope_map.contains(name)) return error.DuplicateBinding;
        return self.reserveRuntimeHelperSymbol(name_span, declaration_span, scope, true, false);
    }

    fn countsAsValue(flags: ReferenceFlags) bool {
        return !flags.declare and !flags.type_context and !flags.value_as_type;
    }

    fn addCounts(self: *SemanticEditor, id: SymbolId, flags: ReferenceFlags) void {
        if (!countsAsValue(flags)) return;
        const sym = &self.symbols.items[@backingInt(id)];
        sym.reference_count += 1;
        if (flags.write) sym.write_count += 1;
    }

    fn removeCounts(self: *SemanticEditor, id: SymbolId, flags: ReferenceFlags) void {
        if (!countsAsValue(flags)) return;
        const sym = &self.symbols.items[@backingInt(id)];
        std.debug.assert(sym.reference_count > 0);
        sym.reference_count -= 1;
        if (flags.write) {
            std.debug.assert(sym.write_count > 0);
            sym.write_count -= 1;
        }
    }

    /// 참조 대상은 이름 검색 없이 호출자가 넘긴 SymbolId로 확정한다.
    pub fn addReference(
        self: *SemanticEditor,
        node: NodeIndex,
        symbol: SymbolId,
        scope: ScopeId,
        flags: ReferenceFlags,
        stmt_idx: u32,
        scope_stmt_idx: u32,
    ) Error!void {
        if (!self.validSymbol(symbol)) return error.InvalidSymbol;
        if (!self.validScope(scope)) return error.InvalidScope;
        if (!self.visibleFrom(symbol, scope)) return error.InvalidScope;
        const slot = try self.ensureNodeSlot(node);
        if (self.ast.getNode(node).tag == .binding_identifier or flags.declare) return error.InvalidNode;
        if (self.symbol_ids.items[slot] != null) return error.AlreadyBound;
        try self.appendReference(.{
            .node_index = node,
            .scope_id = scope,
            .symbol_id = symbol,
            .stmt_idx = stmt_idx,
            .scope_stmt_idx = scope_stmt_idx,
            .flags = flags,
        });
        self.symbol_ids.items[slot] = @backingInt(symbol);
        self.addCounts(symbol, flags);
    }

    /// 새 참조에 SymbolId가 먼저 복사된 경로에서 Reference를 명시적으로 붙인다.
    /// 같은 ID여도 이미 Reference가 있으면 중복으로 거부한다.
    pub fn addCopiedReference(
        self: *SemanticEditor,
        node: NodeIndex,
        symbol: SymbolId,
        scope: ScopeId,
        flags: ReferenceFlags,
        stmt_idx: u32,
        scope_stmt_idx: u32,
    ) Error!void {
        if (!self.validSymbol(symbol)) return error.InvalidSymbol;
        if (!self.validScope(scope) or !self.visibleFrom(symbol, scope)) return error.InvalidScope;
        const slot = try self.ensureNodeSlot(node);
        if (self.ast.getNode(node).tag == .binding_identifier or flags.declare) return error.InvalidNode;
        if (self.symbol_ids.items[slot]) |existing| {
            if (existing != @backingInt(symbol)) return error.AlreadyBound;
        }
        try self.ensureReferenceIndex();
        try self.appendReference(.{
            .node_index = node,
            .scope_id = scope,
            .symbol_id = symbol,
            .stmt_idx = stmt_idx,
            .scope_stmt_idx = scope_stmt_idx,
            .flags = flags,
        });
        self.symbol_ids.items[slot] = @backingInt(symbol);
        self.addCounts(symbol, flags);
    }

    /// Update one node's access mode without changing its symbol or location.
    /// Compound-assignment lowering uses this to turn its original target into
    /// a write and add a separate read reference for the generated value use.
    pub fn updateReferenceFlags(self: *SemanticEditor, node: NodeIndex, flags: ReferenceFlags) Error!void {
        if (flags.declare) return error.InvalidNode;
        try self.ensureReferenceIndex();
        const i = self.reference_index.get(@backingInt(node)) orelse return error.ReferenceNotFound;
        const current = self.references.items[i];
        if (current.flags.declare) return error.InvalidNode;
        if (!self.validSymbol(current.symbol_id) or !self.validScope(current.scope_id)) return error.InvalidSymbol;
        self.removeCounts(current.symbol_id, current.flags);
        self.references.items[i].flags = flags;
        self.addCounts(current.symbol_id, flags);
    }

    /// Materialize the analyzer's exact default-export facade. A user's
    /// `_default` may own the lexical map entry; that binding is never moved.
    pub fn materializeDefaultExportFacade(self: *SemanticEditor, source: NodeIndex, binding: NodeIndex, scope: ScopeId) Error!void {
        if (!self.validScope(scope) or source.isNone() or binding.isNone() or
            @backingInt(source) >= self.ast.nodes.items.len or @backingInt(binding) >= self.ast.nodes.items.len or
            @backingInt(source) >= self.symbol_ids.items.len) return error.InvalidNode;
        const original = self.ast.getNode(source);
        const output = self.ast.getNode(binding);
        if (original.tag != .export_default_declaration or output.tag != .binding_identifier) return error.InvalidNode;
        const raw = self.symbol_ids.items[@backingInt(source)] orelse return error.InvalidSymbol;
        const id: SymbolId = @fromBackingInt(@intCast(raw));
        if (!self.validSymbol(id)) return error.InvalidSymbol;
        const symbol = self.symbols.items[raw];
        if (symbol.scope_id != scope or symbol.origin_scope != scope or symbol.kind != .variable_const or
            !symbol.decl_flags.is_default_export or !symbol.decl_flags.is_exported or
            symbol.declaration_span.start != original.span.start or symbol.declaration_span.end != original.span.end or
            !std.mem.eql(u8, symbol.synthetic_name, "_default") or symbol.reference_count != 0 or
            !self.validTextSpan(output.data.string_ref)) return error.InvalidSymbol;
        const name = self.ast.getText(output.data.string_ref);
        if (name.len == 0) return error.InvalidNode;
        const map = &self.scope_maps.items[scope.toIndex()];
        if (map.get(name)) |existing| if (existing != raw) return error.DuplicateBinding;
        for (self.references.items) |reference| {
            if (reference.symbol_id == id and !reference.flags.declare) return error.InvalidSymbol;
        }
        const stable = try self.allocator.dupe(u8, name);
        try map.put(self.allocator, stable, raw);
        if (!std.mem.eql(u8, name, "_default") and map.get("_default") == @as(?usize, raw)) _ = map.remove("_default");
        self.symbols.items[raw].synthetic_name = stable;
        try self.attachExistingBinding(binding, id);
        try self.ensureDeclarationAtNode(id, scope, binding);
    }

    /// Preserve declaration evidence when a transform materializes an AST
    /// binding for a symbol that already exists (for example an export facade).
    /// The legacy declaration row stays node-less for stmt-info consumers, and
    /// the optional exact anchor records the AST binding separately.
    pub fn ensureDeclaration(self: *SemanticEditor, symbol: SymbolId, scope: ScopeId) Error!void {
        return self.ensureDeclarationAtNode(symbol, scope, self.bindingNodeForSymbol(symbol) orelse .none);
    }

    fn bindingNodeForSymbol(self: *const SemanticEditor, symbol: SymbolId) ?NodeIndex {
        for (self.symbol_ids.items, 0..) |maybe_id, raw| {
            if (maybe_id != @backingInt(symbol) or raw >= self.ast.nodes.items.len) continue;
            if (self.ast.nodes.items[raw].tag == .binding_identifier) return @fromBackingInt(@intCast(raw));
        }
        return null;
    }

    pub fn ensureDeclarationAtNode(
        self: *SemanticEditor,
        symbol: SymbolId,
        scope: ScopeId,
        declaration_node_index: NodeIndex,
    ) Error!void {
        if (!self.validSymbol(symbol) or !self.validScope(scope)) return error.InvalidScope;
        if (self.symbols.items[@backingInt(symbol)].scope_id != scope) return error.InvalidScope;
        for (self.references.items) |*reference| {
            if (reference.symbol_id == symbol and reference.flags.declare) {
                if (reference.declaration_node_index.isNone() and !declaration_node_index.isNone())
                    reference.declaration_node_index = declaration_node_index;
                return;
            }
        }
        try self.references.append(self.allocator, .{
            .node_index = .none,
            .declaration_node_index = declaration_node_index,
            .scope_id = scope,
            .symbol_id = symbol,
            .stmt_idx = Reference.NO_STMT,
            .scope_stmt_idx = Reference.NO_STMT,
            .flags = .{ .declare = true },
        });
    }

    /// 서브트리를 다른 문장이나 스코프로 옮긴 경우 참조의 소유권을 수정한다.
    pub fn moveReference(self: *SemanticEditor, node: NodeIndex, scope: ScopeId, stmt_idx: u32, scope_stmt_idx: u32) Error!void {
        if (!self.validScope(scope)) return error.InvalidScope;
        try self.ensureReferenceIndex();
        const i = self.reference_index.get(@backingInt(node)) orelse return error.ReferenceNotFound;
        const ref = &self.references.items[i];
        if (!self.visibleFrom(ref.symbol_id, scope)) return error.InvalidScope;
        ref.scope_id = scope;
        ref.stmt_idx = stmt_idx;
        ref.scope_stmt_idx = scope_stmt_idx;
    }

    /// 제거된 참조의 사용 횟수도 되돌린다. 다른 참조의 순서는 유지한다.
    pub fn removeReference(self: *SemanticEditor, node: NodeIndex) Error!void {
        try self.ensureReferenceIndex();
        const key = @backingInt(node);
        const i = self.reference_index.get(key) orelse return error.ReferenceNotFound;
        const ref = self.references.items[i];
        if (!self.validSymbol(ref.symbol_id)) return error.InvalidSymbol;
        self.removeCounts(ref.symbol_id, ref.flags);
        _ = self.references.orderedRemove(i);
        self.declaration_rows.clear();
        _ = self.reference_index.remove(key);
        for (self.references.items[i..], i..) |moved, new_i| {
            if (!moved.node_index.isNone()) {
                if (self.reference_index.getPtr(@backingInt(moved.node_index))) |indexed| indexed.* = @intCast(new_i);
            }
        }
        if (key < self.symbol_ids.items.len) self.symbol_ids.items[key] = null;
    }

    /// Remove several references while preserving the order of the survivors.
    /// Compacting once avoids shifting and reindexing the full tail for every
    /// removed reference. The editor allocator is the module arena, so the
    /// selection bitset is released with the semantic snapshot.
    pub fn removeReferences(self: *SemanticEditor, nodes: []const NodeIndex) Error!void {
        if (nodes.len == 0) return;
        try self.ensureReferenceIndex();

        var removed = try std.DynamicBitSet.initEmpty(self.allocator, self.references.items.len);
        for (nodes) |node| {
            const key = @backingInt(node);
            const i = self.reference_index.get(key) orelse return error.ReferenceNotFound;
            if (i >= self.references.items.len or removed.isSet(i)) return error.ReferenceNotFound;
            const ref = self.references.items[i];
            if (!self.validSymbol(ref.symbol_id)) return error.InvalidSymbol;
            removed.set(i);
        }

        var write: usize = 0;
        for (self.references.items, 0..) |ref, read| {
            if (removed.isSet(read)) {
                self.removeCounts(ref.symbol_id, ref.flags);
                if (!ref.node_index.isNone()) {
                    const key = @backingInt(ref.node_index);
                    _ = self.reference_index.remove(key);
                    if (key < self.symbol_ids.items.len) self.symbol_ids.items[key] = null;
                }
                continue;
            }

            if (write != read) {
                self.references.items[write] = ref;
                if (!ref.node_index.isNone()) {
                    if (self.reference_index.getPtr(@backingInt(ref.node_index))) |indexed| {
                        indexed.* = @intCast(write);
                    }
                }
            }
            write += 1;
        }
        self.references.shrinkRetainingCapacity(write);
        self.declaration_rows.clear();
    }

    /// Discard declaration rows anchored at one exact, removed binding node.
    /// Other declarations and reads/writes of this same SymbolId remain live.
    /// Declaration rows use node_index=.none, so removeReference cannot select
    /// them by their binding anchor.
    /// Move only the exact source declaration anchor selected by its producer.
    /// A copied first binding must not absorb the other declarations of a
    /// merged enum. Validate every matching row before any mutation.
    pub fn reanchorDeclarationFromNode(self: *SemanticEditor, owner: *const Ast, source: NodeIndex, output: NodeIndex, expected: SymbolId) Error!usize {
        if (owner != self.ast) return error.InvalidNode;
        if (!self.validSymbol(expected)) return error.InvalidSymbol;
        if (source.isNone() or output.isNone() or @backingInt(source) >= self.ast.nodes.items.len or
            @backingInt(output) >= self.ast.nodes.items.len or self.ast.getNode(source).tag != .binding_identifier or
            self.ast.getNode(output).tag != .binding_identifier) return error.InvalidNode;
        const input_raw = @backingInt(source);
        const output_raw = @backingInt(output);
        if (input_raw >= self.symbol_ids.items.len or output_raw >= self.symbol_ids.items.len or
            self.symbol_ids.items[input_raw] != @backingInt(expected) or self.symbol_ids.items[output_raw] != @backingInt(expected)) return error.InvalidSymbol;
        var matches: usize = 0;
        for (self.references.items) |reference| {
            if (!reference.flags.declare or reference.declaration_node_index != source) continue;
            if (reference.symbol_id != expected) return error.InvalidSymbol;
            matches += 1;
        }
        if (matches == 0) return error.ReferenceNotFound;
        // Distinct statement records may legitimately share one canonical
        // source-var anchor. Preserve them all, but reject an exact duplicate
        // tuple (including a collision with the proposed output anchor).
        for (self.references.items, 0..) |reference, index| {
            if (!reference.flags.declare or reference.declaration_node_index != source) continue;
            var moved = reference;
            moved.declaration_node_index = output;
            for (self.references.items[0..index]) |earlier| {
                var other = earlier;
                if (other.flags.declare and other.declaration_node_index == source) other.declaration_node_index = output;
                if (std.meta.eql(moved, other)) return error.DuplicateBinding;
            }
            for (self.references.items[index + 1 ..]) |later| {
                if (later.flags.declare and later.declaration_node_index == output and std.meta.eql(moved, later)) return error.DuplicateBinding;
            }
        }
        for (self.references.items) |*reference| {
            if (reference.flags.declare and reference.declaration_node_index == source)
                reference.declaration_node_index = output;
        }
        return matches;
    }

    /// Candidate-only import storage handoff. The caller proves the module
    /// owner/backing and installs the prefix AST plus coordinates atomically.
    /// This primitive neither publishes a complete holder nor changes uses.
    pub const KnownNamespaceDeclarationMove = struct {
        ast: *const Ast,
        root: NodeIndex,
        root_scope: ScopeId,
        symbol: SymbolId,
        source_specifier: NodeIndex,
        source_declaration: NodeIndex,
        declaration_row: usize,
        expected_source_flags: symbol_mod.DeclFlags,
        output_binding: NodeIndex,
        output_declarator: NodeIndex,
        output_statement: NodeIndex,
    };

    pub fn moveKnownNamespaceImportToConst(self: *SemanticEditor, input: KnownNamespaceDeclarationMove) Error!void {
        if (input.ast != self.ast) return error.InvalidNode;
        const nodes = [_]NodeIndex{ input.root, input.source_specifier, input.source_declaration, input.output_binding, input.output_declarator, input.output_statement };
        for (nodes) |node| if (node.isNone() or @backingInt(node) >= self.ast.nodes.items.len) return error.InvalidNode;
        if (!self.validSymbol(input.symbol)) return error.InvalidSymbol;
        if (!self.validScope(input.root_scope)) return error.InvalidScope;
        const root = self.ast.getNode(input.root);
        const root_scope = self.scopes.items[input.root_scope.toIndex()];
        if (root.tag != .program or root_scope.kind != .module or !root_scope.parent.isNone() or
            self.scope_owner_map.get(@backingInt(input.root)) != @as(?u32, @backingInt(input.root_scope))) return error.InvalidScope;
        const symbol = self.symbols.items[@backingInt(input.symbol)];
        const namespace_flags: symbol_mod.DeclFlags = .{ .is_import = true, .is_namespace_import = true };
        if (symbol.kind != .import_binding or symbol.synthetic_kind != null or
            input.expected_source_flags.toInt() != namespace_flags.toInt() or
            symbol.decl_flags.toInt() != input.expected_source_flags.toInt() or
            symbol.scope_id != input.root_scope or symbol.origin_scope != input.root_scope or
            symbol.synthetic_name.len != 0 or symbol.output_name_hint.len != 0 or symbol.synthetic_owner_id != null)
            return error.InvalidSymbol;
        // Keep the source span and its borrowed scope-map key unchanged.
        if (!self.validTextSpan(symbol.name) or symbol.name.start & Ast.STRING_TABLE_BIT != 0) return error.InvalidSymbol;
        const name = self.ast.getText(symbol.name);
        if (name.len == 0 or (!std.ascii.isAlphabetic(name[0]) and name[0] != '_' and name[0] != '$')) return error.InvalidSymbol;
        for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '$') return error.InvalidSymbol;
        if (self.scope_maps.items[input.root_scope.toIndex()].get(name) != @as(?usize, @backingInt(input.symbol))) return error.InvalidSymbol;
        const source_raw = @backingInt(input.source_specifier);
        const output_raw = @backingInt(input.output_binding);
        if (input.source_specifier == input.output_binding or source_raw >= self.symbol_ids.items.len or
            self.symbol_ids.items[source_raw] != @as(?u32, @backingInt(input.symbol)) or
            (output_raw < self.symbol_ids.items.len and self.symbol_ids.items[output_raw] != null)) return error.InvalidSymbol;
        const source = self.ast.getNode(input.source_declaration);
        if (self.ast.getNode(input.source_specifier).tag != .import_namespace_specifier or source.tag != .import_declaration or
            !self.ast.hasExtra(source.data.extra, 5)) return error.InvalidNode;
        const extra = self.ast.extra_data.items;
        const spec_start = extra[source.data.extra];
        if (extra[source.data.extra + 1] != 1 or spec_start >= extra.len or extra[spec_start] != source_raw or
            extra[source.data.extra + 3] != 0 or extra[source.data.extra + 5] != 0) return error.InvalidNode;
        if (root.data.list.start > extra.len or root.data.list.len > extra.len - root.data.list.start) return error.InvalidNode;
        var source_count: usize = 0;
        for (extra[root.data.list.start..][0..root.data.list.len]) |raw| {
            if (raw >= self.ast.nodes.items.len or raw == @backingInt(input.output_statement)) return error.InvalidNode;
            if (raw == @backingInt(input.source_declaration)) source_count += 1;
        }
        if (source_count != 1) return error.InvalidNode;
        const binding = self.ast.getNode(input.output_binding);
        const declarator = self.ast.getNode(input.output_declarator);
        const statement = self.ast.getNode(input.output_statement);
        if (binding.tag != .binding_identifier or !std.meta.eql(binding.data.string_ref, symbol.name) or
            declarator.tag != .variable_declarator or !self.ast.hasExtra(declarator.data.extra, 2) or
            statement.tag != .variable_declaration or !self.ast.hasExtra(statement.data.extra, 2)) return error.InvalidNode;
        if (extra[declarator.data.extra] != output_raw or extra[declarator.data.extra + 1] != @backingInt(NodeIndex.none) or
            extra[declarator.data.extra + 2] == @backingInt(NodeIndex.none) or extra[declarator.data.extra + 2] >= self.ast.nodes.items.len or
            extra[statement.data.extra] != @backingInt(ast_mod.VariableDeclarationKind.@"const") or extra[statement.data.extra + 2] != 1) return error.InvalidNode;
        const declarations = extra[statement.data.extra + 1];
        if (declarations >= extra.len or extra[declarations] != @backingInt(input.output_declarator)) return error.InvalidNode;
        if (input.declaration_row >= self.references.items.len) return error.ReferenceNotFound;
        var count: usize = 0;
        for (self.references.items, 0..) |reference, index| {
            if (!reference.flags.declare) continue;
            if (reference.declaration_node_index == input.output_binding) return error.InvalidSymbol;
            if (reference.symbol_id != input.symbol and reference.declaration_node_index != input.source_specifier) continue;
            if (reference.symbol_id != input.symbol or index != input.declaration_row or reference.declaration_node_index != input.source_specifier or
                reference.scope_id != input.root_scope or !reference.node_index.isNone() or
                !std.meta.eql(reference.flags, ReferenceFlags{ .declare = true })) return error.InvalidSymbol;
            count += 1;
        }
        if (count != 1) return error.ReferenceNotFound;
        // No fallible operation follows this reservation. A failed call leaves
        // all logical editor state, source metadata, and AST untouched.
        try self.symbol_ids.ensureTotalCapacity(self.allocator, @as(usize, output_raw) + 1);
        while (self.symbol_ids.items.len <= output_raw) self.symbol_ids.appendAssumeCapacity(null);
        self.symbol_ids.items[output_raw] = @backingInt(input.symbol);
        self.symbols.items[@backingInt(input.symbol)].kind = .variable_const;
        self.symbols.items[@backingInt(input.symbol)].decl_flags = SymbolKind.variable_const.declFlags();
        self.references.items[input.declaration_row].declaration_node_index = input.output_binding;
    }

    /// `removeDeclarationAtNode` for every declaration that the program no longer contains, with
    /// one pass over the references instead of two for each of them. The name that a class has inside
    /// of itself has no node, it goes with the class.
    pub fn removeUnreachableDeclarations(self: *SemanticEditor, reachable: *const @import("../parser/ast_walk.zig").NodeMap(void), class_self: ?*std.AutoHashMapUnmanaged(u32, u32)) Error!void {
        var gone: @import("../parser/ast_walk.zig").NodeMap(SymbolId) = .empty;
        defer gone.deinit(self.allocator);
        var gone_classes: std.AutoHashMapUnmanaged(SymbolId, void) = .empty;
        defer gone_classes.deinit(self.allocator);
        for (self.references.items) |row| {
            if (!row.flags.declare) continue;
            if (row.declaration_node_index.isNone()) {
                if (self.isClassSelfName(row.symbol_id)) try gone_classes.put(self.allocator, row.symbol_id, {});
                continue;
            }
            const raw = @backingInt(row.declaration_node_index);
            if (reachable.contains(raw)) continue;
            if (!self.validSymbol(row.symbol_id)) return error.InvalidSymbol;
            if (raw >= self.ast.nodes.items.len or self.ast.getNode(row.declaration_node_index).tag != .binding_identifier) return error.InvalidNode;
            if (raw >= self.symbol_ids.items.len or self.symbol_ids.items[raw] != @backingInt(row.symbol_id)) return error.InvalidSymbol;
            try gone.ensureNodes(self.allocator, self.ast.nodes.items.len);
            const entry = try gone.getOrPut(self.allocator, raw);
            if (entry.found_existing) return if (entry.value_ptr.* == row.symbol_id) error.DuplicateBinding else error.InvalidSymbol;
            entry.value_ptr.* = row.symbol_id;
        }
        if (gone_classes.count() != 0) {
            var class_scopes = try std.DynamicBitSet.initEmpty(self.allocator, self.scopes.items.len);
            defer class_scopes.deinit();
            var owners = self.scope_owner_map.iterator();
            while (owners.next()) |entry| if (reachable.contains(entry.key_ptr.*) and entry.value_ptr.* < self.scopes.items.len) class_scopes.set(entry.value_ptr.*);
            var kept = gone_classes.count();
            for (self.references.items) |row| {
                if (kept == 0) break;
                if (row.flags.declare and row.declaration_node_index.isNone() and gone_classes.contains(row.symbol_id) and
                    class_scopes.isSet(self.symbols.items[@backingInt(row.symbol_id)].scope_id.toIndex()))
                {
                    _ = gone_classes.remove(row.symbol_id);
                    kept -= 1;
                }
            }
        }
        if (gone.count() == 0 and gone_classes.count() == 0) return;
        var write: usize = 0;
        for (self.references.items) |row| {
            if (row.flags.declare and if (row.declaration_node_index.isNone()) gone_classes.contains(row.symbol_id) else gone.contains(@backingInt(row.declaration_node_index))) {
                self.removeCounts(row.symbol_id, row.flags);
                continue;
            }
            self.references.items[write] = row;
            write += 1;
        }
        self.references.shrinkRetainingCapacity(write);
        self.reference_index.clearRetainingCapacity();
        self.reference_index_built = false;
        self.declaration_rows.clear();
        if (class_self) |map| try self.forgetClasses(reachable, map);
    }

    /// Takes the classes out of `map` that are gone together with their name.
    fn forgetClasses(self: *const SemanticEditor, reachable: *const @import("../parser/ast_walk.zig").NodeMap(void), map: *std.AutoHashMapUnmanaged(u32, u32)) Error!void {
        var owners: std.AutoHashMapUnmanaged(SymbolId, u32) = .empty;
        defer owners.deinit(self.allocator);
        var entries = map.iterator();
        while (entries.next()) |entry| if (!reachable.contains(entry.key_ptr.*)) try owners.put(self.allocator, @fromBackingInt(entry.value_ptr.*), entry.key_ptr.*);
        if (owners.count() == 0) return;
        // A lowered class is another node, and its name is still declared.
        for (self.references.items) |row| if (row.flags.declare) {
            _ = owners.remove(row.symbol_id);
        };
        var gone = owners.valueIterator();
        while (gone.next()) |owner| _ = map.remove(owner.*);
    }

    fn isClassSelfName(self: *const SemanticEditor, id: SymbolId) bool {
        if (!self.validSymbol(id)) return false;
        const symbol = self.symbols.items[@backingInt(id)];
        return symbol.kind == .class_decl and self.validScope(symbol.scope_id) and self.scopes.items[symbol.scope_id.toIndex()].kind == .class_body;
    }

    pub fn removeDeclarationAtNode(self: *SemanticEditor, binding: NodeIndex, expected: SymbolId) Error!usize {
        if (!self.validSymbol(expected)) return error.InvalidSymbol;
        if (binding.isNone() or @backingInt(binding) >= self.ast.nodes.items.len or
            self.ast.getNode(binding).tag != .binding_identifier) return error.InvalidNode;
        const raw = @backingInt(binding);
        if (raw >= self.symbol_ids.items.len or self.symbol_ids.items[raw] != @backingInt(expected)) return error.InvalidSymbol;
        // Validate the complete selection before changing the graph.
        var matches: usize = 0;
        for (self.references.items) |reference| {
            if (!reference.flags.declare or reference.declaration_node_index != binding) continue;
            if (reference.symbol_id != expected) return error.InvalidSymbol;
            matches += 1;
        }
        if (matches == 0) return error.ReferenceNotFound;
        if (matches != 1) return error.DuplicateBinding;
        var write: usize = 0;
        var removed: usize = 0;
        for (self.references.items) |reference| {
            if (reference.flags.declare and reference.declaration_node_index == binding) {
                self.removeCounts(reference.symbol_id, reference.flags);
                removed += 1;
                continue;
            }
            self.references.items[write] = reference;
            write += 1;
        }
        self.references.shrinkRetainingCapacity(write);
        self.reference_index.clearRetainingCapacity();
        self.reference_index_built = false;
        self.declaration_rows.clear();
        // This operation removes only the declaration row. The producer owns
        // detaching its discarded AST binding, and any runtime mapping survives.
        return removed;
    }

    /// Retire a complete unreachable source function while preserving every
    /// SymbolId/ScopeId slot. The AST producer must already have detached the
    /// whole expression/declaration; reachability and ownership are recomputed
    /// here rather than accepted from a caller-provided removed-node bitmap.
    /// All validation/allocation precedes the first edit. Dead scope records
    /// and orphan symbol rows keep their original provenance, never a fake
    /// parent or a replacement scope zero.
    pub fn captureFunctionRetirementSources(self: *const SemanticEditor, functions: []const KnownUnreachableFunction) Error!*const SourceOwnedFunction {
        const source = try self.allocator.create(Ast);
        source.* = try self.ast.cloneForTransformer(self.allocator);
        // Snapshot bytes, rather than assuming equality from a borrowed pointer.
        source.source = try self.allocator.dupe(u8, self.ast.source);
        const graph = try self.allocator.create(SemanticEditor);
        graph.* = try SemanticEditor.init(self.allocator, source, self.symbols.items, self.scopes.items, self.scope_maps.items, self.scope_owner_map, self.references.items, self.symbol_ids.items, self.helper_scope_map);
        try graph.importScopeHistory(self.scopeHistoryView());
        try graph.importSourceOwnedRetirements(self.source_owned_retirements);
        graph.node_scope_provenance = try self.node_scope_provenance.clone(self.allocator);
        return self.borrowFunctionRetirementSources(self.allocator, functions, graph);
    }

    /// `before` is the graph that this editor was made from, with its tree. The caller leaves
    /// both as they are until the plan is used.
    pub fn borrowFunctionRetirementSources(self: *const SemanticEditor, allocator: std.mem.Allocator, functions: []const KnownUnreachableFunction, before: *const SemanticEditor) Error!*const SourceOwnedFunction {
        const plan = try self.prepareFunctionRetirementCandidates(allocator, functions, before);
        var subtree: std.ArrayList(u32) = .empty;
        var visited = try std.DynamicBitSet.initEmpty(allocator, before.ast.nodes.items.len);
        defer visited.deinit();
        for (functions) |known|
            try @import("../parser/ast_walk.zig").appendReachable(allocator, before.ast, known.owner, &visited, &subtree);
        plan.subtree = try subtree.toOwnedSlice(allocator);
        return plan;
    }

    /// Validate all candidates against the unmodified input. A producer
    /// selecting a subset after folding only needs the descendants of that
    /// subset. retireSelectedSourceOwnedFunctions computes those from before.
    pub fn borrowFunctionRetirementCandidates(self: *const SemanticEditor, allocator: std.mem.Allocator, functions: []const KnownUnreachableFunction, before: *const SemanticEditor) Error!*const SourceOwnedFunction {
        return self.prepareFunctionRetirementCandidates(allocator, functions, before);
    }

    fn prepareFunctionRetirementCandidates(self: *const SemanticEditor, allocator: std.mem.Allocator, functions: []const KnownUnreachableFunction, before: *const SemanticEditor) Error!*SourceOwnedFunction {
        if (functions.len == 0) return error.InvalidNode;
        var owners = try std.DynamicBitSet.initEmpty(allocator, before.ast.nodes.items.len);
        defer owners.deinit();
        for (functions) |known| {
            if (known.owner.isNone() or @backingInt(known.owner) >= before.ast.nodes.items.len or
                known.scope.isNone() or known.scope.toIndex() >= self.scopes.items.len or
                self.scope_owner_map.get(@backingInt(known.owner)) != @backingInt(known.scope)) return error.InvalidScope;
            if (owners.isSet(@backingInt(known.owner))) return error.InvalidNode;
            owners.set(@backingInt(known.owner));
            const node = before.ast.getNode(known.owner);
            if (node.tag != .function_declaration and node.tag != .function_expression and node.tag != .arrow_function_expression) return error.InvalidNode;
            const slot: u32 = if (node.tag == .arrow_function_expression) 0 else ast_mod.FunctionExtra.params;
            if (!before.ast.hasExtra(node.data.extra, slot + 1) or
                before.ast.readExtraNode(node.data.extra, slot) != known.params or before.ast.readExtraNode(node.data.extra, slot + 1) != known.body or
                self.scope_owner_map.get(@backingInt(known.body)) != (if (known.body_scope.isNone()) @as(?u32, null) else @backingInt(known.body_scope))) return error.InvalidNode;
        }
        const plan = try allocator.create(SourceOwnedFunction);
        plan.* = .{
            .domain = self.ast,
            .source_backing = self.ast.source,
            .source = before.ast,
            .graph = before,
            .functions = try allocator.dupe(KnownUnreachableFunction, functions),
            .subtree = &.{},
        };
        return plan;
    }

    pub fn retireSelectedSourceOwnedFunctions(self: *SemanticEditor, source: *const SourceOwnedFunction, selected_owners: []const NodeIndex, receipt: @import("function_retirement_receipt.zig").ApplicationReceipt) Error!bool {
        if (selected_owners.len == 0 or source.domain != self.ast or receipt.domain != source.domain) return false;
        // Folding adds nodes of its own, which name nothing.
        if (self.symbol_ids.items.len < self.ast.nodes.items.len)
            try self.symbol_ids.appendNTimes(self.allocator, null, self.ast.nodes.items.len - self.symbol_ids.items.len);
        var selected: std.ArrayList(KnownUnreachableFunction) = .empty;
        var union_nodes: std.ArrayList(u32) = .empty;
        var membership = try std.DynamicBitSet.initEmpty(self.allocator, source.source.nodes.items.len);
        var walker = try @import("../parser/ast_walk.zig").SubtreeWalker.init(self.allocator, source.source);
        defer walker.deinit();
        for (selected_owners) |owner| {
            var found: ?KnownUnreachableFunction = null;
            for (source.functions) |known| if (known.owner == owner) {
                if (found != null) return false;
                found = known;
            };
            const known = found orelse return false;
            const nodes = try walker.walk(known.owner);
            for (nodes) |raw| {
                if (membership.isSet(raw)) return false;
                membership.set(raw);
                try union_nodes.append(self.allocator, raw);
            }
            try selected.append(self.allocator, known);
        }
        var plan = source.*;
        plan.functions = selected.items;
        plan.subtree = union_nodes.items;
        return self.retireSourceOwnedFunction(&plan, receipt);
    }

    /// Consume only after the domain-bound journal has applied references and
    /// owners, and before it retires any generic declaration anchors.
    pub fn retireSourceOwnedFunction(self: *SemanticEditor, plan: *const SourceOwnedFunction, receipt: @import("function_retirement_receipt.zig").ApplicationReceipt) Error!bool {
        if (plan.subtree.len == 0 or self.ast != plan.domain or receipt.domain != plan.domain or
            self.ast.source.ptr != plan.source_backing.ptr or self.ast.source.len != plan.source_backing.len or
            !std.mem.eql(u8, self.ast.source, plan.source.source) or
            self.symbols.items.len != plan.graph.symbols.items.len or self.scopes.items.len != plan.graph.scopes.items.len or
            self.scope_maps.items.len != plan.graph.scope_maps.items.len or self.symbol_ids.items.len != self.ast.nodes.items.len) return false;
        const walk = @import("../parser/ast_walk.zig");
        const live_nodes = try walk.collectReachableNodeIndices(self.allocator, self.ast);
        var live = try std.DynamicBitSet.initEmpty(self.allocator, self.ast.nodes.items.len);
        for (live_nodes) |raw| live.set(raw);
        var lineage = try std.DynamicBitSet.initEmpty(self.allocator, self.ast.nodes.items.len);
        for (plan.subtree) |raw| {
            if (raw >= lineage.capacity() or live.isSet(raw)) return false;
            lineage.set(raw);
        }
        const payloads = try self.allocator.alloc(ast_mod.Node, self.ast.nodes.items.len);
        if (plan.source.nodes.items.len > payloads.len) return false;
        @memcpy(payloads[0..plan.source.nodes.items.len], plan.source.nodes.items);
        // Nodes that a fold has added. The first copy tells what they were.
        var added = try std.DynamicBitSet.initEmpty(self.allocator, payloads.len);
        added.setRangeValue(.{ .start = plan.source.nodes.items.len, .end = payloads.len }, true);
        var copied_references: std.AutoHashMapUnmanaged(u32, Reference) = .empty;
        var copied_owners = try plan.graph.scope_owner_map.clone(self.allocator);
        // A module has tens of thousands of references, so nothing below looks through all of them for each.
        var removals: std.AutoHashMapUnmanaged(Reference, u32) = .empty;
        var removed_reads: std.AutoHashMapUnmanaged(RemovedRead, void) = .empty;
        for (receipt.reference_changes) |change| if (change.after == null) if (change.before) |before| {
            (try removals.getOrPutValue(self.allocator, before, 0)).value_ptr.* += 1;
            try removed_reads.put(self.allocator, .of(before), {});
        };
        var elided: ElidedScopes = .{};
        for (receipt.owner_changes, 0..) |change, order| if (change.effect == .empty_arrow_elide) {
            const entry = try elided.steps.getOrPut(self.allocator, change.scope);
            if (entry.found_existing) return false;
            entry.value_ptr.* = .{ .parent = change.parent orelse return false, .order = order };
        };
        for (plan.graph.references.items) |row| {
            if (row.flags.declare or row.node_index.isNone()) continue;
            const entry = try copied_references.getOrPut(self.allocator, @backingInt(row.node_index));
            if (entry.found_existing) return false;
            entry.value_ptr.* = row;
        }
        for (receipt.materialized_reads) |materialized| {
            if (materialized.node.isNone()) return false;
            const raw = @backingInt(materialized.node);
            if (raw >= payloads.len or raw >= plan.graph.symbol_ids.items.len or
                !sameRetirementNodePayload(payloads[raw], materialized.before_node) or
                materialized.before_node.tag != .identifier_reference or
                plan.graph.symbol_ids.items[raw] != @as(?u32, materialized.before_symbol_id) or
                @backingInt(materialized.before_reference.symbol_id) != materialized.before_symbol_id or
                materialized.before_reference.node_index != materialized.node or
                !std.meta.eql(materialized.before_reference.flags, @as(ReferenceFlags, .{ .read = true })) or
                !std.meta.eql(copied_references.get(raw), @as(?Reference, materialized.before_reference))) return false;
            switch (materialized.after_node.tag) {
                .numeric_literal, .string_literal, .boolean_literal, .null_literal, .bigint_literal => {},
                else => return false,
            }
            if (removals.get(materialized.before_reference) != 1) return false;
            payloads[raw] = materialized.after_node;
            _ = copied_references.remove(raw);
        }
        for (receipt.copies) |copy| {
            if (copy.source.isNone() or copy.target.isNone()) return false;
            const from = @backingInt(copy.source);
            const to = @backingInt(copy.target);
            if (from >= lineage.capacity() or to >= lineage.capacity() or from >= payloads.len or to >= payloads.len or
                copy.source_reachable != live.isSet(from) or copy.target_reachable != live.isSet(to)) return false;
            // A constant that took the place of its name, whose read is gone.
            if (isName(payloads[from]) and isLiteral(copy.source_node)) if (copied_references.get(from)) |row| if (removed_reads.contains(.of(row))) {
                payloads[from] = copy.source_node;
                _ = copied_references.remove(from);
            };
            // A fold may have edited either before. References and owners are compared below.
            for ([_]usize{ from, to }, [_]ast_mod.Node{ copy.source_node, copy.target_node }) |raw, node| if (added.isSet(raw) or (!isName(payloads[raw]) and !isName(node))) {
                added.unset(raw);
                payloads[raw] = node;
            };
            if (!sameRetirementNodePayload(payloads[from], copy.source_node) or !sameRetirementNodePayload(payloads[to], copy.target_node) or
                copied_owners.get(from) != (if (copy.source_owner) |scope| @as(?u32, @backingInt(scope)) else null)) return false;
            var source_reference = copied_references.get(from);
            if (source_reference) |*row| {
                // Empty-arrow scope elision is a separate exact producer. It
                // may already have updated the journal's source row.
                if (copy.source_reference) |actual| {
                    var order: usize = 0;
                    while (actual.scope_id != row.scope_id and elided.leave(&row.scope_id, &order)) {}
                }
            }
            if (!std.meta.eql(source_reference, copy.source_reference)) return false;
            if (source_reference) |row| {
                var next = row;
                if (copied_references.get(to)) |previous| {
                    next.scope_id = previous.scope_id;
                    next.stmt_idx = previous.stmt_idx;
                    next.scope_stmt_idx = previous.scope_stmt_idx;
                }
                next.node_index = copy.target;
                try copied_references.put(self.allocator, to, next);
            } else _ = copied_references.remove(to);
            if (copy.source_owner) |scope| {
                if (copied_owners.get(to)) |previous| if (previous != @backingInt(scope)) return false;
                try copied_owners.put(self.allocator, to, @backingInt(scope));
            } else _ = copied_owners.remove(to);
            payloads[to] = copy.source_node;
            // Keep original source membership even after an overwrite. This
            // intentionally rejects ambiguous reuse instead of repairing it.
            if (lineage.isSet(from)) lineage.set(to);
        }
        for (receipt.copies) |copy| {
            const raw = @backingInt(copy.target);
            const now = self.ast.getNode(copy.target);
            if (!isName(payloads[raw]) and !isName(now)) continue;
            if (isLiteral(now)) if (copied_references.get(raw)) |row| if (removed_reads.contains(.of(row))) continue;
            if (!sameRetirementNodePayload(payloads[raw], now)) return false;
        }
        // The receipt cannot authorize an arbitrary new SID, access mode, or
        // lexical use scope merely because its after row matches the editor.
        const root = self.ast.transformed_root orelse @as(NodeIndex, @fromBackingInt(@as(u32, @intCast(self.ast.nodes.items.len - 1))));
        const positions = @import("statement_coordinates.zig").collect(self.allocator, self.ast, root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        for (self.references.items) |row| {
            if (row.flags.declare) continue;
            if (row.node_index.isNone()) return false;
            const raw = @backingInt(row.node_index);
            var original = copied_references.get(raw) orelse return false;
            var order: usize = 0;
            while (elided.leave(&original.scope_id, &order)) {}
            if (row.symbol_id != original.symbol_id or row.scope_id != original.scope_id or !std.meta.eql(row.flags, original.flags) or
                raw >= positions.len or positions[raw] == null or row.stmt_idx != positions[raw].?.stmt_idx or row.scope_stmt_idx != positions[raw].?.scope_stmt_idx) return false;
        }
        for (live_nodes) |raw| if (lineage.isSet(raw)) return false;
        // Replay actual row deltas into scratch storage, not into the editor.
        var expected = try SemanticEditor.init(self.allocator, self.ast, plan.graph.symbols.items, plan.graph.scopes.items, plan.graph.scope_maps.items, plan.graph.scope_owner_map, plan.graph.references.items, plan.graph.symbol_ids.items, plan.graph.helper_scope_map);
        try expected.importScopeHistory(plan.graph.scopeHistoryView());
        try expected.importSourceOwnedRetirements(plan.graph.source_owned_retirements);
        expected.node_scope_provenance = try plan.graph.node_scope_provenance.clone(self.allocator);
        try expected.symbol_ids.resize(self.allocator, self.symbol_ids.items.len);
        @memset(expected.symbol_ids.items[plan.graph.symbol_ids.items.len..], null);
        var expected_rows: std.AutoHashMapUnmanaged(Reference, u32) = .empty;
        try expected_rows.ensureTotalCapacity(self.allocator, @intCast(plan.graph.references.items.len));
        for (plan.graph.references.items) |row| (try expected_rows.getOrPutValue(self.allocator, row, 0)).value_ptr.* += 1;
        var expected_count = plan.graph.references.items.len;
        // What the retired source reads or writes.
        var retired_names = try std.DynamicBitSet.initEmpty(self.allocator, self.symbols.items.len);
        for (plan.graph.references.items) |row| {
            if (row.node_index.isNone() or @backingInt(row.node_index) >= lineage.capacity() or !lineage.isSet(@backingInt(row.node_index))) continue;
            if (@backingInt(row.symbol_id) < retired_names.capacity()) retired_names.set(@backingInt(row.symbol_id));
        }
        for (receipt.reference_changes) |change| {
            if (change.before == null and change.after == null) return false;
            if (change.before) |before| {
                if (before.flags.declare) return false;
                const row = expected_rows.fetchRemove(before) orelse return false;
                if (row.value != 1) return false;
                expected_count -= 1;
                expected.removeCounts(before.symbol_id, before.flags);
                if (before.node_index.isNone() or @backingInt(before.node_index) >= expected.symbol_ids.items.len or
                    expected.symbol_ids.items[@backingInt(before.node_index)] != @as(?u32, @backingInt(before.symbol_id))) return false;
                expected.symbol_ids.items[@backingInt(before.node_index)] = null;
            }
            if (change.after) |after| {
                if (after.flags.declare or after.node_index.isNone() or
                    @backingInt(after.node_index) >= self.symbol_ids.items.len or
                    @backingInt(after.symbol_id) >= self.symbols.items.len or
                    self.symbol_ids.items[@backingInt(after.node_index)] != @as(?u32, @backingInt(after.symbol_id))) return false;
                // A copied live read from the retired source must have a
                // recorded copy lineage, never merely the same spelling/SID.
                if (retired_names.isSet(@backingInt(after.symbol_id)) and
                    (change.before == null or change.before.?.node_index != after.node_index)) return false;
                (try expected_rows.getOrPutValue(self.allocator, after, 0)).value_ptr.* += 1;
                expected_count += 1;
                expected.addCounts(after.symbol_id, after.flags);
                const previous = expected.symbol_ids.items[@backingInt(after.node_index)];
                if (previous != null and previous != @as(?u32, @backingInt(after.symbol_id))) return false;
                expected.symbol_ids.items[@backingInt(after.node_index)] = @backingInt(after.symbol_id);
            }
        }
        if (expected_count != self.references.items.len) return false;
        for (self.references.items) |actual| {
            const row = expected_rows.fetchRemove(actual) orelse return false;
            if (row.value != 1) return false;
        }
        for (expected.symbols.items, self.symbols.items) |before, actual| if (!std.meta.eql(before, actual)) return false;
        if (!std.mem.eql(?u32, expected.symbol_ids.items, self.symbol_ids.items)) return false;
        for (receipt.owner_changes) |change| {
            if (change.source_owner.isNone() or change.scope.isNone() or change.scope.toIndex() >= expected.scopes.items.len or
                expected.scope_owner_map.get(@backingInt(change.source_owner)) != @backingInt(change.scope)) return false;
            // A source closure already consumed by an owner-elision producer
            // is a different operation, not a second whole-function retire.
            if (@backingInt(change.source_owner) >= lineage.capacity() or lineage.isSet(@backingInt(change.source_owner))) return false;
            switch (change.effect) {
                .move => {
                    const target = change.target_owner orelse return false;
                    if (target.isNone() or @backingInt(target) >= lineage.capacity() or lineage.isSet(@backingInt(target))) return false;
                    if (expected.scope_owner_map.get(@backingInt(target))) |other| if (other != @backingInt(change.scope)) return false;
                    try expected.scope_owner_map.put(self.allocator, @backingInt(target), @backingInt(change.scope));
                },
                .empty_arrow_elide => {
                    const parent = change.parent orelse return false;
                    if (change.target_owner != null or parent.isNone() or parent.toIndex() >= expected.scopes.items.len or
                        expected.scopes.items[change.scope.toIndex()].parent != parent or
                        expected.scopes.items[change.scope.toIndex()].symbol_count != 0 or
                        expected.scope_maps.items[change.scope.toIndex()].count() != 0) return false;
                    for (expected.scopes.items) |*scope| if (scope.parent == change.scope) {
                        scope.parent = parent;
                    };
                },
            }
            _ = expected.scope_owner_map.remove(@backingInt(change.source_owner));
        }
        if (expected.scope_owner_map.count() != self.scope_owner_map.count()) return false;
        var owners = expected.scope_owner_map.iterator();
        while (owners.next()) |entry| if (self.scope_owner_map.get(entry.key_ptr.*) != entry.value_ptr.*) return false;
        for (expected.scopes.items, self.scopes.items) |before, actual| if (!std.meta.eql(before, actual)) return false;
        for (expected.scope_maps.items, self.scope_maps.items) |before, actual| {
            if (before.count() != actual.count()) return false;
            var entries = before.iterator();
            while (entries.next()) |entry| if (actual.get(entry.key_ptr.*) != entry.value_ptr.*) return false;
        }
        if (expected.helper_scope_map.count() != self.helper_scope_map.count()) return false;
        var helpers = expected.helper_scope_map.iterator();
        while (helpers.next()) |entry| if (self.helper_scope_map.get(entry.key_ptr.*) != entry.value_ptr.*) return false;
        for (receipt.provenance_changes) |change| {
            if (!std.meta.eql(expected.node_scope_provenance.get(change.node), change.before)) return false;
            if (change.after) |after| try expected.node_scope_provenance.put(self.allocator, change.node, after) else _ = expected.node_scope_provenance.remove(change.node);
        }
        if (expected.node_scope_provenance.count() != self.node_scope_provenance.count()) return false;
        var provenance = expected.node_scope_provenance.iterator();
        while (provenance.next()) |entry| if (!std.meta.eql(self.node_scope_provenance.get(entry.key_ptr.*), @as(?@import("node_scope_provenance.zig").Entry, entry.value_ptr.*))) return false;
        // Prepare the whole batch in a separate editor. Even a later closure
        // rejecting or running out of memory leaves the caller untouched.
        var candidate = try SemanticEditor.init(self.allocator, self.ast, self.symbols.items, self.scopes.items, self.scope_maps.items, self.scope_owner_map, self.references.items, self.symbol_ids.items, self.helper_scope_map);
        try candidate.importScopeHistory(self.scopeHistoryView());
        try candidate.importSourceOwnedRetirements(self.source_owned_retirements);
        candidate.node_scope_provenance = try self.node_scope_provenance.clone(self.allocator);
        candidate.scope_reparented = self.scope_reparented;
        for (plan.functions) |known| {
            const subtree = try walk.collectReachableNodeIndicesFrom(self.allocator, plan.source, known.owner);
            if (!try candidate.retireFunctionSourceClosure(known, plan.source, subtree, &live)) return false;
        }
        self.* = candidate;
        return true;
    }

    pub fn retireUnreachableFunctionSubtree(self: *SemanticEditor, known: KnownUnreachableFunction) Error!bool {
        const walk = @import("../parser/ast_walk.zig");
        if (known.owner.isNone() or @backingInt(known.owner) >= self.ast.nodes.items.len) return false;
        const live_nodes = try walk.collectReachableNodeIndices(self.allocator, self.ast);
        defer self.allocator.free(live_nodes);
        var live = try std.DynamicBitSet.initEmpty(self.allocator, self.ast.nodes.items.len);
        defer live.deinit();
        for (live_nodes) |raw| live.set(raw);
        if (live.isSet(@backingInt(known.owner))) return false;
        const subtree = try walk.collectReachableNodeIndicesFrom(self.allocator, self.ast, known.owner);
        defer self.allocator.free(subtree);
        return self.retireFunctionSourceClosure(known, self.ast, subtree, &live);
    }

    fn retireFunctionSourceClosure(self: *SemanticEditor, known: KnownUnreachableFunction, source_ast: *const Ast, subtree: []const u32, live: *const std.DynamicBitSet) Error!bool {
        const owner = known.owner;
        if (self.scopes.items.len != self.scope_maps.items.len) return false;
        if (owner.isNone() or @backingInt(owner) >= source_ast.nodes.items.len) return false;
        const node = source_ast.getNode(owner);
        if (node.tag != .function_expression and node.tag != .function_declaration and node.tag != .arrow_function_expression) return false;
        const parameter_slot: u32 = if (node.tag == .arrow_function_expression) 0 else ast_mod.FunctionExtra.params;
        if (!source_ast.hasExtra(node.data.extra, parameter_slot + 1)) return false;
        const params = source_ast.readExtraNode(node.data.extra, parameter_slot);
        const body = source_ast.readExtraNode(node.data.extra, parameter_slot + 1);
        if (params != known.params or body != known.body) return false;
        if (params.isNone() or body.isNone() or @backingInt(params) >= source_ast.nodes.items.len or @backingInt(body) >= source_ast.nodes.items.len or
            source_ast.getNode(params).tag != .formal_parameters) return false;
        const function_scope = self.scope_owner_map.get(@backingInt(owner)) orelse return false;
        if (function_scope != @backingInt(known.scope)) return false;
        if (function_scope >= self.scopes.items.len or self.scopes.items[function_scope].kind != .function or
            self.scopes.items[function_scope].parent.isNone()) return false;
        const actual_body_scope = self.scope_owner_map.get(@backingInt(body));
        if (known.body_scope.isNone()) {
            // Ordinary parser functions can visit their body directly in the
            // known function scope without a second scope-owner map entry.
            if (actual_body_scope != null) return false;
        } else {
            const raw = known.body_scope.toIndex();
            if (actual_body_scope != raw or raw >= self.scopes.items.len) return false;
            if (raw != function_scope and
                ((self.scopes.items[raw].kind != .block and self.scopes.items[raw].kind != .function) or
                    self.scopes.items[raw].parent != known.scope)) return false;
        }
        var removed = try std.DynamicBitSet.initEmpty(self.allocator, self.ast.nodes.items.len);
        defer removed.deinit();
        for (subtree) |raw| {
            if (raw >= removed.capacity() or live.isSet(raw)) return false;
            removed.set(raw);
        }
        // A named function expression owns a distinct self-name block frame
        // outside its parameter/function frame. Select it only through the
        // actual source name binding and known G.parent relation.
        var source_name: NodeIndex = .none;
        var source_name_symbol: SymbolId = .none;
        if (node.tag != .arrow_function_expression and source_ast.hasExtra(node.data.extra, ast_mod.FunctionExtra.name)) {
            source_name = source_ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name);
            if (!source_name.isNone()) {
                const raw = @backingInt(source_name);
                if (raw >= self.symbol_ids.items.len) return false;
                source_name_symbol = @fromBackingInt(self.symbol_ids.items[raw] orelse return false);
            }
        }
        // Parameters with expressions have a scope of their own around that of the body.
        var outer_scope = function_scope;
        if (self.scope_owner_map.get(@backingInt(params))) |raw| {
            const scope: ScopeId = @fromBackingInt(raw);
            if (!self.validScope(scope) or self.scopes.items[function_scope].parent != scope or self.scopes.items[raw].kind != .function or
                self.scopes.items[raw].parent.isNone()) return false;
            outer_scope = raw;
        }
        var closure_scope = outer_scope;
        if (node.tag == .function_expression and source_ast.hasExtra(node.data.extra, ast_mod.FunctionExtra.name)) {
            const name = source_ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name);
            if (!name.isNone()) {
                const raw = @backingInt(name);
                if (raw >= self.symbol_ids.items.len or raw >= source_ast.nodes.items.len or source_ast.nodes.items[raw].tag != .binding_identifier) return false;
                const sid = self.symbol_ids.items[raw] orelse return false;
                if (sid >= self.symbols.items.len) return false;
                const symbol = self.symbols.items[sid];
                const frame = self.scopes.items[outer_scope].parent;
                if (!self.validScope(frame) or frame.toIndex() == outer_scope or symbol.scope_id != frame or symbol.origin_scope != frame or
                    self.scopes.items[frame.toIndex()].kind != .block or self.scopes.items[frame.toIndex()].parent.isNone() or
                    !self.validScope(self.scopes.items[frame.toIndex()].parent) or self.scopes.items[frame.toIndex()].symbol_count != 1 or
                    self.scope_maps.items[frame.toIndex()].count() != 1 or !std.meta.eql(symbol.name, source_ast.nodes.items[raw].span) or
                    !std.meta.eql(symbol.declaration_span, source_ast.nodes.items[raw].span)) return false;
                switch (symbol.kind) {
                    .function_decl, .generator_decl, .async_function_decl, .async_generator_decl => {},
                    else => return false,
                }
                var entries = self.scope_maps.items[frame.toIndex()].valueIterator();
                if (entries.next().?.* != sid) return false;
                var frame_owners = self.scope_owner_map.valueIterator();
                while (frame_owners.next()) |actual| if (actual.* == frame.toIndex()) return false;
                closure_scope = frame.toIndex();
            }
        }
        var scopes = try std.DynamicBitSet.initEmpty(self.allocator, self.scopes.items.len);
        defer scopes.deinit();
        for (self.scopes.items, 0..) |_, raw| {
            var cursor: ScopeId = @fromBackingInt(@intCast(raw));
            var fuel = self.scopes.items.len + 1;
            while (!cursor.isNone() and fuel > 0) : (fuel -= 1) {
                if (!self.validScope(cursor)) return false;
                if (cursor.toIndex() == closure_scope) scopes.set(raw);
                cursor = self.scopes.items[cursor.toIndex()].parent;
            }
            if (!cursor.isNone()) return false;
            if (scopes.isSet(raw) and self.scopes.items[raw].blocksMangling()) return false;
        }
        var owners = self.scope_owner_map.iterator();
        while (owners.next()) |entry| {
            if (entry.value_ptr.* >= scopes.capacity() or entry.key_ptr.* >= removed.capacity()) return false;
            if (scopes.isSet(entry.value_ptr.*) != removed.isSet(entry.key_ptr.*)) return false;
        }
        var retired = try std.DynamicBitSet.initEmpty(self.allocator, self.symbols.items.len);
        defer retired.deinit();
        for (self.symbols.items, 0..) |symbol, id| {
            // Graph-owned output-only slots elsewhere in the module may be
            // detached. They are not part of this lexical retirement.
            if (self.validScope(symbol.scope_id) and scopes.isSet(symbol.scope_id.toIndex())) retired.set(id);
        }
        for (subtree) |raw| {
            if (raw >= self.symbol_ids.items.len) return false;
            if (self.symbol_ids.items[raw]) |id| {
                if (id >= self.symbols.items.len or !self.validScope(self.symbols.items[id].scope_id) or
                    !self.validScope(self.symbols.items[id].origin_scope)) return false;
            }
            if (source_ast.nodes.items[raw].tag == .binding_identifier) {
                const id = self.symbol_ids.items[raw] orelse return false;
                if (id >= retired.capacity()) return false;
                retired.set(id);
            }
        }
        const Alias = struct { scope: usize, key: []const u8 };
        var aliases: std.ArrayListUnmanaged(Alias) = .empty;
        defer aliases.deinit(self.allocator);
        const retired_per_scope = try self.allocator.alloc(usize, self.scopes.items.len);
        defer self.allocator.free(retired_per_scope);
        @memset(retired_per_scope, 0);
        var next_retirements = try self.source_owned_retirements.clone(self.allocator);
        var retirement_published = false;
        defer if (!retirement_published) next_retirements.deinit(self.allocator);
        for (self.symbols.items, 0..) |symbol, id| {
            if (!retired.isSet(id)) continue;
            if (next_retirements.contains(@intCast(id))) return false;
            if (!self.validScope(symbol.scope_id) or !self.validScope(symbol.origin_scope)) return false;
            if (self.scopes.items[symbol.scope_id.toIndex()].blocksMangling() or
                self.scopes.items[symbol.origin_scope.toIndex()].blocksMangling()) return false;
            if (symbol.synthetic_name.len == 0 and (symbol.name.start > symbol.name.end or symbol.name.end > source_ast.source.len)) return false;
            if (!std.meta.eql(symbol.decl_flags, symbol.kind.declFlags()) or symbol.isExported() or symbol.synthetic_owner_id != null or symbol.output_name_hint.len != 0 or
                !symbol.annex_b_alias.variable.isNone() or symbol.annex_b_alias.state != .native or symbol.decl_flags.is_annex_b_function) return false;
            // The analyzer's intrinsic arguments slot has no AST binding. Its
            // exact function owner/span and unique pure declaration are the
            // authority; arbitrary generated/runtime symbols remain rejected.
            const intrinsic_arguments = symbol.synthetic_kind == .implicit_arguments and symbol.kind == .parameter and
                std.mem.eql(u8, symbol.synthetic_name, "arguments") and symbol.scope_id == symbol.origin_scope;
            if ((symbol.isSynthetic() or symbol.synthetic_name.len != 0) and !intrinsic_arguments) return false;
            var declaration_witness: ?Reference = null;
            var declarations: usize = 0;
            var reads: u32 = 0;
            var writes: u32 = 0;
            for (self.references.items) |reference| {
                if (@backingInt(reference.symbol_id) != id) continue;
                if (reference.flags.declare) {
                    if (!std.meta.eql(reference.flags, @as(ReferenceFlags, .{ .declare = true })) or !reference.node_index.isNone() or reference.scope_id != symbol.scope_id) return false;
                    if (reference.declaration_node_index.isNone()) {
                        if (!intrinsic_arguments) return false;
                        var found_owner = false;
                        var known_owners = self.scope_owner_map.iterator();
                        while (known_owners.next()) |entry| {
                            if (entry.value_ptr.* != symbol.scope_id.toIndex() or !removed.isSet(entry.key_ptr.*)) continue;
                            const actual = source_ast.nodes.items[entry.key_ptr.*];
                            if ((actual.tag == .function_expression or actual.tag == .function_declaration) and
                                actual.span.start == symbol.declaration_span.start and actual.span.end == symbol.declaration_span.end) found_owner = true;
                            // With a scope of their own, the parameters own `arguments`.
                            if (actual.tag == .formal_parameters and functionWithParameters(source_ast, subtree, entry.key_ptr.*, symbol.declaration_span)) found_owner = true;
                        }
                        if (!found_owner) return false;
                    } else {
                        const raw = @backingInt(reference.declaration_node_index);
                        if (raw >= removed.capacity() or !removed.isSet(raw) or !isBindingNode(source_ast.nodes.items[raw]) or
                            self.symbol_ids.items[raw] != @as(?u32, @intCast(id))) return false;
                    }
                    declarations += 1;
                    declaration_witness = reference;
                } else {
                    if (reference.node_index.isNone() or @backingInt(reference.node_index) >= removed.capacity() or
                        !removed.isSet(@backingInt(reference.node_index))) return false;
                    if (!reference.flags.type_context and !reference.flags.value_as_type) {
                        if (reference.flags.read or reference.flags.write) reads = std.math.add(u32, reads, 1) catch return false;
                        if (reference.flags.write) writes = std.math.add(u32, writes, 1) catch return false;
                    }
                }
            }
            if (declarations != 1 or reads != symbol.reference_count or writes != symbol.write_count) return false;
            if (!scopes.isSet(symbol.scope_id.toIndex())) {
                if (node.tag != .function_declaration or !source_ast.hasExtra(node.data.extra, ast_mod.FunctionExtra.name)) return false;
                const binding = source_ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name);
                if (binding.isNone() or self.symbol_ids.items[@backingInt(binding)] != @as(?u32, @intCast(id)) or symbol.scope_id != self.scopes.items[outer_scope].parent) return false;
            } else if (!scopes.isSet(symbol.origin_scope.toIndex())) return false;
            const declaration = declaration_witness orelse return false;
            try next_retirements.put(self.allocator, @intCast(id), .{
                .symbol_id = @fromBackingInt(@as(u32, @intCast(id))),
                .before = symbol,
                .declaration = declaration,
                .declaration_node = if (declaration.declaration_node_index.isNone()) null else source_ast.getNode(declaration.declaration_node_index),
                .source_owner = owner,
                .source_owner_node = node,
                .source_scope = known.scope,
                .source_parent = self.scopes.items[function_scope].parent,
                .source_name = source_name,
                .source_name_symbol = source_name_symbol,
                .closure_scope = @fromBackingInt(closure_scope),
                .closure_parent = self.scopes.items[closure_scope].parent,
                .reason = .source_function_closure,
            });
            retired_per_scope[symbol.scope_id.toIndex()] += 1;
        }
        for (self.symbol_ids.items, 0..) |id, raw| {
            if (id) |actual| {
                if (actual >= retired.capacity()) return false;
                if (retired.isSet(actual) and (raw >= removed.capacity() or !removed.isSet(raw))) return false;
            }
        }
        for (self.scope_maps.items, 0..) |map, raw| {
            var entries = map.iterator();
            while (entries.next()) |entry| {
                const id = entry.value_ptr.*;
                if (id >= retired.capacity()) return false;
                if (retired.isSet(id)) {
                    const symbol = self.symbols.items[id];
                    if (symbol.scope_id.toIndex() != raw) return false;
                    const name = symbol.nameText(source_ast.source);
                    if (!std.mem.eql(u8, name, entry.key_ptr.*) and !Scanner.identifierValueEquals(name, entry.key_ptr.*)) return false;
                    try aliases.append(self.allocator, .{ .scope = raw, .key = entry.key_ptr.* });
                } else if (scopes.isSet(raw)) return false;
            }
            if (retired_per_scope[raw] > self.scopes.items[raw].symbol_count) return false;
        }
        var helper_names = self.helper_scope_map.valueIterator();
        while (helper_names.next()) |id| if (id.* >= retired.capacity() or retired.isSet(id.*)) return false;
        for (self.references.items) |reference| {
            const id = @backingInt(reference.symbol_id);
            if (id >= retired.capacity() or !self.validScope(reference.scope_id)) return false;
            if (reference.node_index.isNone()) {
                if (!reference.flags.declare) return false;
            } else {
                const raw = @backingInt(reference.node_index);
                if (raw >= removed.capacity()) return false;
                if (scopes.isSet(reference.scope_id.toIndex()) and !removed.isSet(raw)) return false;
                if (removed.isSet(raw) and (raw >= self.symbol_ids.items.len or self.symbol_ids.items[raw] != @as(?u32, @intCast(id)) or reference.flags.declare)) return false;
            }
        }
        var uses = self.node_scope_provenance.iterator();
        while (uses.next()) |entry| {
            const raw = @backingInt(entry.key_ptr.*);
            if (raw >= removed.capacity() or !self.validScope(entry.value_ptr.scope)) return false;
            if (scopes.isSet(entry.value_ptr.scope.toIndex()) and !removed.isSet(raw)) return false;
        }
        if (self.scope_history.enabled) {
            for (subtree) |raw| if (self.scope_owner_map.get(raw)) |scope_id| {
                self.scope_history.recordOwner(self.allocator, self.ast, @fromBackingInt(scope_id), self.scopes.items[scope_id], @fromBackingInt(raw), .none, .{}) catch |err| return historyError(err);
            };
        }
        // No fallible work follows. Stable array slots and source provenance
        // survive; only dead lexical edges/maps/counts/owner mappings retire.
        var write: usize = 0;
        for (self.references.items) |reference| {
            if (retired.isSet(@backingInt(reference.symbol_id)) or
                (!reference.node_index.isNone() and removed.isSet(@backingInt(reference.node_index))))
            {
                self.removeCounts(reference.symbol_id, reference.flags);
                continue;
            }
            self.references.items[write] = reference;
            write += 1;
        }
        self.references.shrinkRetainingCapacity(write);
        self.reference_index.clearRetainingCapacity();
        self.reference_index_built = false;
        self.declaration_rows.clear();
        for (aliases.items) |alias| _ = self.scope_maps.items[alias.scope].remove(alias.key);
        for (retired_per_scope, 0..) |count, raw| self.scopes.items[raw].symbol_count -= @intCast(count);
        for (subtree) |raw| {
            self.symbol_ids.items[raw] = null;
            _ = self.scope_owner_map.remove(raw);
            _ = self.node_scope_provenance.remove(@fromBackingInt(raw));
        }
        self.source_owned_retirements.deinit(self.allocator);
        self.source_owned_retirements = next_retirements;
        retirement_published = true;
        return true;
    }

    pub fn captureFunctionNameEnvironments(self: *SemanticEditor, root: NodeIndex, native_engines: *const std.AutoHashMapUnmanaged(u32, ScopeId)) Error![]const @import("function_name_retirement.zig").Source {
        return @import("function_name_retirement.zig").captureAll(self.allocator, self, root, native_engines);
    }

    /// Prepare the complete graph privately, including reparent History. No
    /// original row/map/history mutation occurs on rejection or allocation fail.
    /// Consume only the declaration selected by the minifier's actual inline
    /// event. The candidate owns all graph edits; the AST is read-only here.
    /// Replay only the producer's ordered identity edits. A copied read keeps
    /// its original reference authority even when its physical node and scope
    /// have changed before the declaration is selected for inlining.
    const InlineReadAnchor = struct { node: NodeIndex, before_node: ast_mod.Node };

    fn validateInlineReadLineage(self: *const SemanticEditor, event: @import("inlined_binding_retirement.zig").Event, receipt: @import("function_retirement_receipt.zig").ApplicationReceipt) Error![]InlineReadAnchor {
        if (event.read_step_count > receipt.reference_steps.len or event.read_origin.symbol_id != event.symbol_id) return error.InvalidSymbol;
        const State = struct { current: Reference, origin: Reference, payload: ?ast_mod.Node = null };
        var state: std.AutoHashMapUnmanaged(u32, State) = .empty;
        defer state.deinit(self.allocator);
        for (receipt.identity_baseline) |row| {
            if (row.node_index.isNone() or row.flags.declare or !self.validSymbol(row.symbol_id) or !self.validScope(row.scope_id)) return error.InvalidNode;
            const raw = @backingInt(row.node_index);
            if (raw >= self.ast.nodes.items.len or state.contains(raw)) return error.InvalidNode;
            try state.put(self.allocator, raw, .{ .current = row, .origin = row });
        }
        const original = state.get(@backingInt(event.read_origin.node_index)) orelse return error.ReferenceNotFound;
        if (!std.meta.eql(original.current, event.read_origin)) return error.InvalidSymbol;
        var copy_index: usize = 0;
        for (receipt.reference_steps[0..event.read_step_count]) |step| {
            if (step.source.isNone() or step.target.isNone() or @backingInt(step.source) >= self.ast.nodes.items.len or @backingInt(step.target) >= self.ast.nodes.items.len) return error.InvalidNode;
            const source = state.get(@backingInt(step.source));
            const target = state.get(@backingInt(step.target));
            const source_row = if (source) |item| @as(?Reference, item.current) else null;
            const target_row = if (target) |item| @as(?Reference, item.current) else null;
            if (!std.meta.eql(source_row, step.source_reference) or !std.meta.eql(target_row, step.target_reference)) return error.InvalidSymbol;
            const origin = if (source) |item| @as(?Reference, item.origin) else null;
            if (!std.meta.eql(origin, step.read_origin)) return error.InvalidSymbol;
            switch (step.kind) {
                .copy => {
                    if (step.scope != null or step.parent != null or step.source == step.target or copy_index >= receipt.copies.len) return error.InvalidNode;
                    const copy = receipt.copies[copy_index];
                    copy_index += 1;
                    if (copy.source != step.source or copy.target != step.target or !std.meta.eql(copy.source_reference, step.source_reference)) return error.InvalidNode;
                    if (source) |item| if (item.payload) |payload| if (!sameRetirementNodePayload(payload, copy.source_node)) return error.InvalidNode;
                    if (target) |item| if (item.payload) |payload| if (!sameRetirementNodePayload(payload, copy.target_node)) return error.InvalidNode;
                    const reference_payload = copy.source_node.tag == .identifier_reference or copy.source_node.tag == .assignment_target_identifier or copy.source_node.tag == .jsx_identifier;
                    if (step.source_reference != null and !reference_payload) return error.InvalidNode;
                    var expected: ?Reference = null;
                    if (step.source_reference) |row| {
                        var after = row;
                        after.node_index = step.target;
                        if (step.target_reference) |previous| {
                            after.scope_id = previous.scope_id;
                            after.stmt_idx = previous.stmt_idx;
                            after.scope_stmt_idx = previous.scope_stmt_idx;
                        }
                        expected = after;
                    }
                    if (!std.meta.eql(expected, step.result_reference)) return error.InvalidSymbol;
                    if (expected) |after| {
                        try state.put(self.allocator, @backingInt(step.target), .{ .current = after, .origin = origin orelse return error.InvalidSymbol, .payload = copy.source_node });
                    } else _ = state.remove(@backingInt(step.target));
                },
                .empty_arrow_elide => {
                    const from = step.scope orelse return error.InvalidScope;
                    const parent = step.parent orelse return error.InvalidScope;
                    if (step.source != step.target or source == null or !self.validScope(from) or !self.validScope(parent) or source.?.current.scope_id != from) return error.InvalidScope;
                    var owner_matches: usize = 0;
                    for (receipt.owner_changes) |owner| if (owner.effect == .empty_arrow_elide and owner.scope == from and owner.parent == parent) {
                        owner_matches += 1;
                    };
                    if (owner_matches != 1) return error.InvalidScope;
                    var after = source.?.current;
                    after.scope_id = parent;
                    if (!std.meta.eql(@as(?Reference, after), step.result_reference)) return error.InvalidSymbol;
                    state.getPtr(@backingInt(step.source)).?.current = after;
                },
                .consume => {
                    if (step.scope != null or step.parent != null or step.source != step.target or source == null or step.result_reference != null) return error.InvalidNode;
                    _ = state.remove(@backingInt(step.source));
                },
            }
        }
        const selected = state.get(@backingInt(event.witness.read)) orelse return error.ReferenceNotFound;
        if (!std.meta.eql(selected.current, event.witness.read_reference) or !std.meta.eql(selected.origin, event.read_origin)) return error.InvalidSymbol;
        if (event.wrapped_initializer) {
            if (event.read_step_count >= receipt.reference_steps.len) return error.InvalidNode;
            const consumed = receipt.reference_steps[event.read_step_count];
            if (consumed.kind != .consume or consumed.source != event.witness.read or consumed.target != event.witness.read or
                !std.meta.eql(consumed.source_reference, @as(?Reference, event.witness.read_reference)) or
                !std.meta.eql(consumed.target_reference, @as(?Reference, event.witness.read_reference)) or
                !std.meta.eql(consumed.read_origin, @as(?Reference, event.read_origin)) or consumed.result_reference != null) return error.InvalidNode;
        }
        var anchors: std.ArrayList(InlineReadAnchor) = .empty;
        errdefer anchors.deinit(self.allocator);
        var values = state.iterator();
        while (values.next()) |entry| {
            const item = entry.value_ptr.*;
            if (item.current.symbol_id != event.symbol_id or !std.meta.eql(item.origin, event.read_origin)) continue;
            if (item.payload) |payload| try anchors.append(self.allocator, .{ .node = @fromBackingInt(entry.key_ptr.*), .before_node = payload });
        }
        return anchors.toOwnedSlice(self.allocator);
    }

    pub fn retireInlinedLocalBindings(self: *SemanticEditor, events: []const @import("inlined_binding_retirement.zig").Event, root: NodeIndex, receipt: @import("function_retirement_receipt.zig").ApplicationReceipt) Error!usize {
        if (events.len == 0) return 0;
        const Retirement = @import("source_owned_retirement.zig");
        if (receipt.domain != self.ast or root.isNone() or @backingInt(root) >= self.ast.nodes.items.len) return error.InvalidNode;
        const nodes = try @import("../parser/ast_walk.zig").collectReachableNodeIndicesFrom(self.allocator, self.ast, root);
        defer self.allocator.free(nodes);
        var live = try std.DynamicBitSet.initEmpty(self.allocator, self.ast.nodes.items.len);
        defer live.deinit();
        for (nodes) |raw| live.set(raw);
        var candidate = try SemanticEditor.init(self.allocator, self.ast, self.symbols.items, self.scopes.items, self.scope_maps.items, self.scope_owner_map, self.references.items, self.symbol_ids.items, self.helper_scope_map);
        defer candidate.deinit();
        try candidate.importScopeHistory(self.scopeHistoryView());
        try candidate.importNodeScopeProvenance(self.node_scope_provenance);
        try candidate.importSourceOwnedRetirements(self.source_owned_retirements);
        var count: usize = 0;
        for (events, 0..) |event, event_index| {
            const payload = event.witness;
            const sid = @backingInt(event.symbol_id);
            if (event.domain != self.ast or !candidate.validSymbol(event.symbol_id) or !candidate.validScope(event.before.scope_id)) return error.InvalidSymbol;
            for (events[0..event_index]) |previous| if (previous.symbol_id == event.symbol_id or previous.binding == event.binding) return error.DuplicateBinding;
            // The existing whole-function proof remains authoritative when the
            // containing closure was removed before local inline consumption.
            if (candidate.source_owned_retirements.get(sid)) |known| {
                if (known.reason == .source_function_closure) continue;
                return error.DuplicateBinding;
            }
            var attestations: usize = 0;
            for (receipt.inlined_bindings) |known| if (known.symbol_id == event.symbol_id) {
                if (!sameInlineBindingEvent(known, event)) return error.InvalidNode;
                attestations += 1;
            };
            if (attestations != 1) return error.InvalidNode;
            const read_anchors = try candidate.validateInlineReadLineage(event, receipt);
            defer candidate.allocator.free(read_anchors);
            inline for (.{ event.statement, event.binding, payload.declarator, payload.initializer, payload.read }) |node| {
                if (node.isNone() or @backingInt(node) >= candidate.ast.nodes.items.len) return error.InvalidNode;
            }
            if (event.statement_node.tag != .variable_declaration or candidate.ast.getNode(event.statement).tag != .empty_statement or
                !std.meta.eql(candidate.ast.getNode(event.statement).span, event.statement_node.span) or live.isSet(@backingInt(event.binding)) or live.isSet(@backingInt(payload.declarator)) or
                !sameRetirementNodePayload(candidate.ast.getNode(event.binding), event.binding_node)) return error.InvalidNode;
            var removals: usize = 0;
            for (receipt.reference_changes) |change| {
                const before = change.before orelse continue;
                if (!std.meta.eql(before, event.read_origin)) continue;
                if (change.after) |after| if (after.symbol_id == event.symbol_id) return error.InvalidSymbol;
                removals += 1;
            }
            if (removals != 1) return error.ReferenceNotFound;
            var copies: usize = 0;
            for (receipt.copies) |copy| if (copy.source == payload.initializer and copy.target == payload.read and
                sameRetirementNodePayload(copy.source_node, event.initializer_node) and sameRetirementNodePayload(copy.target_node, payload.read_node))
            {
                copies += 1;
            };
            if (copies != @as(usize, if (event.wrapped_initializer) 0 else 1)) return error.InvalidNode;
            var expected = event.before;
            expected.reference_count = 0;
            expected.write_count = 0;
            if (!Retirement.equalSymbol(expected, candidate.symbols.items[sid])) return error.InvalidSymbol;
            var declarations: usize = 0;
            for (candidate.references.items) |row| if (row.symbol_id == event.symbol_id) {
                if (!std.meta.eql(row, event.declaration)) return error.InvalidSymbol;
                declarations += 1;
            };
            if (declarations != 1 or event.binding != event.declaration.declaration_node_index) return error.ReferenceNotFound;
            var protected = candidate.helper_scope_map.valueIterator();
            while (protected.next()) |id| if (id.* == sid) return error.InvalidSymbol;
            if (candidate.scope_owner_map.contains(@backingInt(event.binding))) return error.InvalidScope;
            var aliases: std.ArrayList(struct { scope: usize, key: []const u8 }) = .empty;
            defer aliases.deinit(candidate.allocator);
            for (candidate.scope_maps.items, 0..) |map, scope_index| {
                var rows = map.iterator();
                while (rows.next()) |row| if (row.value_ptr.* == sid) {
                    if (scope_index != event.before.scope_id.toIndex()) return error.InvalidScope;
                    try aliases.append(candidate.allocator, .{ .scope = scope_index, .key = row.key_ptr.* });
                };
            }
            if (aliases.items.len == 0 or candidate.scopes.items[event.before.scope_id.toIndex()].symbol_count == 0) return error.InvalidScope;
            for (candidate.symbol_ids.items, 0..) |id, raw| if (id == sid and raw != @backingInt(event.binding)) {
                if (raw == @backingInt(payload.read)) {
                    const tag = candidate.ast.nodes.items[raw].tag;
                    if (tag == .identifier_reference or tag == .assignment_target_identifier or tag == .binding_identifier) return error.InvalidSymbol;
                    continue;
                }
                // Flow and other source binding producers keep their original
                // declaration anchor after attaching the same SID to its real
                // output binding. Only an exact, initially inactive snapshot
                // from this journal may be consumed with that output binding.
                if (live.isSet(raw) or candidate.scope_owner_map.contains(@intCast(raw))) return error.InvalidSymbol;
                var matches: usize = 0;
                for (read_anchors) |anchor| if (@backingInt(anchor.node) == raw) {
                    if (!sameRetirementNodePayload(candidate.ast.nodes.items[raw], anchor.before_node)) return error.InvalidSymbol;
                    matches += 1;
                };
                for (receipt.inactive_bindings) |anchor| if (@backingInt(anchor.node) == raw) {
                    if (anchor.symbol_id != event.symbol_id or !std.meta.eql(anchor.before_node.span, event.before.name) or
                        !sameRetirementNodePayload(candidate.ast.nodes.items[raw], anchor.before_node)) return error.InvalidSymbol;
                    switch (anchor.before_node.tag) {
                        .binding_identifier, .identifier_reference => {},
                        else => return error.InvalidSymbol,
                    }
                    matches += 1;
                };
                if (matches != 1) return error.InvalidSymbol;
                for (candidate.references.items) |row| if (row.node_index == @as(NodeIndex, @fromBackingInt(@as(u32, @intCast(raw)))) or row.declaration_node_index == @as(NodeIndex, @fromBackingInt(@as(u32, @intCast(raw))))) return error.InvalidSymbol;
            };
            try candidate.source_owned_retirements.put(candidate.allocator, sid, .{
                .symbol_id = event.symbol_id,
                .before = event.before,
                .declaration = event.declaration,
                .declaration_node = event.binding_node,
                .source_owner = event.statement,
                .source_owner_node = event.statement_node,
                .source_scope = event.before.scope_id,
                .source_parent = payload.source_frame.parent,
                .source_name = event.binding,
                .source_name_symbol = event.symbol_id,
                .closure_scope = .none,
                .closure_parent = .none,
                .reason = .inlined_local_binding,
                .inlined_binding = payload,
            });
            _ = try candidate.removeDeclarationAtNode(event.binding, event.symbol_id);
            for (aliases.items) |alias| _ = candidate.scope_maps.items[alias.scope].remove(alias.key);
            candidate.scopes.items[event.before.scope_id.toIndex()].symbol_count -= 1;
            try candidate.restoreHelperBinding(event.before.scope_id, event.before.nameText(candidate.ast.source));
            for (candidate.symbol_ids.items, 0..) |id, raw| if (id == sid) {
                candidate.symbol_ids.items[raw] = null;
            };
            _ = candidate.node_scope_provenance.remove(event.binding);
            count += 1;
        }
        if (count == 0) return 0;
        const history = candidate.scopeHistoryView();
        var arena = std.heap.ArenaAllocator.init(candidate.allocator);
        defer arena.deinit();
        const frame_index = try @import("scope_frame_history.zig").validateAndIndex(arena.allocator(), candidate.ast, candidate.scopes.items, &candidate.scope_owner_map, &history, null);
        const roots: Retirement.Roots = .{ .node_scope_provenance = &candidate.node_scope_provenance, .scope_history = &history };
        if (!frame_index.valid or !try Retirement.validateWithIndex(candidate.allocator, candidate.ast, &candidate.source_owned_retirements, &live, candidate.symbols.items, candidate.symbol_ids.items, candidate.scopes.items, candidate.scope_maps.items, &candidate.scope_owner_map, candidate.references.items, &candidate.helper_scope_map, roots, &frame_index)) return error.InvalidSymbol;
        std.mem.swap(SemanticEditor, self, &candidate);
        return count;
    }

    pub fn retireFunctionNameEnvironments(self: *SemanticEditor, sources: []const @import("function_name_retirement.zig").Source, receipt: @import("function_retirement_receipt.zig").ApplicationReceipt, roots: @import("source_owned_retirement.zig").Roots) Error!usize {
        if (sources.len == 0) return 0;
        const Names = @import("function_name_retirement.zig");
        if (receipt.domain != self.ast) return error.InvalidNode;
        if (sources[0].root.isNone() or @backingInt(sources[0].root) >= self.ast.nodes.items.len) return error.InvalidNode;
        const nodes = try @import("../parser/ast_walk.zig").collectReachableNodeIndicesFrom(self.allocator, self.ast, sources[0].root);
        defer self.allocator.free(nodes);
        var live = try std.DynamicBitSet.initEmpty(self.allocator, self.ast.nodes.items.len);
        defer live.deinit();
        for (nodes) |raw| live.set(raw);
        var candidate = try SemanticEditor.init(self.allocator, self.ast, self.symbols.items, self.scopes.items, self.scope_maps.items, self.scope_owner_map, self.references.items, self.symbol_ids.items, self.helper_scope_map);
        defer candidate.deinit();
        try candidate.importScopeHistory(self.scopeHistoryView());
        try candidate.importNodeScopeProvenance(self.node_scope_provenance);
        try candidate.importSourceOwnedRetirements(self.source_owned_retirements);
        var count: usize = 0;
        for (sources, 0..) |source, index| {
            const w = source.witness;
            const e = w.event;
            const sid = @backingInt(e.symbol_id);
            if (source.domain != self.ast or source.backing.ptr != self.ast.source.ptr or source.backing.len != self.ast.source.len or source.root != sources[0].root or
                !candidate.validSymbol(e.symbol_id) or e.owner.isNone() or @backingInt(e.owner) >= live.capacity() or e.name.isNone() or @backingInt(e.name) >= candidate.symbol_ids.items.len) return error.InvalidNode;
            for (sources[0..index]) |previous| if (previous.witness.event.symbol_id == e.symbol_id or previous.witness.event.owner == e.owner) return error.DuplicateBinding;
            // A wholly dead function is consumed by the existing whole-function
            // source closure path. This API never retires its live body.
            if (!live.isSet(@backingInt(e.owner))) continue;
            var events: usize = 0;
            for (receipt.function_name_elisions) |event| if (event.owner == e.owner) {
                if (!Names.sameEvent(event, e)) return error.InvalidNode;
                events += 1;
            };
            if (events == 0 and self.ast.readExtraNode(e.owner_node.data.extra, ast_mod.FunctionExtra.name) == e.name) continue;
            if (events != 1) return error.InvalidNode;
            if (candidate.source_owned_retirements.get(sid)) |prior| {
                if (!Names.validateState(prior, self.ast, &live, candidate.symbols.items, candidate.symbol_ids.items, candidate.scopes.items, &candidate.scope_owner_map, candidate.references.items)) return error.InvalidSymbol;
                continue;
            }
            if (!candidate.scope_history.enabled or !candidate.validScope(w.name_scope) or !candidate.validScope(w.body_scope) or !candidate.validScope(w.outer_scope) or
                source.before.scope_id != w.name_scope or source.before.origin_scope != w.name_scope or !source.before.kind.isFunctionLike() or source.before.isSynthetic() or source.before.isExported() or
                source.before.reference_count != 0 or source.before.write_count != 0 or source.before.decl_flags.preserve_class_name or
                !@import("source_owned_retirement.zig").equalSymbol(source.before, candidate.symbols.items[sid]) or candidate.symbol_ids.items[@backingInt(e.name)] != sid or live.isSet(@backingInt(e.name))) return error.InvalidSymbol;
            if (!std.meta.eql(candidate.scopes.items[w.name_scope.toIndex()], w.name_frame) or !std.meta.eql(candidate.scopes.items[w.body_scope.toIndex()], w.body_frame) or
                w.name_frame.kind != .block or w.name_frame.parent != w.outer_scope or w.name_frame.symbol_count != 1 or w.name_frame.blocksMangling() or w.body_frame.kind != .function or w.body_frame.blocksMangling() or candidate.scopes.items[w.outer_scope.toIndex()].blocksMangling()) return error.InvalidScope;
            const owner = self.ast.getNode(e.owner);
            if (owner.tag != .function_expression or !self.ast.hasExtra(owner.data.extra, ast_mod.FunctionExtra.flags) or e.owner_node.tag != owner.tag or owner.data.extra != e.owner_node.data.extra or !std.meta.eql(owner.span, e.owner_node.span) or
                !self.ast.readExtraNode(owner.data.extra, ast_mod.FunctionExtra.name).isNone() or self.ast.readExtraNode(owner.data.extra, ast_mod.FunctionExtra.params) != e.parameters or self.ast.readExtraNode(owner.data.extra, ast_mod.FunctionExtra.body) != e.body or
                !@import("import_erasure.zig").equalNode(self.ast.getNode(e.name), e.name_node) or !std.meta.eql(source.before.name, e.name_node.data.string_ref) or !std.meta.eql(source.before.declaration_span, e.name_node.span) or
                candidate.scope_owner_map.get(@backingInt(e.owner)) != @as(?u32, @backingInt(w.body_scope)) or (candidate.scope_owner_map.get(@backingInt(e.body)) != null and candidate.scope_owner_map.get(@backingInt(e.body)) != @as(?u32, @backingInt(w.body_scope)))) return error.InvalidNode;
            if (!Names.validateFormals(w, self.ast, candidate.symbols.items, candidate.symbol_ids.items, candidate.references.items)) return error.InvalidSymbol;
            const formal_scope = if (!w.parameter_scope.isNone() and !w.retire_parameters) w.parameter_scope else w.body_scope;
            const parameter_owner_scope = if (Names.hasCurrentEmptyParameterOwner(w)) w.parameter_scope else formal_scope;
            if (candidate.scope_owner_map.get(@backingInt(e.parameters))) |parameter_owner| if (parameter_owner != @backingInt(parameter_owner_scope)) return error.InvalidScope;
            if (w.parameter_scope.isNone()) {
                if (w.retire_parameters or w.body_frame.parent != w.name_scope) return error.InvalidScope;
            } else {
                if (!candidate.validScope(w.parameter_scope) or !std.meta.eql(candidate.scopes.items[w.parameter_scope.toIndex()], w.parameter_frame) or w.body_frame.parent != w.parameter_scope or
                    w.parameter_frame.parent != w.name_scope or w.parameter_frame.kind != .function or w.parameter_frame.blocksMangling()) return error.InvalidScope;
                if (w.retire_parameters) {
                    if (w.parameter_frame.symbol_count != 0 or candidate.scope_maps.items[w.parameter_scope.toIndex()].count() != 0) return error.InvalidScope;
                } else if (candidate.scope_owner_map.get(@backingInt(e.parameters)) != @as(?u32, @backingInt(w.parameter_scope)) or !live.isSet(@backingInt(e.parameters))) return error.InvalidScope;
            }
            for (candidate.symbols.items, 0..) |row, raw| if (row.scope_id == w.name_scope or (w.retire_parameters and !w.parameter_scope.isNone() and row.scope_id == w.parameter_scope)) {
                if (raw != sid) return error.InvalidSymbol;
            };
            var declarations: usize = 0;
            for (candidate.references.items) |row| {
                if (row.symbol_id == e.symbol_id) {
                    if (!std.meta.eql(row, source.declaration)) return error.InvalidSymbol;
                    declarations += 1;
                } else if (row.scope_id == w.name_scope or (w.retire_parameters and !w.parameter_scope.isNone() and row.scope_id == w.parameter_scope)) return error.InvalidScope;
            }
            if (declarations != 1 or source.declaration.node_index != .none or source.declaration.scope_id != w.name_scope or source.declaration.declaration_node_index != e.name or !std.meta.eql(source.declaration.flags, @as(ReferenceFlags, .{ .declare = true }))) return error.InvalidSymbol;
            for (candidate.symbol_ids.items, 0..) |id, raw| if (id == sid and raw != @backingInt(e.name)) return error.InvalidSymbol;
            for (candidate.scopes.items, 0..) |frame, raw| if (frame.parent == w.name_scope or (w.retire_parameters and !w.parameter_scope.isNone() and frame.parent == w.parameter_scope)) {
                if (raw != w.body_scope.toIndex() and (w.parameter_scope.isNone() or raw != w.parameter_scope.toIndex())) return error.InvalidScope;
            };
            if (!Names.validateOwnerAliases(w, self.ast, &live, &candidate.scope_owner_map, false)) return error.InvalidScope;
            var helpers = candidate.helper_scope_map.valueIterator();
            while (helpers.next()) |id| if (id.* == sid) return error.InvalidSymbol;
            for (roots.symbol_ids) |id| if (id == sid) return error.InvalidSymbol;
            if (roots.runtime_helper_symbols) |map| {
                var values = map.valueIterator();
                while (values.next()) |id| if (@backingInt(id.*) == sid) return error.InvalidSymbol;
            }
            inline for (.{ roots.class_self_symbols, roots.namespace_member_owners, roots.namespace_declaration_owners }) |maybe_map| if (maybe_map) |map| {
                var values = map.valueIterator();
                while (values.next()) |id| if (id.* == sid) return error.InvalidSymbol;
            };
            for (candidate.scope_maps.items, 0..) |map, raw_scope| {
                var rows = map.iterator();
                while (rows.next()) |row| if (row.value_ptr.* == sid) {
                    if (raw_scope != w.name_scope.toIndex() or !std.mem.eql(u8, row.key_ptr.*, self.ast.getText(source.before.name))) return error.InvalidScope;
                };
            }
            if (candidate.scope_maps.items[w.name_scope.toIndex()].count() != 1) return error.InvalidScope;
            try candidate.source_owned_retirements.put(candidate.allocator, sid, .{ .symbol_id = e.symbol_id, .before = source.before, .declaration = source.declaration, .declaration_node = e.name_node, .source_owner = e.owner, .source_owner_node = e.owner_node, .source_scope = w.body_scope, .source_parent = w.outer_scope, .source_name = e.name, .source_name_symbol = e.symbol_id, .closure_scope = w.name_scope, .closure_parent = w.outer_scope, .reason = .elided_function_name, .function_name_elision = w });
            for (w.owners) |alias| {
                candidate.scope_history.recordOwner(candidate.allocator, candidate.ast, alias.scope, candidate.scopes.items[alias.scope.toIndex()], alias.owner.node, .none, .{}) catch |err| return historyError(err);
                _ = candidate.scope_owner_map.remove(@backingInt(alias.owner.node));
            }
            try candidate.reparentScope(if (!w.parameter_scope.isNone() and !w.retire_parameters) w.parameter_scope else w.body_scope, w.outer_scope);
            _ = try candidate.removeDeclarationAtNode(e.name, e.symbol_id);
            candidate.scope_maps.items[w.name_scope.toIndex()].clearRetainingCapacity();
            candidate.scopes.items[w.name_scope.toIndex()].symbol_count -= 1;
            candidate.symbol_ids.items[@backingInt(e.name)] = null;
            _ = candidate.node_scope_provenance.remove(e.name);
            count += 1;
        }
        var candidate_roots = roots;
        candidate_roots.node_scope_provenance = &candidate.node_scope_provenance;
        const candidate_history = candidate.scopeHistoryView();
        candidate_roots.scope_history = &candidate_history;
        var index_arena = std.heap.ArenaAllocator.init(candidate.allocator);
        defer index_arena.deinit();
        const frame_index = try @import("scope_frame_history.zig").validateAndIndex(index_arena.allocator(), candidate.ast, candidate.scopes.items, &candidate.scope_owner_map, &candidate_history, null);
        if (!frame_index.valid or !try @import("source_owned_retirement.zig").validateWithIndex(candidate.allocator, candidate.ast, &candidate.source_owned_retirements, &live, candidate.symbols.items, candidate.symbol_ids.items, candidate.scopes.items, candidate.scope_maps.items, &candidate.scope_owner_map, candidate.references.items, &candidate.helper_scope_map, candidate_roots, &frame_index)) return error.InvalidScope;
        if (count == 0) return 0;
        // The candidate and history are complete. Swap is nonfallible; defer
        // now destroys the old graph backing, never either borrowed AST.
        std.mem.swap(SemanticEditor, self, &candidate);
        return count;
    }

    /// Capture only identities handed off by the actual static-class creator.
    pub fn captureStaticCaptureAliases(self: *SemanticEditor, root: NodeIndex, completed: anytype) Error![]const @import("static_capture_retirement.zig").Source {
        return @import("static_capture_retirement.zig").captureAll(self.allocator, self, root, completed);
    }

    /// Consume an exact alias copy without inventing a new output identity.
    /// All validation/allocation precedes map, declaration and ID publication.
    pub fn retireStaticCaptureAliases(self: *SemanticEditor, sources: []const @import("static_capture_retirement.zig").Source, receipt: @import("function_retirement_receipt.zig").ApplicationReceipt, roots: @import("source_owned_retirement.zig").Roots) Error!usize {
        if (sources.len == 0) return 0;
        const Static = @import("static_capture_retirement.zig");
        const Retirement = @import("source_owned_retirement.zig");
        if (sources[0].root.isNone() or @backingInt(sources[0].root) >= self.ast.nodes.items.len) return error.InvalidNode;
        const nodes = try @import("../parser/ast_walk.zig").collectReachableNodeIndicesFrom(self.allocator, self.ast, sources[0].root);
        defer self.allocator.free(nodes);
        var live = try std.DynamicBitSet.initEmpty(self.allocator, self.ast.nodes.items.len);
        defer live.deinit();
        for (nodes) |raw| live.set(raw);
        var selected: std.ArrayList(struct { source: Static.Source, witness: Static.Witness }) = .empty;
        defer selected.deinit(self.allocator);
        const Alias = struct { scope: usize, key: []const u8 };
        var aliases: std.ArrayList(Alias) = .empty;
        defer aliases.deinit(self.allocator);
        for (sources, 0..) |source, source_index| {
            if (source.root != sources[0].root or source.domain != self.ast or source.source_buffer.ptr != self.ast.source.ptr or source.source_buffer.len != self.ast.source.len) return error.InvalidNode;
            const raw = @backingInt(source.symbol_id);
            if (!self.validSymbol(source.symbol_id)) return error.InvalidSymbol;
            for (sources[0..source_index]) |previous| if (previous.symbol_id == source.symbol_id) return error.DuplicateBinding;
            if (self.source_owned_retirements.get(raw)) |existing| {
                if (existing.reason != .static_class_capture_alias or !Retirement.equalSymbol(existing.before, source.before) or
                    !Static.validateState(existing, self.ast, &live, self.symbols.items, self.symbol_ids.items, self.scopes.items, &self.scope_owner_map, self.references.items)) return error.InvalidSymbol;
                continue;
            }
            const witness = (try Static.prepare(self, source, receipt, &live)) orelse continue;
            var expected = source.before;
            expected.reference_count = 0;
            expected.write_count = 0;
            if (!Retirement.equalSymbol(expected, self.symbols.items[raw]) or !self.validScope(expected.scope_id) or
                self.scopes.items[expected.scope_id.toIndex()].parent != source.parent or self.scopes.items[expected.scope_id.toIndex()].symbol_count == 0) return error.InvalidSymbol;
            var scope_retirements: usize = 1;
            for (selected.items) |previous| if (previous.source.before.scope_id == expected.scope_id) {
                scope_retirements += 1;
            };
            if (self.scopes.items[expected.scope_id.toIndex()].symbol_count < scope_retirements) return error.InvalidScope;
            const binding = source.declaration.declaration_node_index;
            if (@backingInt(binding) >= self.symbol_ids.items.len or self.symbol_ids.items[@backingInt(binding)] != raw or
                !@import("import_erasure.zig").equalNode(self.ast.getNode(binding), source.binding_node)) return error.InvalidNode;
            var declarations: usize = 0;
            for (self.references.items) |row| if (row.symbol_id == source.symbol_id) {
                if (!std.meta.eql(row, source.declaration)) return error.InvalidSymbol;
                declarations += 1;
            };
            if (declarations != 1) return error.ReferenceNotFound;
            for (self.symbol_ids.items, 0..) |id, node| if (id == raw and node != @backingInt(binding)) return error.InvalidSymbol;
            var protected = self.helper_scope_map.valueIterator();
            while (protected.next()) |id| if (id.* == raw) return error.InvalidSymbol;
            for (roots.symbol_ids) |id| if (id == raw) return error.InvalidSymbol;
            if (roots.runtime_helper_symbols) |map| {
                var values = map.valueIterator();
                while (values.next()) |id| if (@backingInt(id.*) == raw) return error.InvalidSymbol;
            }
            inline for (.{ roots.class_self_symbols, roots.namespace_member_owners, roots.namespace_declaration_owners }) |maybe_map| if (maybe_map) |map| {
                var values = map.valueIterator();
                while (values.next()) |id| if (id.* == raw) return error.InvalidSymbol;
            };
            inline for (.{ roots.namespace_member_owners, roots.namespace_declaration_owners }) |maybe_map| if (maybe_map) |map| {
                if (map.contains(raw)) return error.InvalidSymbol;
            };
            var found_alias: usize = 0;
            for (self.scope_maps.items, 0..) |map, scope| {
                var entries = map.iterator();
                while (entries.next()) |entry| if (entry.value_ptr.* == raw) {
                    if (scope != expected.scope_id.toIndex() or !std.mem.eql(u8, entry.key_ptr.*, self.ast.getText(expected.name))) return error.InvalidScope;
                    try aliases.append(self.allocator, .{ .scope = scope, .key = entry.key_ptr.* });
                    found_alias += 1;
                };
            }
            if (found_alias == 0 or self.scope_owner_map.contains(@backingInt(binding))) return error.InvalidScope;
            try selected.append(self.allocator, .{ .source = source, .witness = witness });
        }
        if (selected.items.len == 0) return 0;
        var next = try self.source_owned_retirements.clone(self.allocator);
        errdefer next.deinit(self.allocator);
        try next.ensureUnusedCapacity(self.allocator, @intCast(selected.items.len));
        for (selected.items) |item| {
            const source = item.source;
            next.putAssumeCapacity(@backingInt(source.symbol_id), .{
                .symbol_id = source.symbol_id,
                .before = source.before,
                .declaration = source.declaration,
                .declaration_node = source.binding_node,
                .source_owner = source.owner,
                .source_owner_node = source.owner_node,
                .source_scope = source.before.scope_id,
                .source_parent = source.parent,
                .source_name = source.class_binding,
                .source_name_symbol = source.class_symbol,
                .closure_scope = .none,
                .closure_parent = .none,
                .reason = .static_class_capture_alias,
                .static_capture_alias = item.witness,
            });
        }
        // No fallible work follows. Every source slot keeps its original birth.
        for (selected.items) |item| {
            const source = item.source;
            var write: usize = 0;
            for (self.references.items) |row| {
                if (row.symbol_id == source.symbol_id) continue;
                self.references.items[write] = row;
                write += 1;
            }
            self.references.shrinkRetainingCapacity(write);
            self.declaration_rows.clear();
            self.symbol_ids.items[@backingInt(source.declaration.declaration_node_index)] = null;
            _ = self.node_scope_provenance.remove(source.declaration.declaration_node_index);
            self.scopes.items[source.before.scope_id.toIndex()].symbol_count -= 1;
        }
        for (aliases.items) |alias| _ = self.scope_maps.items[alias.scope].remove(alias.key);
        self.reference_index.clearRetainingCapacity();
        self.reference_index_built = false;
        self.declaration_rows.clear();
        self.source_owned_retirements.deinit(self.allocator);
        self.source_owned_retirements = next;
        return selected.items.len;
    }

    /// Remove the semantic declaration for a local const whose exact binding
    /// node is unreachable after syntax minification. The caller must remove
    /// every reference first. Keep the SymbolId row stable as an orphaned slot;
    /// clear only its dead AST mapping and scope-name entries.
    pub fn removeUnreachableLocalConstDeclaration(
        self: *SemanticEditor,
        binding_node: NodeIndex,
        reachable: *const std.DynamicBitSet,
    ) Error!SymbolId {
        return self.removeUnreachableLocalLexicalDeclarationImpl(binding_node, reachable, true);
    }

    /// Remove an unreachable local `let` or `const` declaration after its
    /// exact references have been removed. The stable SymbolId remains in the
    /// symbol array; callers may later rehome it if its lexical scope is also
    /// elided.
    pub fn removeUnreachableLocalLexicalDeclaration(
        self: *SemanticEditor,
        binding_node: NodeIndex,
        reachable: *const std.DynamicBitSet,
    ) Error!SymbolId {
        return self.removeUnreachableLocalLexicalDeclarationImpl(binding_node, reachable, false);
    }

    /// Remove a dead function-, module-, or class-static-block-scoped `var`
    /// declaration after its exact static references have been removed. Global
    /// vars create observable global properties. Class static blocks are
    /// eligible only when their AST node and body are the exact two owners of
    /// the strict var scope. Keep its SymbolId row stable as an unbound slot.
    pub fn removeUnreachableLocalVarDeclaration(
        self: *SemanticEditor,
        binding_node: NodeIndex,
        reachable: *const std.DynamicBitSet,
    ) Error!SymbolId {
        if (binding_node.isNone()) return error.InvalidNode;
        const raw = @backingInt(binding_node);
        if (raw >= self.ast.nodes.items.len or raw >= self.symbol_ids.items.len or
            raw >= reachable.capacity() or reachable.isSet(raw) or
            self.ast.nodes.items[raw].tag != .binding_identifier) return error.InvalidNode;
        const symbol_raw = self.symbol_ids.items[raw] orelse return error.InvalidSymbol;
        if (symbol_raw >= self.symbols.items.len) return error.InvalidSymbol;
        const symbol_id: SymbolId = @fromBackingInt(symbol_raw);
        const symbol = self.symbols.items[symbol_raw];
        if (symbol.kind != .variable_var or symbol.isExported() or symbol.isSynthetic() or
            symbol.synthetic_name.len != 0 or symbol.synthetic_owner_id != null or
            symbol.output_name_hint.len != 0 or symbol.reference_count != 0 or
            symbol.write_count != 0 or symbol.scope_id.isNone() or
            symbol.scope_id.toIndex() >= self.scopes.items.len or
            symbol.origin_scope.isNone() or symbol.origin_scope.toIndex() >= self.scopes.items.len or
            symbol.name.start & Ast.STRING_TABLE_BIT != 0 or !self.validTextSpan(symbol.name) or
            !symbol.annex_b_alias.variable.isNone() or symbol.annex_b_alias.state != .native or
            symbol.annex_b_alias.source_assignment_count != 0) return error.InvalidSymbol;

        const scope_id = symbol.scope_id;
        const scope_raw = scope_id.toIndex();
        const scope = self.scopes.items[scope_raw];
        if ((scope.kind != .function and scope.kind != .module and scope.kind != .class_static_block) or
            (scope.kind == .module and !scope.is_strict) or
            (scope.kind == .function and
                scope_owner_proof.exactClassStaticBlockScopeOwners(
                    self.ast,
                    self.scopes.items,
                    &self.scope_owner_map,
                    reachable,
                    @intCast(scope_raw),
                )) or
            (scope.kind == .class_static_block and
                (!scope.is_strict or scope.parent.isNone() or
                    scope.parent.toIndex() >= self.scopes.items.len or
                    self.scopes.items[scope.parent.toIndex()].kind != .class_body or
                    !scope_owner_proof.exactClassStaticBlockScopeOwners(
                        self.ast,
                        self.scopes.items,
                        &self.scope_owner_map,
                        reachable,
                        @intCast(scope_raw),
                    ))) or
            scope.subtree_has_direct_eval or scope.subtree_has_with)
            return error.InvalidScope;
        var origin_scope = symbol.origin_scope;
        var hops: usize = 0;
        while (origin_scope != scope_id and hops < self.scopes.items.len) : (hops += 1) {
            if (origin_scope.isNone() or origin_scope.toIndex() >= self.scopes.items.len)
                return error.InvalidScope;
            origin_scope = self.scopes.items[origin_scope.toIndex()].parent;
        }
        if (origin_scope != scope_id) return error.InvalidScope;

        var declaration_index: ?usize = null;
        for (self.references.items, 0..) |reference, index| {
            if (reference.symbol_id != symbol_id) continue;
            if (!reference.flags.declare or reference.flags.read or reference.flags.write or
                reference.flags.type_context or reference.flags.value_as_type or
                reference.scope_id != scope_id or reference.node_index != .none or
                reference.declaration_node_index != binding_node or declaration_index != null)
                return error.InvalidSymbol;
            declaration_index = index;
        }
        const declaration = declaration_index orelse return error.ReferenceNotFound;

        const name = symbol.nameText(self.ast.source);
        const scope_map = &self.scope_maps.items[scope_raw];
        if (name.len == 0 or scope_map.get(name) != symbol_raw or
            self.scopes.items[scope_raw].symbol_count == 0 or self.scope_owner_map.contains(raw))
            return error.InvalidScope;
        var mapped_symbols: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer mapped_symbols.deinit(self.allocator);
        var map_entries = scope_map.iterator();
        while (map_entries.next()) |entry| {
            const mapped_raw = entry.value_ptr.*;
            if (mapped_raw >= self.symbols.items.len or self.symbols.items[mapped_raw].scope_id != scope_id)
                return error.InvalidScope;
            try mapped_symbols.put(self.allocator, mapped_raw, {});
        }
        if (mapped_symbols.count() != self.scopes.items[scope_raw].symbol_count)
            return error.InvalidScope;

        // Remove both source and decoded keys only when they point to this ID.
        const decoded_name = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, name);
        defer if (decoded_name.ptr != name.ptr) self.allocator.free(decoded_name);
        _ = self.takeDecodedAlias(scope_id, name, decoded_name, symbol_raw);
        _ = scope_map.remove(name);
        self.scopes.items[scope_raw].symbol_count -= 1;
        try self.restoreHelperBinding(scope_id, name);
        _ = self.references.orderedRemove(declaration);
        self.declaration_rows.clear();
        if (self.reference_index_built) {
            for (self.references.items[declaration..], declaration..) |reference, index| {
                if (reference.node_index.isNone()) continue;
                if (self.reference_index.getPtr(@backingInt(reference.node_index))) |stored_index|
                    stored_index.* = @intCast(index);
            }
        }
        self.symbol_ids.items[raw] = null;
        _ = self.node_scope_provenance.remove(binding_node);
        self.symbols.items[symbol_raw].origin_scope = scope_id;
        self.symbols.items[symbol_raw].const_kind = .none;
        return symbol_id;
    }

    fn removeUnreachableLocalLexicalDeclarationImpl(
        self: *SemanticEditor,
        binding_node: NodeIndex,
        reachable: *const std.DynamicBitSet,
        const_only: bool,
    ) Error!SymbolId {
        if (binding_node.isNone()) return error.InvalidNode;
        const raw = @backingInt(binding_node);
        if (raw >= self.ast.nodes.items.len or raw >= self.symbol_ids.items.len or
            raw >= reachable.capacity() or reachable.isSet(raw) or
            self.ast.nodes.items[raw].tag != .binding_identifier) return error.InvalidNode;
        const symbol_raw = self.symbol_ids.items[raw] orelse return error.InvalidSymbol;
        if (symbol_raw >= self.symbols.items.len) return error.InvalidSymbol;
        const symbol_id: SymbolId = @fromBackingInt(symbol_raw);
        const symbol = self.symbols.items[symbol_raw];
        if ((const_only and symbol.kind != .variable_const) or
            (!const_only and symbol.kind != .variable_const and symbol.kind != .variable_let) or
            symbol.isExported() or symbol.isSynthetic() or
            symbol.synthetic_name.len != 0 or symbol.synthetic_owner_id != null or
            symbol.output_name_hint.len != 0 or symbol.reference_count != 0 or
            symbol.write_count != 0 or symbol.scope_id.isNone() or
            symbol.scope_id.toIndex() >= self.scopes.items.len or
            symbol.name.start & Ast.STRING_TABLE_BIT != 0 or !self.validTextSpan(symbol.name))
            return error.InvalidSymbol;

        var declaration_index: ?usize = null;
        for (self.references.items, 0..) |reference, index| {
            if (reference.symbol_id != symbol_id) continue;
            if (!reference.flags.declare or reference.flags.read or reference.flags.write or
                reference.flags.type_context or reference.flags.value_as_type or
                reference.scope_id != symbol.scope_id or reference.node_index != .none or
                reference.declaration_node_index != binding_node or declaration_index != null)
                return error.InvalidSymbol;
            declaration_index = index;
        }
        const declaration = declaration_index orelse return error.ReferenceNotFound;

        const name = symbol.nameText(self.ast.source);
        const scope_raw = symbol.scope_id.toIndex();
        const scope_map = &self.scope_maps.items[scope_raw];
        if (name.len == 0 or scope_map.get(name) != symbol_raw or
            self.scopes.items[scope_raw].symbol_count == 0 or
            self.scope_owner_map.contains(raw)) return error.InvalidScope;

        // Analyzer maps keep both escaped and decoded keys for source names.
        // Remove only aliases that point to this exact SymbolId.
        const decoded_name = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, name);
        defer if (decoded_name.ptr != name.ptr) self.allocator.free(decoded_name);
        _ = self.takeDecodedAlias(symbol.scope_id, name, decoded_name, symbol_raw);
        _ = scope_map.remove(name);
        self.scopes.items[scope_raw].symbol_count -= 1;
        try self.restoreHelperBinding(symbol.scope_id, name);
        _ = self.references.orderedRemove(declaration);
        self.declaration_rows.clear();
        if (self.reference_index_built) {
            for (self.references.items[declaration..], declaration..) |reference, index| {
                if (reference.node_index.isNone()) continue;
                if (self.reference_index.getPtr(@backingInt(reference.node_index))) |stored_index|
                    stored_index.* = @intCast(index);
            }
        }
        self.symbol_ids.items[raw] = null;
        _ = self.node_scope_provenance.remove(binding_node);
        return symbol_id;
    }

    /// Move an unreachable lexical SymbolId out of a block scope that will be
    /// elided. Its declaration and every AST/reference identity must already
    /// be gone; the stable row is retained under the live parent scope.
    pub fn rehomeUnreachableLocalLexicalSymbol(
        self: *SemanticEditor,
        symbol_id: SymbolId,
        source_scope: ScopeId,
    ) Error!void {
        if (!self.validSymbol(symbol_id) or !self.validScope(source_scope)) return error.InvalidSymbol;
        const source_raw = source_scope.toIndex();
        const scope = self.scopes.items[source_raw];
        if ((scope.kind != .block and scope.kind != .switch_block) or
            scope.parent.isNone() or !self.validScope(scope.parent)) return error.InvalidScope;

        const symbol_raw = @backingInt(symbol_id);
        const symbol = &self.symbols.items[symbol_raw];
        if ((symbol.kind != .variable_const and symbol.kind != .variable_let) or
            symbol.scope_id != source_scope or symbol.origin_scope != source_scope or
            symbol.isExported() or symbol.isSynthetic() or symbol.synthetic_name.len != 0 or
            symbol.synthetic_owner_id != null or symbol.output_name_hint.len != 0 or
            symbol.reference_count != 0 or symbol.write_count != 0 or
            !symbol.annex_b_alias.variable.isNone() or symbol.annex_b_alias.state != .native or
            symbol.annex_b_alias.source_assignment_count != 0 or symbol.scope_id.isNone()) return error.InvalidSymbol;

        for (self.references.items) |reference| {
            if (reference.symbol_id == symbol_id) return error.InvalidSymbol;
        }
        for (self.symbol_ids.items) |mapped_symbol| {
            if (mapped_symbol == symbol_raw) return error.InvalidSymbol;
        }
        for (self.scope_maps.items) |scope_map| {
            var entries = scope_map.iterator();
            while (entries.next()) |entry| {
                if (entry.value_ptr.* == symbol_raw) return error.InvalidScope;
            }
        }

        symbol.scope_id = scope.parent;
        symbol.origin_scope = scope.parent;
        symbol.const_kind = .none;
    }
};

const DeadLocalConstMutation = enum {
    none,
    reachable_binding,
    wrong_binding_node,
    missing_symbol_identity,
    wrong_symbol_identity,
    exported_symbol,
    non_const_symbol,
    synthetic_name,
    live_reference,
    missing_scope_name,
    wrong_scope_name_identity,
    wrong_declaration_anchor,
    duplicate_declaration,
    nonzero_reference_count,
    nonzero_write_count,
    output_name_hint,
    scope_owner_sidecar,
};

fn deadLocalConstRemovalForTest(mutation: DeadLocalConstMutation) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = if (mutation == .live_reference or mutation == .wrong_binding_node)
        "const local = 1; function read() { return local; } const other = 2;"
    else
        "const local = 1; const other = 2;";
    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = @import("../parser/parser.zig").Parser.init(allocator, &scanner);
    parser.is_module = true;
    defer parser.deinit();
    const root = try parser.parse();
    var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    defer analyzer.deinit();
    try analyzer.analyze();

    var local_id: ?u32 = null;
    var other_id: ?u32 = null;
    var local_binding: ?NodeIndex = null;
    for (analyzer.symbols.items, 0..) |symbol, index| {
        const name = symbol.nameText(source);
        if (std.mem.eql(u8, name, "local")) local_id = @intCast(index);
        if (std.mem.eql(u8, name, "other")) other_id = @intCast(index);
    }
    const local_symbol = local_id orelse return error.MissingLocalSymbol;
    const other_symbol = other_id orelse return error.MissingOtherSymbol;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag == .binding_identifier and raw < analyzer.symbol_ids.items.len and
            analyzer.symbol_ids.items[raw] == local_symbol)
        {
            local_binding = @fromBackingInt(@intCast(raw));
            break;
        }
    }
    const binding = local_binding orelse return error.MissingLocalBinding;
    var local_reference: ?NodeIndex = null;
    if (mutation == .wrong_binding_node) {
        for (analyzer.references.items) |reference| {
            if (@backingInt(reference.symbol_id) == local_symbol and !reference.flags.declare) {
                local_reference = reference.node_index;
                break;
            }
        }
        if (local_reference == null) return error.MissingLocalReference;
    }
    const scope_id = analyzer.symbols.items[local_symbol].scope_id;
    var editor = try analyzer.beginEdit();
    defer editor.deinit();

    if (mutation != .reachable_binding) {
        if (parser.ast.nodes.items[@backingInt(root)].tag != .program) return error.InvalidProgram;
        parser.ast.nodes.items[@backingInt(root)].data.list.len = 0;
    }
    switch (mutation) {
        .none, .reachable_binding => {},
        .wrong_binding_node => {},
        .missing_symbol_identity => editor.symbol_ids.items[@backingInt(binding)] = null,
        .wrong_symbol_identity => editor.symbol_ids.items[@backingInt(binding)] = other_symbol,
        .exported_symbol => editor.symbols.items[local_symbol].decl_flags.is_exported = true,
        .non_const_symbol => editor.symbols.items[local_symbol].kind = .variable_let,
        .synthetic_name => editor.symbols.items[local_symbol].synthetic_name = "generated",
        .live_reference => {},
        .missing_scope_name => _ = editor.scope_maps.items[scope_id.toIndex()].remove("local"),
        .wrong_scope_name_identity => try editor.scope_maps.items[scope_id.toIndex()].put(allocator, "local", other_symbol),
        .wrong_declaration_anchor => for (editor.references.items) |*reference| {
            if (reference.symbol_id == @as(@TypeOf(reference.symbol_id), @fromBackingInt(@intCast(local_symbol))) and reference.flags.declare) {
                reference.declaration_node_index = .none;
                break;
            }
        },
        .duplicate_declaration => {
            const declaration = for (editor.references.items) |reference| {
                if (reference.symbol_id == @as(@TypeOf(reference.symbol_id), @fromBackingInt(@intCast(local_symbol))) and reference.flags.declare) break reference;
            } else return error.MissingLocalDeclaration;
            try editor.references.append(allocator, declaration);
        },
        .nonzero_reference_count => editor.symbols.items[local_symbol].reference_count = 1,
        .nonzero_write_count => editor.symbols.items[local_symbol].write_count = 1,
        .output_name_hint => editor.symbols.items[local_symbol].output_name_hint = "kept-name",
        .scope_owner_sidecar => try editor.scope_owner_map.put(allocator, @backingInt(binding), @backingInt(scope_id)),
    }

    var reachable = try std.DynamicBitSet.initEmpty(allocator, parser.ast.nodes.items.len);
    defer reachable.deinit();
    const live_nodes = try @import("../parser/ast_walk.zig").collectReachableNodeIndicesFrom(
        allocator,
        &parser.ast,
        root,
    );
    defer allocator.free(live_nodes);
    for (live_nodes) |raw| reachable.set(raw);

    const symbol_id: SymbolId = @fromBackingInt(local_symbol);
    const removal_node = if (mutation == .wrong_binding_node)
        local_reference orelse return error.MissingLocalReference
    else
        binding;
    const result = editor.removeUnreachableLocalConstDeclaration(removal_node, &reachable);
    switch (mutation) {
        .none => {
            const removed = try result;
            try std.testing.expectEqual(symbol_id, removed);
            try std.testing.expectEqual(@as(?u32, null), editor.symbol_ids.items[@backingInt(binding)]);
            try std.testing.expectEqual(@as(?usize, null), editor.scope_maps.items[scope_id.toIndex()].get("local"));
            try std.testing.expectEqual(@as(u16, 1), editor.scopes.items[scope_id.toIndex()].symbol_count);
        },
        .reachable_binding, .wrong_binding_node => try std.testing.expectError(error.InvalidNode, result),
        .missing_scope_name, .wrong_scope_name_identity, .scope_owner_sidecar => try std.testing.expectError(error.InvalidScope, result),
        else => try std.testing.expectError(error.InvalidSymbol, result),
    }
}

test "dead local const removal keeps SymbolId stable and rejects hostile graph mutations" {
    inline for (std.meta.tags(DeadLocalConstMutation)) |mutation| {
        try deadLocalConstRemovalForTest(mutation);
    }
}

const DeadLocalLexicalRehomeMutation = enum {
    none,
    nonlexical_kind,
    wrong_scope_id,
    wrong_origin_scope,
    exported,
    synthetic_name,
    reference_count,
    write_count,
    live_ast_identity,
    source_scope_map_alias,
    parent_scope_map_alias,
    reference_row,
    annex_b_identity,
    wrong_scope_kind,
};

fn deadLocalLexicalRehomeForTest(kind: SymbolKind, mutation: DeadLocalLexicalRehomeMutation) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const declaration = if (kind == .variable_let) "let local=1;" else "const local=1;";
    const source = try std.fmt.allocPrint(allocator, "if (true) {{{s}}}", .{declaration});
    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = @import("../parser/parser.zig").Parser.init(allocator, &scanner);
    parser.is_module = true;
    defer parser.deinit();
    const root = try parser.parse();
    var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    defer analyzer.deinit();
    try analyzer.analyze();

    var local_id: ?u32 = null;
    var binding: ?NodeIndex = null;
    var owner: ?NodeIndex = null;
    for (analyzer.symbols.items, 0..) |symbol, index| {
        if (std.mem.eql(u8, symbol.nameText(source), "local")) local_id = @intCast(index);
    }
    const symbol_raw = local_id orelse return error.MissingLocalSymbol;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag == .binding_identifier and raw < analyzer.symbol_ids.items.len and
            analyzer.symbol_ids.items[raw] == symbol_raw) binding = @fromBackingInt(@intCast(raw));
        if (node.tag == .block_statement) owner = @fromBackingInt(@intCast(raw));
    }
    const binding_node = binding orelse return error.MissingLocalBinding;
    const owner_node = owner orelse return error.MissingBlockOwner;
    const source_scope = analyzer.symbols.items[symbol_raw].scope_id;
    const parent_scope = analyzer.scopes.items[source_scope.toIndex()].parent;
    if (parent_scope.isNone()) return error.MissingParentScope;

    var editor = try analyzer.beginEdit();
    defer editor.deinit();
    parser.ast.nodes.items[@backingInt(root)].data.list.len = 0;
    var reachable = try std.DynamicBitSet.initEmpty(allocator, parser.ast.nodes.items.len);
    defer reachable.deinit();
    const live_nodes = try @import("../parser/ast_walk.zig").collectReachableNodeIndicesFrom(
        allocator,
        &parser.ast,
        root,
    );
    defer allocator.free(live_nodes);
    for (live_nodes) |raw| reachable.set(raw);

    const removed = try editor.removeUnreachableLocalLexicalDeclaration(binding_node, &reachable);
    try std.testing.expectEqual(@as(SymbolId, @fromBackingInt(symbol_raw)), removed);
    try std.testing.expectEqual(@as(?u32, null), editor.symbol_ids.items[@backingInt(binding_node)]);
    try std.testing.expectEqual(@as(?usize, null), editor.scope_maps.items[source_scope.toIndex()].get("local"));
    try std.testing.expectEqual(@as(u16, 0), editor.scopes.items[source_scope.toIndex()].symbol_count);

    switch (mutation) {
        .none => {},
        .nonlexical_kind => editor.symbols.items[symbol_raw].kind = .parameter,
        .wrong_scope_id => editor.symbols.items[symbol_raw].scope_id = parent_scope,
        .wrong_origin_scope => editor.symbols.items[symbol_raw].origin_scope = parent_scope,
        .exported => editor.symbols.items[symbol_raw].decl_flags.is_exported = true,
        .synthetic_name => editor.symbols.items[symbol_raw].synthetic_name = "generated",
        .reference_count => editor.symbols.items[symbol_raw].reference_count = 1,
        .write_count => editor.symbols.items[symbol_raw].write_count = 1,
        .live_ast_identity => editor.symbol_ids.items[@backingInt(binding_node)] = symbol_raw,
        .source_scope_map_alias => try editor.scope_maps.items[source_scope.toIndex()].put(allocator, "alias", symbol_raw),
        .parent_scope_map_alias => try editor.scope_maps.items[parent_scope.toIndex()].put(allocator, "alias", symbol_raw),
        .reference_row => try editor.references.append(allocator, .{
            .node_index = .none,
            .scope_id = source_scope,
            .symbol_id = removed,
        }),
        .annex_b_identity => {
            editor.symbols.items[symbol_raw].annex_b_alias.variable = removed;
            editor.symbols.items[symbol_raw].annex_b_alias.state = .lowered;
        },
        .wrong_scope_kind => editor.scopes.items[source_scope.toIndex()].kind = .function,
    }
    const rehome_result = editor.rehomeUnreachableLocalLexicalSymbol(removed, source_scope);
    if (mutation == .none) {
        try rehome_result;
    } else if (mutation == .source_scope_map_alias or mutation == .parent_scope_map_alias) {
        try std.testing.expectError(error.InvalidScope, rehome_result);
        return;
    } else if (mutation == .wrong_scope_kind) {
        try std.testing.expectError(error.InvalidScope, rehome_result);
        return;
    } else {
        try std.testing.expectError(error.InvalidSymbol, rehome_result);
        return;
    }

    try std.testing.expectEqual(parent_scope, editor.symbols.items[symbol_raw].scope_id);
    try std.testing.expectEqual(parent_scope, editor.symbols.items[symbol_raw].origin_scope);
    try std.testing.expect(try editor.elideEmptyGeneratedScopeOwner(owner_node));
    try std.testing.expect(!editor.scope_owner_map.contains(@backingInt(owner_node)));
    _ = try editor.finish();
}

test "dead local let and const declarations retain SymbolId through scope elision" {
    try deadLocalLexicalRehomeForTest(.variable_let, .none);
    try deadLocalLexicalRehomeForTest(.variable_const, .none);
}

test "dead local lexical rehome rejects hostile graph mutations" {
    inline for (std.meta.tags(DeadLocalLexicalRehomeMutation)) |mutation| {
        try deadLocalLexicalRehomeForTest(.variable_const, mutation);
    }
}

test "parameter rename preserves the body function binding and rejects inconsistent maps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "function f({x}, read = () => x) { function x() { return 8; } return [read(), x()]; }";
    var scanner = try @import("../lexer/scanner.zig").Scanner.init(allocator, source);
    var parser = @import("../parser/parser.zig").Parser.init(allocator, &scanner);
    parser.configureFromExtension(".mjs");
    _ = try parser.parse();
    var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    try analyzer.analyze();
    var editor = try SemanticEditor.init(allocator, &parser.ast, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, analyzer.scope_owner_map, analyzer.references.items, analyzer.symbol_ids.items, analyzer.helper_scope_map);
    var parameter_id: SymbolId = .none;
    var function_id: SymbolId = .none;
    for (editor.symbols.items, 0..) |symbol, i| {
        if (!std.mem.eql(u8, parser.ast.getText(symbol.name), "x")) continue;
        if (symbol.kind == .parameter) parameter_id = @fromBackingInt(@intCast(i));
        if (symbol.kind == .function_decl) function_id = @fromBackingInt(@intCast(i));
    }
    try std.testing.expect(!parameter_id.isNone() and !function_id.isNone());
    const scope = editor.symbols.items[@backingInt(parameter_id)].scope_id;
    const body_scope = editor.parameterBodyFunctionScope(scope) orelse return error.TestUnexpectedResult;
    const count = editor.scopes.items[scope.toIndex()].symbol_count;
    const references = try allocator.dupe(Reference, editor.references.items);
    const node_ids = try allocator.dupe(?u32, editor.symbol_ids.items);
    try std.testing.expectError(error.DuplicateBinding, editor.renameParameterEnvironmentBinding(parameter_id, "read"));
    const invalid_id: SymbolId = @fromBackingInt(@intCast(@as(u32, @intCast(editor.symbols.items.len))));
    try std.testing.expectError(error.InvalidSymbol, editor.renameParameterEnvironmentBinding(invalid_id, "x$1"));
    // A same-spelled lexical body binding is not evidence of the parameter/body
    // redeclaration represented by this operation. (A body `var` is: lowering
    // copies the parameter value into it, #5452.)
    editor.symbols.items[@backingInt(function_id)].kind = .variable_let;
    try std.testing.expectError(error.InvalidSymbol, editor.renameParameterEnvironmentBinding(parameter_id, "x$1"));
    editor.symbols.items[@backingInt(function_id)].kind = .function_decl;
    editor.scopes.items[scope.toIndex()].subtree_has_direct_eval = true;
    try std.testing.expectError(error.InvalidScope, editor.renameParameterEnvironmentBinding(parameter_id, "x$1"));
    editor.scopes.items[scope.toIndex()].subtree_has_direct_eval = false;
    try editor.renameParameterEnvironmentBinding(parameter_id, "x$1");
    try std.testing.expectEqual(@as(?usize, null), editor.scope_maps.items[scope.toIndex()].get("x"));
    try std.testing.expectEqual(@as(?usize, @backingInt(function_id)), editor.scope_maps.items[body_scope.toIndex()].get("x"));
    try std.testing.expectEqual(@as(?usize, @backingInt(parameter_id)), editor.scope_maps.items[scope.toIndex()].get("x$1"));
    try std.testing.expectEqualStrings("x$1", editor.symbols.items[@backingInt(parameter_id)].synthetic_name);
    try std.testing.expectEqual(count, editor.scopes.items[scope.toIndex()].symbol_count);
    try std.testing.expectEqualDeep(references, editor.references.items[0..references.len]);
    var declaration_count: usize = 0;
    for (editor.references.items) |reference| {
        if (reference.symbol_id == parameter_id and reference.flags.declare) declaration_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), declaration_count);
    try std.testing.expectEqualSlices(?u32, node_ids, editor.symbol_ids.items);
    _ = try editor.finish();
}

// Inline because the test also verifies the private parameter/body owner proof.
test "dynamic-body parameter rename resolves escaped aliases and rejects a wrong-name body owner" {
    for ([_]bool{ false, true }) |poison_body_owner| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const source = "function f(\\u006futer = 0) { var outer = 2, decoy = 3; eval(''); }";
        var scanner = try @import("../lexer/scanner.zig").Scanner.init(allocator, source);
        var parser = @import("../parser/parser.zig").Parser.init(allocator, &scanner);
        parser.configureFromExtension(".js");
        _ = try parser.parse();
        var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(allocator, &parser.ast);
        try analyzer.analyze();
        try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);
        var editor = try SemanticEditor.init(allocator, &parser.ast, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, analyzer.scope_owner_map, analyzer.references.items, analyzer.symbol_ids.items, analyzer.helper_scope_map);

        var parameter_id: SymbolId = .none;
        var body_var_id: SymbolId = .none;
        var decoy_id: SymbolId = .none;
        for (editor.symbols.items, 0..) |symbol, raw| {
            const raw_name = parser.ast.getText(symbol.name);
            if (symbol.kind == .parameter and Scanner.identifierNamesEqual(raw_name, "outer")) parameter_id = @fromBackingInt(@intCast(raw));
            if (symbol.kind != .variable_var) continue;
            if (std.mem.eql(u8, raw_name, "outer")) body_var_id = @fromBackingInt(@intCast(raw));
            if (std.mem.eql(u8, raw_name, "decoy")) decoy_id = @fromBackingInt(@intCast(raw));
        }
        try std.testing.expect(!parameter_id.isNone() and !body_var_id.isNone() and !decoy_id.isNone());
        const parameter_scope = editor.symbols.items[@backingInt(parameter_id)].scope_id;
        const body_scope = editor.parameterBodyFunctionScope(parameter_scope) orelse return error.TestUnexpectedResult;
        try std.testing.expect(editor.scopes.items[body_scope.toIndex()].blocksMangling());
        try std.testing.expectEqual(@as(?usize, @backingInt(body_var_id)), editor.scope_maps.items[body_scope.toIndex()].get("outer"));

        if (poison_body_owner) {
            editor.scope_maps.items[body_scope.toIndex()].getPtr("outer").?.* = @backingInt(decoy_id);
            try std.testing.expectError(error.InvalidScope, editor.renameParameterEnvironmentBindingForDynamicBody(parameter_id, "outer$1"));
            try std.testing.expectEqual(@as(?usize, @backingInt(parameter_id)), editor.scope_maps.items[parameter_scope.toIndex()].get("\\u006futer"));
        } else {
            try editor.renameParameterEnvironmentBindingForDynamicBody(parameter_id, "outer$1");
            try std.testing.expectEqual(@as(?usize, @backingInt(parameter_id)), editor.scope_maps.items[parameter_scope.toIndex()].get("outer$1"));
            try std.testing.expectEqual(@as(?usize, @backingInt(body_var_id)), editor.scope_maps.items[body_scope.toIndex()].get("outer"));
            _ = try editor.finish();
        }
    }
}

test "synthetic declaration, explicit references, move and removal keep stable IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .module, true);
    const block_owner = try ast.addNode(.{
        .tag = .block_statement,
        .span = Span.EMPTY,
        .data = .{ .list = try ast.addNodeList(&.{}) },
    });
    const block = try editor.addScope(root, block_owner, .block, false);
    try std.testing.expectEqual(@as(?u32, @backingInt(block)), editor.scope_owner_map.get(@backingInt(block_owner)));
    try std.testing.expect(editor.scopes.items[block.toIndex()].is_strict);
    const name = try ast.addString("_this");
    const binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const ref_node = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const id = try editor.declare(binding, name, Span.EMPTY, block, .variable_var, 2, 1);
    try std.testing.expectEqual(root, editor.symbols.items[@backingInt(id)].scope_id);
    try editor.addReference(ref_node, id, block, .{ .read = true }, 2, 1);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(id)].reference_count);
    try editor.moveReference(ref_node, root, 3, 0);
    try std.testing.expectEqual(@as(u32, 3), editor.references.items[1].stmt_idx);
    try editor.removeReference(ref_node);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(id)].reference_count);
    try std.testing.expectEqual(@as(?u32, @backingInt(id)), editor.symbol_ids.items[@backingInt(binding)]);
    try std.testing.expectEqual(@as(?u32, null), editor.symbol_ids.items[@backingInt(ref_node)]);
    const result = try editor.finish();
    try std.testing.expectEqual(@as(usize, 2), result.scopes.len);
    try std.testing.expectEqual(@as(?u32, @backingInt(block)), result.scope_owner_map.get(@backingInt(block_owner)));
    try std.testing.expectEqual(@as(usize, 1), result.symbols.items.len);
    try std.testing.expectEqual(@as(usize, 1), result.references.len);
}

test "empty flattened block scope elision reparents children and preserves dynamic lookup flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .module, true);
    const wrapper_owner = try ast.addNode(.{ .tag = .block_statement, .span = Span.EMPTY, .data = .{ .list = try ast.addNodeList(&.{}) } });
    const wrapper = try editor.addScope(root, wrapper_owner, .block, false);
    const child_owner = try ast.addNode(.{ .tag = .block_statement, .span = Span.EMPTY, .data = .{ .list = try ast.addNodeList(&.{}) } });
    const child = try editor.addScope(wrapper, child_owner, .block, false);
    editor.scopes.items[wrapper.toIndex()].subtree_has_direct_eval = true;
    editor.scopes.items[wrapper.toIndex()].subtree_has_with = true;

    const name = try ast.addString("outer");
    const binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const reference = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const id = try editor.declare(binding, name, Span.EMPTY, root, .variable_let, 0, 0);
    try editor.addReference(reference, id, child, .{ .read = true }, 0, 0);

    try std.testing.expect(try editor.elideEmptyGeneratedScopeOwner(wrapper_owner));
    try std.testing.expectEqual(@as(?u32, null), editor.scope_owner_map.get(@backingInt(wrapper_owner)));
    try std.testing.expectEqual(root, editor.scopes.items[child.toIndex()].parent);
    try std.testing.expect(editor.scopes.items[root.toIndex()].subtree_has_direct_eval);
    try std.testing.expect(editor.scopes.items[root.toIndex()].subtree_has_with);
    _ = try editor.finish();
}

test "empty flattened block scope elision refuses a scope with a local binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .module, true);
    const owner = try ast.addNode(.{ .tag = .block_statement, .span = Span.EMPTY, .data = .{ .list = try ast.addNodeList(&.{}) } });
    const scope = try editor.addScope(root, owner, .block, false);
    const name = try ast.addString("local");
    const binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    _ = try editor.declare(binding, name, Span.EMPTY, scope, .variable_let, 0, 0);

    try std.testing.expect(!(try editor.elideEmptyGeneratedScopeOwner(owner)));
    try std.testing.expectEqual(@as(?u32, @backingInt(scope)), editor.scope_owner_map.get(@backingInt(owner)));
}

test "empty flattened block scope elision refuses a stale scope-map entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .module, true);
    const owner = try ast.addNode(.{ .tag = .block_statement, .span = Span.EMPTY, .data = .{ .list = try ast.addNodeList(&.{}) } });
    const scope = try editor.addScope(root, owner, .block, false);
    try editor.scope_maps.items[scope.toIndex()].put(allocator, "stale", 0);

    try std.testing.expect(!(try editor.elideEmptyGeneratedScopeOwner(owner)));
    try std.testing.expectEqual(@as(?u32, @backingInt(scope)), editor.scope_owner_map.get(@backingInt(owner)));
}

test "class self storage relocation preserves identity and rejects occupied target atomically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .module, true);
    const source = try editor.addScope(root, .none, .class_body, true);
    const occupied = try editor.addScope(root, .none, .function, true);
    const destination = try editor.addScope(root, .none, .function, true);
    const name = try ast.addString("C");
    const source_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const duplicate_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const generated_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const id = try editor.declare(source_binding, name, Span.EMPTY, source, .class_decl, 0, 0);
    _ = try editor.declare(duplicate_binding, name, Span.EMPTY, occupied, .function_decl, 0, 0);
    try std.testing.expectError(error.DuplicateBinding, editor.relocateSymbol(id, occupied));
    try std.testing.expectEqual(source, editor.symbols.items[@backingInt(id)].scope_id);
    try std.testing.expectEqual(@as(?usize, @backingInt(id)), editor.scope_maps.items[source.toIndex()].get("C"));
    try editor.reparentScope(source, destination);
    try editor.relocateSymbol(id, destination);
    try editor.attachExistingBinding(generated_binding, id);
    try editor.attachExistingBinding(generated_binding, id);
    try std.testing.expectEqual(destination, editor.symbols.items[@backingInt(id)].scope_id);
    try std.testing.expectEqual(@as(?usize, @backingInt(id)), editor.scope_maps.items[destination.toIndex()].get("C"));
    try std.testing.expectEqual(@as(?usize, null), editor.scope_maps.items[source.toIndex()].get("C"));
    try std.testing.expectEqual(@as(?u32, @backingInt(id)), editor.symbol_ids.items[@backingInt(generated_binding)]);
    _ = try editor.finish();
}

test "same-text bindings relocate under their exact emitted names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .module, true);
    const storage_scope = try editor.addScope(root, .none, .function, false);
    const left_scope = try editor.addScope(storage_scope, .none, .block, false);
    const right_scope = try editor.addScope(storage_scope, .none, .block, false);
    const conflict_scope = try editor.addScope(storage_scope, .none, .block, false);

    const original_name = try ast.addString("_err3");
    const left_source_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = original_name, .data = .{ .string_ref = original_name } });
    const right_source_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = original_name, .data = .{ .string_ref = original_name } });
    const conflict_source_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = original_name, .data = .{ .string_ref = original_name } });
    const left_id = try editor.declare(left_source_binding, original_name, Span.EMPTY, left_scope, .variable_let, 0, 0);
    const right_id = try editor.declare(right_source_binding, original_name, Span.EMPTY, right_scope, .variable_let, 1, 0);
    const conflict_id = try editor.declare(conflict_source_binding, original_name, Span.EMPTY, conflict_scope, .variable_let, 2, 0);
    try std.testing.expect(left_id != right_id and right_id != conflict_id and left_id != conflict_id);

    const left_name = try ast.addString("_err3$4");
    const right_name = try ast.addString("_err3$6");
    const left_output = try ast.addNode(.{ .tag = .binding_identifier, .span = left_name, .data = .{ .string_ref = left_name } });
    const right_output = try ast.addNode(.{ .tag = .binding_identifier, .span = right_name, .data = .{ .string_ref = right_name } });
    editor.references.clearRetainingCapacity(); // model a lowering that removed the source declaration row
    try editor.relocateSymbolAs(left_id, storage_scope, left_output);
    try editor.relocateSymbolAs(right_id, storage_scope, right_output);

    // Force the AST string table to move after relocation. Scope-map keys must
    // remain valid even though the output binding spans still use table offsets.
    for (0..1024) |_| _ = try ast.addString("_relocation_growth");

    try std.testing.expectEqual(@as(?usize, @backingInt(left_id)), editor.scope_maps.items[storage_scope.toIndex()].get("_err3$4"));
    try std.testing.expectEqual(@as(?usize, @backingInt(right_id)), editor.scope_maps.items[storage_scope.toIndex()].get("_err3$6"));
    try std.testing.expectEqual(@as(?usize, null), editor.scope_maps.items[left_scope.toIndex()].get("_err3"));
    try std.testing.expectEqualStrings("_err3$4", editor.symbols.items[@backingInt(left_id)].nameText(ast.source));
    try std.testing.expectEqualStrings("_err3$6", editor.symbols.items[@backingInt(right_id)].nameText(ast.source));
    try std.testing.expectEqual(@as(?u32, @backingInt(left_id)), editor.symbol_ids.items[@backingInt(left_output)]);
    try std.testing.expectEqual(@as(?u32, @backingInt(right_id)), editor.symbol_ids.items[@backingInt(right_output)]);
    try std.testing.expectEqual(@as(usize, 2), editor.references.items.len);
    for (editor.references.items) |reference| {
        try std.testing.expect(reference.flags.declare and reference.node_index.isNone());
        try std.testing.expectEqual(storage_scope, reference.scope_id);
    }

    const conflict_output = try ast.addNode(.{ .tag = .binding_identifier, .span = left_name, .data = .{ .string_ref = left_name } });
    try std.testing.expectError(error.DuplicateBinding, editor.relocateSymbolAs(conflict_id, storage_scope, conflict_output));
    try std.testing.expectEqual(conflict_scope, editor.symbols.items[@backingInt(conflict_id)].scope_id);
    try std.testing.expectEqual(@as(?usize, @backingInt(conflict_id)), editor.scope_maps.items[conflict_scope.toIndex()].get("_err3"));
    try std.testing.expectEqual(@as(?usize, @backingInt(left_id)), editor.scope_maps.items[storage_scope.toIndex()].get("_err3$4"));
    try std.testing.expectEqual(@as(u16, 2), editor.scopes.items[storage_scope.toIndex()].symbol_count);
    _ = try editor.finish();
}

test "relocateSymbolAs moves declaration reference with emitted binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "x");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();

    const root = try editor.addScope(.none, .none, .module, true);
    const source_scope = try editor.addScope(root, .none, .block, false);
    const target_scope = try editor.addScope(root, .none, .function, false);
    const original_name = try ast.addString("original");
    const source_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = original_name, .data = .{ .string_ref = original_name } });
    const source_name_span = Span{ .start = 0, .end = 1 };
    const output_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = source_name_span, .data = .{ .string_ref = source_name_span } });
    const id = try editor.declare(source_binding, original_name, Span.EMPTY, source_scope, .variable_let, 0, 0);

    try editor.relocateSymbolAs(id, target_scope, output_binding);

    try std.testing.expectEqual(target_scope, editor.symbols.items[@backingInt(id)].scope_id);
    try std.testing.expectEqual(target_scope, editor.references.items[0].scope_id);
    try std.testing.expectEqualStrings("x", editor.symbols.items[@backingInt(id)].synthetic_name);
    try std.testing.expectEqual(@as(?usize, @backingInt(id)), editor.scope_maps.items[target_scope.toIndex()].get("x"));
    try std.testing.expectEqual(@as(?u32, @backingInt(id)), editor.symbol_ids.items[@backingInt(output_binding)]);
    _ = try editor.finish();
}

test "relocateSymbolAs rejects invalid emitted name spans without changing bindings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "x");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();

    const root = try editor.addScope(.none, .none, .module, true);
    const target_scope = try editor.addScope(root, .none, .function, false);
    const source_scope = try editor.addScope(target_scope, .none, .block, false);
    const original_name = try ast.addString("original");
    const source_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = original_name, .data = .{ .string_ref = original_name } });
    const id = try editor.declare(source_binding, original_name, Span.EMPTY, source_scope, .variable_let, 0, 0);

    const invalid_spans = [_]Span{
        .{ .start = 0, .end = 2 },
        .{ .start = 0, .end = 0 },
        .{ .start = Ast.STRING_TABLE_BIT, .end = 1 },
    };
    for (invalid_spans) |invalid_span| {
        const output_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = invalid_span, .data = .{ .string_ref = invalid_span } });
        const prior_symbol_id_len = editor.symbol_ids.items.len;
        try std.testing.expectError(error.InvalidNode, editor.relocateSymbolAs(id, target_scope, output_binding));
        try std.testing.expectEqual(prior_symbol_id_len, editor.symbol_ids.items.len);
    }

    try std.testing.expectEqual(source_scope, editor.symbols.items[@backingInt(id)].scope_id);
    try std.testing.expectEqual(@as(?usize, @backingInt(id)), editor.scope_maps.items[source_scope.toIndex()].get("original"));
    try std.testing.expectEqual(@as(?usize, null), editor.scope_maps.items[target_scope.toIndex()].get("x"));
    _ = try editor.finish();
}

fn makeLongEscapedIdentifier(
    allocator: std.mem.Allocator,
    len: usize,
    escaped_index: usize,
    braced_escape: bool,
) !struct { plain: []u8, escaped: []u8, other: []u8 } {
    const plain = try allocator.alloc(u8, len);
    @memset(plain, 'a');
    const other = try allocator.dupe(u8, plain);
    other[len - 1] = 'b';
    const escaped = if (braced_escape)
        try std.fmt.allocPrint(allocator, "{s}\\u{{61}}{s}", .{ plain[0..escaped_index], plain[escaped_index + 1 ..] })
    else
        try std.fmt.allocPrint(allocator, "{s}\\u0061{s}", .{ plain[0..escaped_index], plain[escaped_index + 1 ..] });
    return .{ .plain = plain, .escaped = escaped, .other = other };
}

fn longEscapedCaseLength(case_index: usize) usize {
    const lengths = [_]usize{ 255, 256, 257, 258, 263, 311, 511, 1024, 4096, 8192 };
    return lengths[case_index];
}

fn longEscapedCaseIndex(case_index: usize, len: usize) usize {
    return switch (case_index) {
        0 => 0,
        1 => len - 1,
        2 => len / 2,
        3 => 1,
        4 => len - 2,
        5 => 127,
        6 => 255,
        7 => 512,
        8 => 2048,
        else => len - 1,
    };
}

test "SemanticEditor moves ten long escaped decoded aliases with the same SymbolId" {
    const Parser = @import("../parser/parser.zig").Parser;
    const SemanticAnalyzer = @import("analyzer.zig").SemanticAnalyzer;
    var failures: usize = 0;
    for (0..10) |case_index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const len = longEscapedCaseLength(case_index);
        const identifier = try makeLongEscapedIdentifier(allocator, len, longEscapedCaseIndex(case_index, len), case_index % 2 == 1);
        const source = try std.fmt.allocPrint(allocator, "let {s}=1; let {s}=2;", .{ identifier.escaped, identifier.other });
        var scanner = try Scanner.init(allocator, source);
        var parser = Parser.init(allocator, &scanner);
        parser.configureFromExtension(".js");
        _ = try parser.parse();
        try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
        var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
        try analyzer.analyze();
        try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);
        var editor = try SemanticEditor.init(
            allocator,
            &parser.ast,
            analyzer.symbols.items,
            analyzer.scopes.items,
            analyzer.scope_maps.items,
            analyzer.scope_owner_map,
            analyzer.references.items,
            analyzer.symbol_ids.items,
            analyzer.helper_scope_map,
        );

        var escaped_id: ?SymbolId = null;
        var other_id: ?SymbolId = null;
        for (parser.ast.nodes.items, 0..) |node, raw| {
            if (node.tag != .binding_identifier) continue;
            const spelling = parser.ast.getText(node.span);
            if (std.mem.eql(u8, spelling, identifier.escaped)) {
                escaped_id = @fromBackingInt(editor.symbol_ids.items[raw] orelse return error.MissingEscapedBindingId);
            } else if (std.mem.eql(u8, spelling, identifier.other)) {
                other_id = @fromBackingInt(editor.symbol_ids.items[raw] orelse return error.MissingOtherBindingId);
            }
        }
        const moved = escaped_id orelse return error.MissingEscapedBinding;
        const untouched = other_id orelse return error.MissingOtherBinding;
        if (moved == untouched) failures += 1;
        const old_scope = editor.symbols.items[@backingInt(moved)].scope_id;
        const target_scope = try editor.addScope(old_scope, .none, .function, false);
        if (editor.scope_maps.items[old_scope.toIndex()].get(identifier.plain) != @as(?usize, @backingInt(moved))) failures += 1;
        try editor.moveSymbolToScope(moved, target_scope);
        if (editor.scope_maps.items[old_scope.toIndex()].get(identifier.plain) != null) failures += 1;
        if (editor.scope_maps.items[target_scope.toIndex()].get(identifier.plain) != @as(?usize, @backingInt(moved))) failures += 1;
        if (editor.scope_maps.items[old_scope.toIndex()].get(identifier.other) != @as(?usize, @backingInt(untouched))) failures += 1;
        if (editor.scope_maps.items[target_scope.toIndex()].get(identifier.other) != null) failures += 1;
        if (editor.symbols.items[@backingInt(moved)].scope_id != target_scope) failures += 1;
        _ = try editor.finish();
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "SemanticEditor does not move a long escaped alias owned by another SymbolId" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const identifier = try makeLongEscapedIdentifier(allocator, 311, 203, true);
    var ast = Ast.init(allocator, "");
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    const root = try editor.addScope(.none, .none, .module, true);
    const source_scope = try editor.addScope(root, .none, .block, false);
    const foreign_scope = try editor.addScope(root, .none, .block, false);
    const target_scope = try editor.addScope(root, .none, .function, false);
    const escaped_name = try ast.addString(identifier.escaped);
    const escaped_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = escaped_name, .data = .{ .string_ref = escaped_name } });
    const moved_id = try editor.declare(escaped_binding, escaped_name, Span.EMPTY, source_scope, .variable_let, 0, 0);
    const foreign_name = try ast.addString("foreign");
    const foreign_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = foreign_name, .data = .{ .string_ref = foreign_name } });
    const foreign_id = try editor.declare(foreign_binding, foreign_name, Span.EMPTY, foreign_scope, .variable_let, 1, 0);
    try editor.scope_maps.items[source_scope.toIndex()].put(allocator, identifier.plain, @backingInt(foreign_id));

    try editor.moveSymbolToScope(moved_id, target_scope);

    try std.testing.expectEqual(@as(?usize, @backingInt(foreign_id)), editor.scope_maps.items[source_scope.toIndex()].get(identifier.plain));
    try std.testing.expectEqual(@as(?usize, null), editor.scope_maps.items[target_scope.toIndex()].get(identifier.plain));
    try std.testing.expectEqual(@as(?usize, @backingInt(moved_id)), editor.scope_maps.items[target_scope.toIndex()].get(identifier.escaped));
}

test "relocateSymbolAs transfers ten long escaped decoded aliases with the same SymbolId" {
    var failures: usize = 0;
    for (0..10) |case_index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const len = longEscapedCaseLength(case_index);
        const identifier = try makeLongEscapedIdentifier(allocator, len, longEscapedCaseIndex(case_index, len), case_index % 2 == 1);
        var ast = Ast.init(allocator, "");
        var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
        const root = try editor.addScope(.none, .none, .module, true);
        const source_scope = try editor.addScope(root, .none, .block, false);
        const target_scope = try editor.addScope(root, .none, .function, false);
        const source_name = try ast.addString(identifier.escaped);
        const source_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = source_name, .data = .{ .string_ref = source_name } });
        const id = try editor.declare(source_binding, source_name, Span.EMPTY, source_scope, .variable_let, 0, 0);
        try editor.scope_maps.items[source_scope.toIndex()].put(allocator, identifier.plain, @backingInt(id));
        const output_name = try ast.addString(identifier.escaped);
        const output_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = output_name, .data = .{ .string_ref = output_name } });

        try editor.relocateSymbolAs(id, target_scope, output_binding);

        if (editor.scope_maps.items[source_scope.toIndex()].get(identifier.escaped) != null) failures += 1;
        if (editor.scope_maps.items[source_scope.toIndex()].get(identifier.plain) != null) failures += 1;
        if (editor.scope_maps.items[target_scope.toIndex()].get(identifier.escaped) != @as(?usize, @backingInt(id))) failures += 1;
        if (editor.scope_maps.items[target_scope.toIndex()].get(identifier.plain) != @as(?usize, @backingInt(id))) failures += 1;
        if (editor.symbols.items[@backingInt(id)].scope_id != target_scope) failures += 1;
        _ = try editor.finish();
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "parameter rename removes ten long escaped decoded aliases with the same SymbolId" {
    var failures: usize = 0;
    for (0..10) |case_index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const len = longEscapedCaseLength(case_index);
        const identifier = try makeLongEscapedIdentifier(allocator, len, longEscapedCaseIndex(case_index, len), case_index % 2 == 1);
        var ast = Ast.init(allocator, "");
        var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
        const root = try editor.addScope(.none, .none, .module, true);
        const function_scope = try editor.addScope(root, .none, .function, false);
        const name = try ast.addString(identifier.escaped);
        const binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
        const id = try editor.declare(binding, name, Span.EMPTY, function_scope, .parameter, 0, 0);
        try editor.scope_maps.items[function_scope.toIndex()].put(allocator, identifier.plain, @backingInt(id));
        const output_name = try std.fmt.allocPrint(allocator, "parameter{d}", .{case_index});

        try editor.renameParameterEnvironmentBinding(id, output_name);

        if (editor.scope_maps.items[function_scope.toIndex()].get(identifier.escaped) != null) failures += 1;
        if (editor.scope_maps.items[function_scope.toIndex()].get(identifier.plain) != null) failures += 1;
        if (editor.scope_maps.items[function_scope.toIndex()].get(output_name) != @as(?usize, @backingInt(id))) failures += 1;
        if (!std.mem.eql(u8, editor.symbols.items[@backingInt(id)].synthetic_name, output_name)) failures += 1;
        _ = try editor.finish();
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "dead const removal clears ten long escaped decoded aliases with the same SymbolId" {
    const Parser = @import("../parser/parser.zig").Parser;
    const SemanticAnalyzer = @import("analyzer.zig").SemanticAnalyzer;
    var failures: usize = 0;
    for (0..10) |case_index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const len = longEscapedCaseLength(case_index);
        const identifier = try makeLongEscapedIdentifier(allocator, len, longEscapedCaseIndex(case_index, len), case_index % 2 == 1);
        const source = try std.fmt.allocPrint(allocator, "const {s}=1;", .{identifier.escaped});
        var scanner = try Scanner.init(allocator, source);
        var parser = Parser.init(allocator, &scanner);
        parser.configureFromExtension(".js");
        parser.is_module = true;
        const root = try parser.parse();
        var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
        analyzer.is_module = true;
        analyzer.enable_stmt_info = true;
        analyzer.enable_exact_declaration_anchors = true;
        try analyzer.analyze();
        var editor = try SemanticEditor.init(
            allocator,
            &parser.ast,
            analyzer.symbols.items,
            analyzer.scopes.items,
            analyzer.scope_maps.items,
            analyzer.scope_owner_map,
            analyzer.references.items,
            analyzer.symbol_ids.items,
            analyzer.helper_scope_map,
        );
        const binding = for (parser.ast.nodes.items, 0..) |node, raw| {
            if (node.tag == .binding_identifier and std.mem.eql(u8, parser.ast.getText(node.span), identifier.escaped))
                break @as(NodeIndex, @fromBackingInt(@intCast(raw)));
        } else return error.MissingLongEscapedBinding;
        const symbol_raw = editor.symbol_ids.items[@backingInt(binding)] orelse return error.MissingLongEscapedBindingId;
        const id: SymbolId = @fromBackingInt(symbol_raw);
        const scope = editor.symbols.items[symbol_raw].scope_id;
        if (editor.scope_maps.items[scope.toIndex()].get(identifier.plain) != @as(?usize, symbol_raw)) failures += 1;
        parser.ast.nodes.items[@backingInt(root)].data.list.len = 0;
        var reachable = try std.DynamicBitSet.initEmpty(allocator, parser.ast.nodes.items.len);

        const removed = try editor.removeUnreachableLocalConstDeclaration(binding, &reachable);

        if (removed != id) failures += 1;
        if (editor.scope_maps.items[scope.toIndex()].get(identifier.escaped) != null) failures += 1;
        if (editor.scope_maps.items[scope.toIndex()].get(identifier.plain) != null) failures += 1;
        if (editor.symbol_ids.items[@backingInt(binding)] != null) failures += 1;
        if (editor.scopes.items[scope.toIndex()].symbol_count != 0) failures += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "splitBindingIdentity reuses a same-scope var for ten long escaped spellings" {
    var failures: usize = 0;
    for (0..10) |case_index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const len = longEscapedCaseLength(case_index);
        const identifier = try makeLongEscapedIdentifier(allocator, len, longEscapedCaseIndex(case_index, len), case_index % 2 == 1);
        var ast = Ast.init(allocator, "");
        var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
        const root = try editor.addScope(.none, .none, .module, true);
        const function_scope = try editor.addScope(root, .none, .function, false);
        const block_scope = try editor.addScope(function_scope, .none, .block, false);
        const name = try ast.addString(identifier.plain);
        const existing_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
        const other_name = try ast.addString(identifier.other);
        const other_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = other_name, .data = .{ .string_ref = other_name } });
        const source_name = try ast.addString("source");
        const source_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = source_name, .data = .{ .string_ref = source_name } });
        const output_name = try ast.addString(identifier.escaped);
        const output_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = output_name, .data = .{ .string_ref = output_name } });
        const existing_id = try editor.declare(existing_binding, name, Span.EMPTY, function_scope, .variable_var, 0, 0);
        const other_id = try editor.declare(other_binding, other_name, Span.EMPTY, function_scope, .variable_var, 1, 0);
        const source_id = try editor.declare(source_binding, source_name, Span.EMPTY, block_scope, .variable_const, 1, 0);

        const split_id = try editor.splitBindingIdentity(output_binding, source_id, block_scope, .variable_var, Span.EMPTY);

        if (existing_id != split_id) failures += 1;
        if (editor.symbol_ids.items[@backingInt(output_binding)] != @as(?u32, @backingInt(existing_id))) failures += 1;
        if (editor.scope_maps.items[function_scope.toIndex()].get(identifier.plain) != @as(?usize, @backingInt(existing_id))) failures += 1;
        if (editor.scope_maps.items[function_scope.toIndex()].get(identifier.other) != @as(?usize, @backingInt(other_id))) failures += 1;
        if (editor.scope_maps.items[function_scope.toIndex()].get(identifier.escaped) != null) failures += 1;
        if (split_id == other_id) failures += 1;
        if (editor.symbols.items.len != 3) failures += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "splitBindingIdentity reuses a same-scope var declaration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .module, true);
    const function_scope = try editor.addScope(root, .none, .function, false);
    const block_scope = try editor.addScope(function_scope, .none, .block, false);
    const name = try ast.addString("_d");
    const existing_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const source_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const output_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const existing_id = try editor.declare(existing_binding, name, Span.EMPTY, function_scope, .variable_var, 0, 0);
    const source_id = try editor.declare(source_binding, name, Span.EMPTY, block_scope, .variable_const, 1, 0);

    const split_id = try editor.splitBindingIdentity(output_binding, source_id, block_scope, .variable_var, Span.EMPTY);

    try std.testing.expectEqual(existing_id, split_id);
    try std.testing.expectEqual(@as(?u32, @backingInt(existing_id)), editor.symbol_ids.items[@backingInt(output_binding)]);
    try std.testing.expectEqual(@as(?usize, @backingInt(existing_id)), editor.scope_maps.items[function_scope.toIndex()].get("_d"));
    try std.testing.expectEqual(function_scope, editor.symbols.items[@backingInt(existing_id)].scope_id);
    _ = try editor.finish();
}

test "relocateSymbolAs accepts a source-backed emitted binding name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "_err3$4");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .module, true);
    const source_scope = try editor.addScope(root, .none, .block, false);
    const storage_scope = try editor.addScope(root, .none, .function, false);
    const source_name = try ast.addString("_err3");
    const source_binding = try ast.addNode(.{
        .tag = .binding_identifier,
        .span = source_name,
        .data = .{ .string_ref = source_name },
    });
    const id = try editor.declare(source_binding, source_name, Span.EMPTY, source_scope, .variable_let, 0, 0);
    const output_name: Span = .{ .start = 0, .end = 7 };
    const output_binding = try ast.addNode(.{
        .tag = .binding_identifier,
        .span = output_name,
        .data = .{ .string_ref = output_name },
    });

    try editor.relocateSymbolAs(id, storage_scope, output_binding);

    try std.testing.expectEqual(storage_scope, editor.symbols.items[@backingInt(id)].scope_id);
    try std.testing.expectEqual(@as(?usize, @backingInt(id)), editor.scope_maps.items[storage_scope.toIndex()].get("_err3$4"));
    try std.testing.expectEqual(@as(?usize, null), editor.scope_maps.items[source_scope.toIndex()].get("_err3"));
    try std.testing.expectEqual(@as(?u32, @backingInt(id)), editor.symbol_ids.items[@backingInt(output_binding)]);
    try std.testing.expectEqualStrings("_err3$4", editor.symbols.items[@backingInt(id)].nameText(ast.source));
    _ = try editor.finish();
}

test "existing facade symbols receive one declaration row when lowered to bindings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();

    const root = try editor.addScope(.none, .none, .module, true);
    const name = try ast.addString("_default");
    const binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const id = try editor.declare(binding, name, Span.EMPTY, root, .variable_const, Reference.NO_STMT, Reference.NO_STMT);
    editor.references.clearRetainingCapacity(); // analyzer facade without stmt-info declaration evidence

    try editor.ensureDeclaration(id, root);
    try editor.ensureDeclaration(id, root);
    try std.testing.expectEqual(@as(usize, 1), editor.references.items.len);
    try std.testing.expect(editor.references.items[0].node_index.isNone());
    try std.testing.expectEqual(id, editor.references.items[0].symbol_id);
    try std.testing.expect(editor.references.items[0].flags.declare);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(id)].reference_count);
}

test "same provisional name in separate scopes never shares a symbol" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .module, true);
    const left = try editor.addScope(root, .none, .function, false);
    const right = try editor.addScope(root, .none, .function, false);
    const name = try ast.addString("_this");
    const left_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const right_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const left_ref = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const right_ref = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const left_id = try editor.declare(left_binding, name, Span.EMPTY, left, .variable_var, 0, 0);
    const right_id = try editor.declare(right_binding, name, Span.EMPTY, right, .variable_var, 1, 0);
    try std.testing.expect(left_id != right_id);
    try editor.addReference(left_ref, left_id, left, .{ .read = true }, 0, 0);
    try editor.addReference(right_ref, right_id, right, .{ .read = true }, 1, 0);
    const wrong_ref = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    try std.testing.expectError(error.InvalidScope, editor.addReference(wrong_ref, left_id, right, .{ .read = true }, 1, 0));
    try std.testing.expectError(error.InvalidScope, editor.moveReference(left_ref, right, 1, 0));
    try std.testing.expectEqual(@as(?u32, @backingInt(left_id)), editor.symbol_ids.items[@backingInt(left_ref)]);
    try std.testing.expectEqual(@as(?u32, @backingInt(right_id)), editor.symbol_ids.items[@backingInt(right_ref)]);
    try std.testing.expectError(error.DuplicateBinding, editor.declare(
        try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } }),
        name,
        Span.EMPTY,
        left,
        .variable_var,
        0,
        1,
    ));
}

test "relocate reference crosses sibling scopes with one final visibility check" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);

    const root = try editor.addScope(.none, .none, .module, true);
    const header = try editor.addScope(root, .none, .block, false);
    const generated_fn = try editor.addScope(root, .none, .function, false);
    const name = try ast.addString("index");
    const header_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const param_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const ref = try ast.addNode(.{ .tag = .assignment_target_identifier, .span = name, .data = .{ .string_ref = name } });
    const header_id = try editor.declare(header_binding, name, Span.EMPTY, header, .variable_let, 1, 0);
    const param_id = try editor.declare(param_binding, name, Span.EMPTY, generated_fn, .parameter, 1, 0);
    try editor.addReference(ref, header_id, header, .{ .read = true, .write = true }, 2, 3);

    try std.testing.expectError(error.InvalidScope, editor.moveReference(ref, generated_fn, 4, 5));
    try std.testing.expectError(error.InvalidScope, editor.rebindReference(ref, param_id));
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(header_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(header_id)].write_count);
    try editor.relocateReference(ref, generated_fn, param_id, 4, 5);

    const ref_i = editor.reference_index.get(@backingInt(ref)).?;
    const relocated = editor.references.items[ref_i];
    try std.testing.expectEqual(generated_fn, relocated.scope_id);
    try std.testing.expectEqual(param_id, relocated.symbol_id);
    try std.testing.expectEqual(@as(u32, 4), relocated.stmt_idx);
    try std.testing.expectEqual(@as(u32, 5), relocated.scope_stmt_idx);
    try std.testing.expect(relocated.flags.read and relocated.flags.write);
    try std.testing.expectEqual(@as(?u32, @backingInt(param_id)), editor.symbol_ids.items[@backingInt(ref)]);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(header_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(header_id)].write_count);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(param_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(param_id)].write_count);

    try editor.relocateReference(ref, generated_fn, param_id, 4, 5);
    try std.testing.expectEqualDeep(relocated, editor.references.items[ref_i]);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(param_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(param_id)].write_count);
    try editor.removeReference(ref);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(param_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(param_id)].write_count);
    try std.testing.expectEqual(@as(?u32, null), editor.symbol_ids.items[@backingInt(ref)]);
    try std.testing.expect(editor.reference_index.get(@backingInt(ref)) == null);
}

test "relocate reference after reparenting restores final visibility" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);

    const root = try editor.addScope(.none, .none, .module, true);
    const header = try editor.addScope(root, .none, .block, false);
    const body = try editor.addScope(header, .none, .block, false);
    const generated_fn = try editor.addScope(root, .none, .function, false);
    const name = try ast.addString("index");
    const binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const param = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const ref = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const header_id = try editor.declare(binding, name, Span.EMPTY, header, .variable_let, 0, 0);
    const param_id = try editor.declare(param, name, Span.EMPTY, generated_fn, .parameter, 0, 0);
    try editor.addReference(ref, header_id, body, .{ .read = true }, 1, 1);

    try editor.reparentScope(body, generated_fn);
    try std.testing.expectError(error.InvalidScope, editor.finish());
    try editor.relocateReference(ref, body, param_id, Reference.NO_STMT, Reference.NO_STMT);
    const result = try editor.finish();
    try std.testing.expectEqual(@as(?u32, @backingInt(param_id)), result.symbol_ids[@backingInt(ref)]);
    try std.testing.expectEqual(@as(u32, 0), result.symbols.items[@backingInt(header_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 1), result.symbols.items[@backingInt(param_id)].reference_count);
}

test "failed relocation leaves references symbols counts and index intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);

    const root = try editor.addScope(.none, .none, .module, true);
    const left = try editor.addScope(root, .none, .block, false);
    const right = try editor.addScope(root, .none, .function, false);
    const other = try editor.addScope(root, .none, .function, false);
    const name = try ast.addString("value");
    const binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const right_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const other_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const ref = try ast.addNode(.{ .tag = .assignment_target_identifier, .span = name, .data = .{ .string_ref = name } });
    const later = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const missing = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const invalid_node = try ast.addNode(.{ .tag = .null_literal, .span = Span.EMPTY, .data = .{ .none = 0 } });
    const left_id = try editor.declare(binding, name, Span.EMPTY, left, .variable_let, 0, 0);
    const right_id = try editor.declare(right_binding, name, Span.EMPTY, right, .parameter, 0, 0);
    const other_id = try editor.declare(other_binding, name, Span.EMPTY, other, .parameter, 0, 0);
    try editor.addReference(ref, left_id, left, .{ .read = true, .write = true }, 1, 2);
    try editor.addReference(later, left_id, left, .{ .read = true }, 3, 4);
    try editor.ensureReferenceIndex();
    const old_index = editor.reference_index.get(@backingInt(ref)).?;
    const before = editor.references.items[old_index];

    try std.testing.expectError(error.InvalidScope, editor.relocateReference(ref, .none, right_id, 8, 9));
    try std.testing.expectError(error.InvalidSymbol, editor.relocateReference(ref, right, .none, 8, 9));
    try std.testing.expectError(error.InvalidScope, editor.relocateReference(ref, right, other_id, 8, 9));
    try std.testing.expectError(error.InvalidNode, editor.relocateReference(binding, right, right_id, 8, 9));
    try std.testing.expectError(error.InvalidNode, editor.relocateReference(invalid_node, right, right_id, 8, 9));
    try std.testing.expectError(error.ReferenceNotFound, editor.relocateReference(missing, right, right_id, 8, 9));
    try std.testing.expectEqualDeep(before, editor.references.items[old_index]);
    try std.testing.expectEqual(@as(?u32, @backingInt(left_id)), editor.symbol_ids.items[@backingInt(ref)]);
    try std.testing.expectEqual(@as(u32, 2), editor.symbols.items[@backingInt(left_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(left_id)].write_count);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(right_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(other_id)].reference_count);
    try std.testing.expectEqual(old_index, editor.reference_index.get(@backingInt(ref)).?);

    editor.references.items[old_index].flags = .{ .declare = true };
    try std.testing.expectError(error.InvalidNode, editor.relocateReference(ref, right, right_id, 8, 9));
    editor.references.items[old_index].flags = .{};
    try std.testing.expectError(error.InvalidNode, editor.relocateReference(ref, right, right_id, 8, 9));
    editor.references.items[old_index].flags = before.flags;
    editor.references.items[old_index].scope_id = .none;
    try std.testing.expectError(error.InvalidScope, editor.relocateReference(ref, right, right_id, 8, 9));
    editor.references.items[old_index].scope_id = before.scope_id;
    editor.symbol_ids.items[@backingInt(ref)] = @backingInt(other_id);
    try std.testing.expectError(error.InvalidSymbol, editor.relocateReference(ref, right, right_id, 8, 9));
    editor.symbol_ids.items[@backingInt(ref)] = @backingInt(left_id);
    editor.symbols.items[@backingInt(right_id)].write_count = std.math.maxInt(u32);
    try std.testing.expectError(error.InvalidSymbol, editor.relocateReference(ref, right, right_id, 8, 9));
    editor.symbols.items[@backingInt(right_id)].write_count = 0;
    try std.testing.expectEqualDeep(before, editor.references.items[old_index]);
    try std.testing.expectEqual(@as(u32, 2), editor.symbols.items[@backingInt(left_id)].reference_count);

    try editor.removeReference(ref);
    const later_i = editor.reference_index.get(@backingInt(later)).?;
    try std.testing.expectEqual(later, editor.references.items[later_i].node_index);
    try editor.relocateReference(later, right, right_id, 10, 11);
    try std.testing.expectEqual(@as(?u32, @backingInt(right_id)), editor.symbol_ids.items[@backingInt(later)]);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(left_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(right_id)].reference_count);
}

test "relocate type references without adding value counts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);

    const root = try editor.addScope(.none, .none, .module, true);
    const left = try editor.addScope(root, .none, .block, false);
    const right = try editor.addScope(root, .none, .function, false);
    const name = try ast.addString("TypeName");
    const left_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const right_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const type_ref = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const query_ref = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const left_id = try editor.declare(left_binding, name, Span.EMPTY, left, .variable_let, 0, 0);
    const right_id = try editor.declare(right_binding, name, Span.EMPTY, right, .parameter, 0, 0);
    const type_flags: ReferenceFlags = .{ .read = true, .type_context = true };
    const query_flags: ReferenceFlags = .{ .read = true, .value_as_type = true };
    try editor.addReference(type_ref, left_id, left, type_flags, 1, 2);
    try editor.addReference(query_ref, left_id, left, query_flags, 3, 4);

    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(left_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(left_id)].write_count);
    try editor.relocateReference(type_ref, right, right_id, 5, 6);
    try editor.relocateReference(query_ref, right, right_id, 7, 8);

    const relocated_type = editor.references.items[editor.reference_index.get(@backingInt(type_ref)).?];
    const relocated_query = editor.references.items[editor.reference_index.get(@backingInt(query_ref)).?];
    try std.testing.expectEqual(right, relocated_type.scope_id);
    try std.testing.expectEqual(right_id, relocated_type.symbol_id);
    try std.testing.expectEqual(@as(u32, 5), relocated_type.stmt_idx);
    try std.testing.expectEqual(@as(u32, 6), relocated_type.scope_stmt_idx);
    try std.testing.expectEqualDeep(type_flags, relocated_type.flags);
    try std.testing.expect(!relocated_type.isValueUse());
    try std.testing.expectEqual(right, relocated_query.scope_id);
    try std.testing.expectEqual(right_id, relocated_query.symbol_id);
    try std.testing.expectEqual(@as(u32, 7), relocated_query.stmt_idx);
    try std.testing.expectEqual(@as(u32, 8), relocated_query.scope_stmt_idx);
    try std.testing.expectEqualDeep(query_flags, relocated_query.flags);
    try std.testing.expect(!relocated_query.isValueUse());
    try std.testing.expectEqual(@as(?u32, @backingInt(right_id)), editor.symbol_ids.items[@backingInt(type_ref)]);
    try std.testing.expectEqual(@as(?u32, @backingInt(right_id)), editor.symbol_ids.items[@backingInt(query_ref)]);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(left_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(left_id)].write_count);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(right_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(right_id)].write_count);
}

test "helper import remains isolated from a user binding with the same name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .module, true);
    const name = try ast.addString("__extends");
    const user_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const helper_local = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const helper_call = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const user_id = try editor.declare(user_binding, name, Span.EMPTY, root, .variable_const, 0, 0);
    const helper_id = try editor.declareHelperImport(helper_local, name, Span.EMPTY, root);
    try std.testing.expect(user_id != helper_id);
    try std.testing.expectEqual(@as(?usize, @backingInt(user_id)), editor.scope_maps.items[root.toIndex()].get("__extends"));
    try std.testing.expectEqual(@as(?usize, @backingInt(helper_id)), editor.helper_scope_map.get("__extends"));
    try editor.addReference(helper_call, helper_id, root, .{ .read = true }, 0, 0);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(user_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(helper_id)].reference_count);
    const result = try editor.finish();
    try std.testing.expectEqual(@as(?usize, @backingInt(helper_id)), result.helper_scope_map.get("__extends"));
}

test "reparenting a scope requires captured references to be rebound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .global, false);
    const outer = try editor.addScope(root, .none, .block, false);
    const generated_fn = try editor.addScope(root, .none, .function, true);
    const body = try editor.addScope(outer, .none, .block, false);
    const nested = try editor.addScope(body, .none, .function, false);
    const name = try ast.addString("captured");
    const outer_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const param_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const ref = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const outer_id = try editor.declare(outer_binding, name, Span.EMPTY, outer, .variable_let, 0, 0);
    const param_id = try editor.declare(param_binding, name, Span.EMPTY, generated_fn, .parameter, 0, 0);
    try editor.addReference(ref, outer_id, nested, .{ .read = true }, 0, 0);
    editor.scopes.items[body.toIndex()].subtree_has_direct_eval = true;
    editor.scopes.items[body.toIndex()].subtree_has_with = true;
    editor.scopes.items[outer.toIndex()].subtree_has_direct_eval = true;
    editor.scopes.items[outer.toIndex()].subtree_has_with = true;
    try editor.reparentScope(body, generated_fn);
    try std.testing.expectEqual(generated_fn, editor.scopes.items[body.toIndex()].parent);
    try std.testing.expect(editor.scopes.items[body.toIndex()].is_strict);
    try std.testing.expect(editor.scopes.items[nested.toIndex()].is_strict);
    try std.testing.expect(editor.scopes.items[generated_fn.toIndex()].blocksMangling());
    try std.testing.expect(editor.scopes.items[outer.toIndex()].blocksMangling());
    try std.testing.expectError(error.InvalidScope, editor.reparentScope(generated_fn, nested));
    try std.testing.expectError(error.InvalidScope, editor.reparentScope(root, generated_fn));
    try std.testing.expectError(error.InvalidScope, editor.finish());
    try editor.rebindReference(ref, param_id);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(outer_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(param_id)].reference_count);
    const result = try editor.finish();
    try std.testing.expectEqual(@as(?u32, @backingInt(param_id)), result.symbol_ids[@backingInt(ref)]);
}

test "JSX identifier references can be rebound and relocated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();

    const root = try editor.addScope(.none, .none, .module, true);
    const child = try editor.addScope(root, .none, .function, false);
    const name = try ast.addString("Component");
    const renamed_name = try ast.addString("RenamedComponent");
    const first_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const second_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = renamed_name, .data = .{ .string_ref = renamed_name } });
    const jsx_ref = try ast.addNode(.{ .tag = .jsx_identifier, .span = name, .data = .{ .string_ref = name } });
    const first_id = try editor.declare(first_binding, name, Span.EMPTY, root, .variable_let, 0, 0);
    const second_id = try editor.declare(second_binding, renamed_name, Span.EMPTY, root, .variable_const, 1, 0);
    try editor.addReference(jsx_ref, first_id, root, .{ .read = true }, 2, 0);

    try editor.rebindReference(jsx_ref, second_id);
    try editor.relocateReference(jsx_ref, child, second_id, 3, 1);

    const reference = (try editor.referenceForNode(jsx_ref)).?;
    try std.testing.expectEqual(child, reference.scope_id);
    try std.testing.expectEqual(second_id, reference.symbol_id);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(first_id)].reference_count);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(second_id)].reference_count);
    _ = try editor.finish();
}

test "cloned reference keeps target and write flags without stealing the source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .global, false);
    const sibling = try editor.addScope(root, .none, .function, false);
    const inner = try editor.addScope(sibling, .none, .block, false);
    const name = try ast.addString("value");
    const binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const source = try ast.addNode(.{ .tag = .assignment_target_identifier, .span = name, .data = .{ .string_ref = name } });
    const clone = try ast.addNode(.{ .tag = .assignment_target_identifier, .span = name, .data = .{ .string_ref = name } });
    const wrong_clone = try ast.addNode(.{ .tag = .assignment_target_identifier, .span = name, .data = .{ .string_ref = name } });
    const symbol = try editor.declare(binding, name, Span.EMPTY, sibling, .variable_let, 0, 0);
    try editor.addReference(source, symbol, inner, .{ .read = true, .write = true }, 2, 3);
    editor.symbol_ids.items[try editor.ensureNodeSlot(clone)] = @backingInt(symbol);
    editor.symbol_ids.items[try editor.ensureNodeSlot(wrong_clone)] = 999;
    try editor.cloneReference(source, clone, inner, 4, 5);
    try std.testing.expectEqual(@as(u32, 2), editor.symbols.items[@backingInt(symbol)].reference_count);
    try std.testing.expectEqual(@as(u32, 2), editor.symbols.items[@backingInt(symbol)].write_count);
    try std.testing.expectError(error.AlreadyBound, editor.cloneReference(source, clone, inner, 4, 5));
    try std.testing.expectError(error.AlreadyBound, editor.cloneReferenceAtSameLocation(source, wrong_clone));
    try std.testing.expectError(error.ReferenceNotFound, editor.cloneReference(binding, clone, inner, 4, 5));
    try std.testing.expectError(error.InvalidScope, editor.cloneReference(source, binding, root, 4, 5));
    try editor.removeReference(source);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(symbol)].reference_count);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(symbol)].write_count);
    const later = try ast.addNode(.{ .tag = .assignment_target_identifier, .span = name, .data = .{ .string_ref = name } });
    try editor.cloneReferenceAtSameLocation(clone, later);
    try std.testing.expectEqual(@as(u32, 2), editor.symbols.items[@backingInt(symbol)].reference_count);
    try editor.removeReference(later);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(symbol)].reference_count);
    const result = try editor.finish();
    try std.testing.expectEqual(@as(?u32, null), result.symbol_ids[@backingInt(source)]);
    try std.testing.expectEqual(@as(?u32, @backingInt(symbol)), result.symbol_ids[@backingInt(clone)]);
    try std.testing.expectEqual(@as(u32, 4), result.references[result.references.len - 1].stmt_idx);
    try std.testing.expectEqual(@as(u32, 5), result.references[result.references.len - 1].scope_stmt_idx);
}

test "compound assignment split keeps one write and adds one exact read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .global, false);
    const name = try ast.addString("value");
    const binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const target = try ast.addNode(.{ .tag = .assignment_target_identifier, .span = name, .data = .{ .string_ref = name } });
    const value_read = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const symbol = try editor.declare(binding, name, Span.EMPTY, root, .variable_var, 0, 0);
    try editor.addReference(target, symbol, root, .{ .read = true, .write = true }, 1, 2);

    try editor.addCopiedReference(value_read, symbol, root, .{ .read = true }, 1, 2);
    try editor.updateReferenceFlags(target, .{ .write = true });

    const target_ref = (try editor.referenceForNode(target)).?;
    const value_ref = (try editor.referenceForNode(value_read)).?;
    try std.testing.expect(!target_ref.flags.read and target_ref.flags.write);
    try std.testing.expect(value_ref.flags.read and !value_ref.flags.write);
    try std.testing.expectEqual(@as(u32, 2), editor.symbols.items[@backingInt(symbol)].reference_count);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(symbol)].write_count);
    try std.testing.expectError(error.InvalidNode, editor.updateReferenceFlags(target, .{ .declare = true }));
    try std.testing.expectEqual(@as(u32, 2), editor.symbols.items[@backingInt(symbol)].reference_count);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(symbol)].write_count);
}

test "batched reference removal preserves survivor order and updates indices" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();

    const root = try editor.addScope(.none, .none, .global, false);
    const a_name = try ast.addString("a");
    const b_name = try ast.addString("b");
    const a_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = a_name, .data = .{ .string_ref = a_name } });
    const b_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = b_name, .data = .{ .string_ref = b_name } });
    const a_symbol = try editor.declare(a_binding, a_name, Span.EMPTY, root, .variable_const, 0, 0);
    const b_symbol = try editor.declare(b_binding, b_name, Span.EMPTY, root, .variable_let, 0, 0);

    const a_first = try ast.addNode(.{ .tag = .identifier_reference, .span = a_name, .data = .{ .string_ref = a_name } });
    const b_write = try ast.addNode(.{ .tag = .assignment_target_identifier, .span = b_name, .data = .{ .string_ref = b_name } });
    const a_second = try ast.addNode(.{ .tag = .identifier_reference, .span = a_name, .data = .{ .string_ref = a_name } });
    const b_read = try ast.addNode(.{ .tag = .identifier_reference, .span = b_name, .data = .{ .string_ref = b_name } });
    try editor.addReference(a_first, a_symbol, root, .{ .read = true }, 1, 0);
    try editor.addReference(b_write, b_symbol, root, .{ .write = true }, 2, 0);
    try editor.addReference(a_second, a_symbol, root, .{ .read = true }, 3, 0);
    try editor.addReference(b_read, b_symbol, root, .{ .read = true }, 4, 0);

    try editor.removeReferences(&.{ a_first, a_second });
    try std.testing.expectEqual(@as(usize, 4), editor.references.items.len);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(a_symbol)].reference_count);
    try std.testing.expectEqual(@as(u32, 2), editor.symbols.items[@backingInt(b_symbol)].reference_count);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(b_symbol)].write_count);
    try std.testing.expectError(error.ReferenceNotFound, editor.removeReferences(&.{a_first}));
    try std.testing.expectError(error.ReferenceNotFound, editor.removeReferences(&.{ b_write, b_write }));

    const first_survivor = (try editor.referenceForNode(b_write)).?;
    const second_survivor = (try editor.referenceForNode(b_read)).?;
    try std.testing.expectEqual(@as(u32, 2), first_survivor.stmt_idx);
    try std.testing.expectEqual(@as(u32, 4), second_survivor.stmt_idx);
    try std.testing.expectEqual(@as(?u32, null), editor.symbol_ids.items[@backingInt(a_first)]);
    try std.testing.expectEqual(@as(?u32, null), editor.symbol_ids.items[@backingInt(a_second)]);

    const result = try editor.finish();
    try std.testing.expectEqual(@as(usize, 4), result.references.len);
    try std.testing.expectEqual(@as(u32, 2), result.references[2].stmt_idx);
    try std.testing.expectEqual(@as(u32, 4), result.references[3].stmt_idx);
}

test "invalid identities and type-only references cannot corrupt liveness" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var editor = try SemanticEditor.init(allocator, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    defer editor.deinit();
    const root = try editor.addScope(.none, .none, .module, true);
    const name = try ast.addString("temp");
    const binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const type_ref = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const write_ref = try ast.addNode(.{ .tag = .assignment_target_identifier, .span = name, .data = .{ .string_ref = name } });
    const id = try editor.declare(binding, name, Span.EMPTY, root, .variable_let, 0, 0);
    try std.testing.expectError(error.InvalidSymbol, editor.addReference(type_ref, .none, root, .{ .read = true }, 0, 0));
    try std.testing.expectError(error.InvalidScope, editor.addReference(type_ref, id, .none, .{ .read = true }, 0, 0));
    try editor.addReference(type_ref, id, root, .{ .read = true, .type_context = true }, 0, 0);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(id)].reference_count);
    try std.testing.expectError(error.AlreadyBound, editor.addReference(type_ref, id, root, .{ .read = true }, 0, 0));
    try editor.addReference(write_ref, id, root, .{ .write = true }, 0, 0);
    try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[@backingInt(id)].write_count);
    try editor.removeReference(write_ref);
    try std.testing.expectEqual(@as(u32, 0), editor.symbols.items[@backingInt(id)].write_count);
    try std.testing.expectError(error.ReferenceNotFound, editor.removeReference(write_ref));
}

test "enum outer binding exact reanchor preserves source var tuples and rejects corrupt selections transactionally" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = Ast.init(a, "");
    var editor = try SemanticEditor.init(a, &tree, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
    const root = try editor.addScope(.none, .none, .module, true);
    const source_scope = try editor.addScope(root, .none, .block, true);
    const target_scope = try editor.addScope(root, .none, .function, true);
    const name = try tree.addString("E");
    const source = try tree.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const output_name = try tree.addString("E$1");
    const output = try tree.addNode(.{ .tag = .binding_identifier, .span = output_name, .data = .{ .string_ref = output_name } });
    const missing = try tree.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const id = try editor.declare(source, name, Span.EMPTY, source_scope, .variable_let, 1, 2);
    editor.symbol_ids.items[try editor.ensureNodeSlot(output)] = @backingInt(id);
    editor.symbol_ids.items[try editor.ensureNodeSlot(missing)] = @backingInt(id);
    // Two source var statements can legitimately retain the same canonical
    // declaration anchor while their statement coordinates remain distinct.
    var second = editor.references.items[0];
    second.stmt_idx = 4;
    second.scope_stmt_idx = 5;
    try editor.references.append(a, second);
    const read = try tree.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    try editor.addReference(read, id, source_scope, .{ .read = true }, 7, 8);
    const other_name = try tree.addString("other");
    const other_binding = try tree.addNode(.{ .tag = .binding_identifier, .span = other_name, .data = .{ .string_ref = other_name } });
    const other_id = try editor.declare(other_binding, other_name, Span.EMPTY, root, .variable_var, 9, 10);
    const before = try a.dupe(Reference, editor.references.items);
    try std.testing.expectError(error.InvalidSymbol, editor.reanchorDeclarationFromNode(&tree, source, output, other_id));
    for (before, editor.references.items) |expected, actual| try std.testing.expect(std.meta.eql(expected, actual));
    var foreign = Ast.init(a, "");
    const foreign_name = try foreign.addString("E");
    const foreign_source = try foreign.addNode(.{ .tag = .binding_identifier, .span = foreign_name, .data = .{ .string_ref = foreign_name } });
    try std.testing.expectEqual(source, foreign_source);
    try std.testing.expectError(error.InvalidNode, editor.reanchorDeclarationFromNode(&foreign, foreign_source, output, id));
    for (before, editor.references.items) |expected, actual| try std.testing.expect(std.meta.eql(expected, actual));
    try std.testing.expectError(error.ReferenceNotFound, editor.reanchorDeclarationFromNode(&tree, missing, output, id));
    try std.testing.expectError(error.InvalidSymbol, editor.reanchorDeclarationFromNode(&tree, source, output, @fromBackingInt(99)));
    try editor.references.append(a, editor.references.items[0]);
    const duplicate = try a.dupe(Reference, editor.references.items);
    try std.testing.expectError(error.DuplicateBinding, editor.reanchorDeclarationFromNode(&tree, source, output, id));
    for (duplicate, editor.references.items) |expected, actual| try std.testing.expect(std.meta.eql(expected, actual));
    _ = editor.references.pop();
    editor.references.items[0].symbol_id = @fromBackingInt(99);
    const wrong = try a.dupe(Reference, editor.references.items);
    try std.testing.expectError(error.InvalidSymbol, editor.reanchorDeclarationFromNode(&tree, source, output, id));
    for (wrong, editor.references.items) |expected, actual| try std.testing.expect(std.meta.eql(expected, actual));
    editor.references.items[0] = before[0];
    try std.testing.expectEqual(@as(usize, 2), try editor.reanchorDeclarationFromNode(&tree, source, output, id));
    for (before, editor.references.items) |original, actual| {
        var expected = original;
        if (expected.flags.declare and expected.symbol_id == id) expected.declaration_node_index = output;
        try std.testing.expect(std.meta.eql(expected, actual));
    }
    try std.testing.expectEqual(@as(?u32, @backingInt(id)), editor.symbol_ids.items[@backingInt(read)]);
    try editor.reparentScope(source_scope, target_scope);
    try editor.relocateSymbolAsPreservingAnchors(id, target_scope, output);
    for (editor.references.items) |reference| {
        if (reference.flags.declare and reference.symbol_id == id) {
            try std.testing.expectEqual(output, reference.declaration_node_index);
            try std.testing.expectEqual(target_scope, reference.scope_id);
        }
    }
    try std.testing.expectEqual(@as(?u32, @backingInt(id)), editor.symbol_ids.items[@backingInt(read)]);
}

const NamespaceMoveMutation = enum { none, foreign_ast, wrong_row, wrong_symbol, wrong_scope, no_source, bad_output, prebound_output, duplicate_row, wrong_parent, wrong_name, wrong_const_kind, extra_flags, foreign_source_anchor, foreign_output_anchor, reserved_row, mixed_row, node_index_row, valid_sibling_symbol, valid_sibling_scope, allocation_failure };

fn namespaceMoveForTest(mutation: NamespaceMoveMutation) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "export const value=7; Reflect.get(ns,'value'); import * as ns from './self.mjs'; function sibling(){}");
    defer scanner.deinit();
    var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
    parser.is_module = true;
    defer parser.deinit();
    const root = try parser.parse();
    var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_module = true;
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    defer analyzer.deinit();
    try analyzer.analyze();
    const root_node = parser.ast.getNode(root);
    var source_declaration: NodeIndex = .none;
    for (parser.ast.extra_data.items[root_node.data.list.start..][0..root_node.data.list.len]) |raw| {
        const node: NodeIndex = @fromBackingInt(raw);
        if (parser.ast.getNode(node).tag == .import_declaration) source_declaration = node;
    }
    if (source_declaration.isNone()) return error.MissingNamespaceImport;
    const source_extra = parser.ast.getNode(source_declaration).data.extra;
    const source_specifier: NodeIndex = @fromBackingInt(parser.ast.extra_data.items[parser.ast.extra_data.items[source_extra]]);
    const raw_sid = analyzer.symbol_ids.items[@backingInt(source_specifier)] orelse return error.MissingNamespaceIdentity;
    const sid: SymbolId = @fromBackingInt(raw_sid);
    const scope = analyzer.symbols.items[raw_sid].scope_id;
    var declaration_row: ?usize = null;
    for (analyzer.references.items, 0..) |row, index| {
        if (row.symbol_id == sid and row.flags.declare and row.declaration_node_index == source_specifier) declaration_row = index;
    }
    var editor = try analyzer.beginEdit();
    defer editor.deinit();
    // Ensure the output is beyond the existing ID capacity, so allocation
    // failure tests the real final reservation rather than a no-op allocator.
    for (0..editor.symbol_ids.capacity + 1) |_| _ = try parser.ast.addNode(.{ .tag = .null_literal, .span = .EMPTY, .data = .{ .none = 0 } });
    const name = editor.symbols.items[raw_sid].name;
    const output_binding = try parser.ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const initializer = try parser.ast.addNode(.{ .tag = .object_expression, .span = .EMPTY, .data = .{ .list = .{ .start = 0, .len = 0 } } });
    const declarator = try parser.ast.addNode(.{ .tag = .variable_declarator, .span = .EMPTY, .data = .{ .extra = try parser.ast.addExtras(&.{ @backingInt(output_binding), @backingInt(NodeIndex.none), @backingInt(initializer) }) } });
    const list = try parser.ast.addNodeList(&.{declarator});
    const statement = try parser.ast.addNode(.{ .tag = .variable_declaration, .span = .EMPTY, .data = .{ .extra = try parser.ast.addExtras(&.{ @backingInt(ast_mod.VariableDeclarationKind.@"const"), list.start, list.len }) } });
    var input: SemanticEditor.KnownNamespaceDeclarationMove = .{
        .ast = &parser.ast,
        .root = root,
        .root_scope = scope,
        .symbol = sid,
        .source_specifier = source_specifier,
        .source_declaration = source_declaration,
        .declaration_row = declaration_row orelse return error.MissingNamespaceDeclaration,
        .expected_source_flags = editor.symbols.items[raw_sid].decl_flags,
        .output_binding = output_binding,
        .output_declarator = declarator,
        .output_statement = statement,
    };
    const original_input = input;
    const original_row = editor.references.items[input.declaration_row];
    const original_binding = parser.ast.getNode(output_binding);
    const original_const_kind = parser.ast.extra_data.items[parser.ast.getNode(statement).data.extra];
    var foreign_ast = parser.ast;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    switch (mutation) {
        .none => {},
        .foreign_ast => input.ast = &foreign_ast,
        .wrong_row => input.declaration_row = editor.references.items.len,
        .wrong_symbol => input.symbol = @fromBackingInt(@as(u32, @intCast(editor.symbols.items.len))),
        .wrong_scope => input.root_scope = .none,
        .valid_sibling_symbol => {
            for (analyzer.references.items) |reference| {
                if (reference.flags.declare and reference.symbol_id != sid) {
                    input.symbol = reference.symbol_id;
                    break;
                }
            }
            try std.testing.expect(input.symbol != sid);
        },
        .valid_sibling_scope => {
            for (analyzer.scopes.items, 0..) |sibling, raw| {
                if (sibling.kind == .function and sibling.parent == scope) {
                    input.root_scope = @fromBackingInt(@as(u32, @intCast(raw)));
                    break;
                }
            }
            try std.testing.expect(input.root_scope != scope);
        },
        .no_source => input.source_specifier = .none,
        .bad_output => input.output_binding = @fromBackingInt(@as(u32, @intCast(parser.ast.nodes.items.len))),
        .prebound_output => {
            const old_len = editor.symbol_ids.items.len;
            try editor.symbol_ids.resize(a, @as(usize, @backingInt(output_binding)) + 1);
            @memset(editor.symbol_ids.items[old_len..], null);
            editor.symbol_ids.items[@backingInt(output_binding)] = raw_sid;
        },
        .duplicate_row => try editor.references.append(a, editor.references.items[input.declaration_row]),
        .wrong_parent => input.output_declarator = initializer,
        .wrong_name => parser.ast.nodes.items[@backingInt(output_binding)].data.string_ref = .EMPTY,
        .wrong_const_kind => parser.ast.extra_data.items[parser.ast.getNode(statement).data.extra] = @backingInt(ast_mod.VariableDeclarationKind.@"var"),
        .extra_flags => editor.symbols.items[raw_sid].decl_flags.is_exported = true,
        .foreign_source_anchor, .foreign_output_anchor => {
            var foreign_row = original_row;
            var foreign_symbol: ?SymbolId = null;
            for (analyzer.references.items) |reference| {
                if (reference.flags.declare and reference.symbol_id != sid) {
                    foreign_symbol = reference.symbol_id;
                    break;
                }
            }
            foreign_row.symbol_id = foreign_symbol orelse return error.MissingValidSiblingIdentity;
            if (mutation == .foreign_output_anchor) foreign_row.declaration_node_index = output_binding;
            try editor.references.append(a, foreign_row);
        },
        .reserved_row => editor.references.items[input.declaration_row].flags._reserved = 1,
        .mixed_row => editor.references.items[input.declaration_row].flags.read = true,
        .node_index_row => editor.references.items[input.declaration_row].node_index = source_specifier,
        .allocation_failure => editor.allocator = failing.allocator(),
    }
    const before_symbol = editor.symbols.items[raw_sid];
    const before_rows = try a.dupe(Reference, editor.references.items);
    const before_ids = try a.dupe(?u32, editor.symbol_ids.items);
    const before_scopes = try a.dupe(Scope, editor.scopes.items);
    const before_nodes = try a.dupe(ast_mod.Node, parser.ast.nodes.items);
    const before_extra = try a.dupe(u32, parser.ast.extra_data.items);
    const before_scope_map_count = editor.scope_maps.items[scope.toIndex()].count();
    if (mutation == .none) {
        try editor.moveKnownNamespaceImportToConst(input);
    } else {
        if (editor.moveKnownNamespaceImportToConst(input)) |_| return error.InvalidNamespaceMoveAccepted else |err| {
            if (mutation == .allocation_failure) try std.testing.expectEqual(error.OutOfMemory, err);
        }
        editor.allocator = a;
        try std.testing.expectEqualDeep(before_symbol, editor.symbols.items[raw_sid]);
        try std.testing.expectEqualDeep(before_rows, editor.references.items);
        try std.testing.expectEqualDeep(before_ids, editor.symbol_ids.items);
        try std.testing.expectEqualDeep(before_scopes, editor.scopes.items);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(before_nodes), std.mem.sliceAsBytes(parser.ast.nodes.items));
        try std.testing.expectEqualDeep(before_extra, parser.ast.extra_data.items);
        try std.testing.expectEqual(before_scope_map_count, editor.scope_maps.items[scope.toIndex()].count());
        try std.testing.expectEqual(@as(?usize, raw_sid), editor.scope_maps.items[scope.toIndex()].get(parser.ast.getText(name)));
        switch (mutation) {
            .prebound_output => editor.symbol_ids.items[@backingInt(output_binding)] = null,
            .duplicate_row, .foreign_source_anchor, .foreign_output_anchor => _ = editor.references.pop(),
            .extra_flags => editor.symbols.items[raw_sid].decl_flags = original_input.expected_source_flags,
            .wrong_name => parser.ast.nodes.items[@backingInt(output_binding)] = original_binding,
            .wrong_const_kind => parser.ast.extra_data.items[parser.ast.getNode(statement).data.extra] = original_const_kind,
            .reserved_row, .mixed_row, .node_index_row => editor.references.items[input.declaration_row] = original_row,
            else => {},
        }
        try editor.moveKnownNamespaceImportToConst(original_input);
    }
    var expected_symbol = analyzer.symbols.items[raw_sid];
    expected_symbol.kind = .variable_const;
    expected_symbol.decl_flags = SymbolKind.variable_const.declFlags();
    try std.testing.expectEqualDeep(expected_symbol, editor.symbols.items[raw_sid]);
    try std.testing.expectEqual(@as(?u32, raw_sid), editor.symbol_ids.items[@backingInt(output_binding)]);
    try std.testing.expect(editor.references.items[original_input.declaration_row].declaration_node_index == output_binding);
    for (analyzer.references.items, 0..) |row, index| {
        var expected = row;
        if (index == original_input.declaration_row) expected.declaration_node_index = output_binding;
        try std.testing.expectEqualDeep(expected, editor.references.items[index]);
    }
}

test "known namespace declaration move uses actual parser identity and preserves source metadata" {
    try namespaceMoveForTest(.none);
}

test "known namespace declaration move rejects foreign contracts transactionally and restores" {
    inline for (std.meta.tags(NamespaceMoveMutation)) |mutation| {
        if (mutation != .none) try namespaceMoveForTest(mutation);
    }
}

const UnreachableFunctionMutation = enum { none, live_owner, wrong_scope, wrong_params, wrong_body, paired_owner, live_descendant, exported, synthetic, escaping_read, escaping_alias, redeclaration, dynamic_scope };

fn unreachableFunctionRetirementForTest(mutation: UnreachableFunctionMutation, fail_at: ?usize) !bool {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = "var keep=10;(function(p){let x=p;return x+keep});function live(q){return q}console.log(keep);";
    var scanner = try Scanner.init(a, input);
    var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(".js");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    var owner: NodeIndex = .none;
    var sibling: NodeIndex = .none;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag == .function_expression) owner = @fromBackingInt(@intCast(raw));
        if (node.tag == .function_declaration) sibling = @fromBackingInt(@intCast(raw));
    }
    const node = parser.ast.getNode(owner);
    var known = KnownUnreachableFunction{ .owner = owner, .scope = @fromBackingInt(analyzer.scope_owner_map.get(@backingInt(owner)).?), .params = parser.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.params), .body = parser.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.body), .body_scope = if (analyzer.scope_owner_map.get(@backingInt(parser.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.body)))) |value| @fromBackingInt(value) else .none };
    std.debug.print("FUNCTION_RETIRE_SOURCE owner={d} scope={d} params={d} body={d} bodyOwner={any}\n", .{ @backingInt(owner), @backingInt(known.scope), @backingInt(known.params), @backingInt(known.body), analyzer.scope_owner_map.get(@backingInt(known.body)) });
    var editor = try SemanticEditor.init(a, &parser.ast, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, analyzer.scope_owner_map, analyzer.references.items, analyzer.symbol_ids.items, analyzer.helper_scope_map);
    defer editor.deinit();
    const root = parser.ast.nodes.items.len - 1;
    const program = parser.ast.nodes.items[root];
    const removed_statement = parser.ast.extra_data.items[program.data.list.start + 1];
    if (mutation != .live_owner) parser.ast.nodes.items[removed_statement].tag = .empty_statement;
    const param_list = parser.ast.getNode(known.params).data.list;
    const parameter: NodeIndex = @fromBackingInt(parser.ast.extra_data.items[param_list.start]);
    const parameter_node = parser.ast.getNode(parameter);
    const binding = if (parameter_node.tag == .formal_parameter) parser.ast.readExtraNode(parameter_node.data.extra, 0) else parameter;
    const id = editor.symbol_ids.items[@backingInt(binding)].?;
    switch (mutation) {
        .none, .live_owner => {},
        .wrong_scope => known.scope = editor.scopes.items[known.scope.toIndex()].parent,
        .wrong_params => known.params = known.body,
        .wrong_body => known.body = known.params,
        .paired_owner => {
            const other = editor.scope_owner_map.get(@backingInt(sibling)).?;
            try editor.scope_owner_map.put(a, @backingInt(owner), other);
            try editor.scope_owner_map.put(a, @backingInt(known.body), other);
            editor.symbols.items[id].scope_id = @fromBackingInt(other);
        },
        .live_descendant => {
            const shared = parser.ast.getNode(known.body).data.list;
            const last: NodeIndex = @fromBackingInt(parser.ast.extra_data.items[shared.start + shared.len - 1]);
            const read = parser.ast.getNode(last).data.unary.operand;
            const extra_stmt = try parser.ast.addNode(.{ .tag = .expression_statement, .span = .EMPTY, .data = .{ .unary = .{ .operand = read, .flags = 0 } } });
            const start: u32 = @intCast(parser.ast.extra_data.items.len);
            const previous = try a.dupe(u32, parser.ast.extra_data.items[program.data.list.start..][0..program.data.list.len]);
            try parser.ast.extra_data.appendSlice(a, previous);
            try parser.ast.extra_data.append(a, @backingInt(extra_stmt));
            const new_root = try parser.ast.addListNode(.program, program.span, .{ .start = start, .len = program.data.list.len + 1 });
            parser.ast.transformed_root = new_root;
        },
        .exported => editor.symbols.items[id].decl_flags.is_exported = true,
        .synthetic => editor.symbols.items[id].synthetic_kind = .runtime_helper_import,
        .escaping_read => {
            var row: ?Reference = null;
            for (editor.references.items) |reference| if (@backingInt(reference.symbol_id) == id and reference.flags.read) {
                row = reference;
                break;
            };
            var escaped = row.?;
            escaped.node_index = sibling;
            try editor.references.append(a, escaped);
            editor.symbols.items[id].reference_count += 1;
        },
        .escaping_alias => try editor.scope_maps.items[0].put(a, "p", id),
        .redeclaration => {
            var row: ?Reference = null;
            for (editor.references.items) |reference| if (@backingInt(reference.symbol_id) == id and reference.flags.declare) {
                row = reference;
                break;
            };
            try editor.references.append(a, row.?);
        },
        .dynamic_scope => editor.scopes.items[known.scope.toIndex()].subtree_has_direct_eval = true,
    }
    const before_ids = try a.dupe(?u32, editor.symbol_ids.items);
    const before_symbols = try a.dupe(Symbol, editor.symbols.items);
    const before_references = try a.dupe(Reference, editor.references.items);
    const before_scopes = try a.dupe(Scope, editor.scopes.items);
    const before_owner_count = editor.scope_owner_map.count();
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_at orelse std.math.maxInt(usize) });
    editor.allocator = failing.allocator();
    const accepted = editor.retireUnreachableFunctionSubtree(known) catch |err| {
        editor.allocator = a;
        try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqualDeep(before_ids, editor.symbol_ids.items);
        try std.testing.expectEqualDeep(before_symbols, editor.symbols.items);
        try std.testing.expectEqualDeep(before_references, editor.references.items);
        try std.testing.expectEqualDeep(before_scopes, editor.scopes.items);
        try std.testing.expectEqual(before_owner_count, editor.scope_owner_map.count());
        return false;
    };
    editor.allocator = a;
    if (mutation != .none) {
        try std.testing.expect(!accepted);
        try std.testing.expectEqualDeep(before_ids, editor.symbol_ids.items);
        try std.testing.expectEqualDeep(before_symbols, editor.symbols.items);
        try std.testing.expectEqualDeep(before_references, editor.references.items);
        try std.testing.expectEqualDeep(before_scopes, editor.scopes.items);
        try std.testing.expectEqual(before_owner_count, editor.scope_owner_map.count());
    } else {
        try std.testing.expect(accepted);
        try std.testing.expectEqual(before_ids.len, editor.symbol_ids.items.len);
        try std.testing.expectEqual(before_symbols.len, editor.symbols.items.len);
        try std.testing.expectEqual(before_scopes.len, editor.scopes.items.len);
        try std.testing.expect(editor.symbol_ids.items[@backingInt(binding)] == null);
        try std.testing.expect(!editor.scope_owner_map.contains(@backingInt(owner)));
        try std.testing.expectEqual(@as(usize, 0), editor.scope_maps.items[known.scope.toIndex()].count());
        try std.testing.expectEqual(@as(u16, 0), editor.scopes.items[known.scope.toIndex()].symbol_count);
        _ = try editor.finish();
    }
    return accepted;
}

test "Buffer whole unreachable function retirement preserves slots and rejects paired escaping witnesses" {
    inline for (std.meta.tags(UnreachableFunctionMutation)) |mutation| _ = try unreachableFunctionRetirementForTest(mutation, null);
}

test "Buffer whole unreachable function retirement OOM leaves editor unpublished and retries" {
    var failures: usize = 0;
    var success = false;
    for (0..64) |index| {
        if (try unreachableFunctionRetirementForTest(.none, index)) {
            success = true;
            break;
        }
        failures += 1;
    }
    try std.testing.expect(success and failures > 0);
    std.debug.print("BUFFER_FUNCTION_RETIREMENT_OOM windows={d} retry=true\n", .{failures});
}

const SourceFunctionRetirementMutation = enum { none, foreign_domain, missing_reference_receipt, live_owner, changed_binding, changed_owner, forged_source_payload, forged_target_payload, forged_copy_reference, forged_copy_owner, forged_reference_flags, forged_reference_scope };

fn sourceFunctionRetirementForTest(mutation: SourceFunctionRetirementMutation, fail_at: ?usize) !bool {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = "var keep=10;(function(p){let x=p;return x+keep});console.log(keep,keep);";
    var scanner = try Scanner.init(a, input);
    var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(".js");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    var editor = try SemanticEditor.init(a, &parser.ast, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, analyzer.scope_owner_map, analyzer.references.items, analyzer.symbol_ids.items, analyzer.helper_scope_map);
    var owner: NodeIndex = .none;
    for (parser.ast.nodes.items, 0..) |node, raw| if (node.tag == .function_expression) {
        owner = @fromBackingInt(@intCast(raw));
    };
    const node = parser.ast.getNode(owner);
    const body = parser.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.body);
    const known = KnownUnreachableFunction{
        .owner = owner,
        .scope = @fromBackingInt(editor.scope_owner_map.get(@backingInt(owner)).?),
        .params = parser.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.params),
        .body = body,
        .body_scope = if (editor.scope_owner_map.get(@backingInt(body))) |raw| @fromBackingInt(raw) else .none,
    };
    const plan = try editor.captureFunctionRetirementSources(&.{known});
    var changes: std.ArrayList(@import("function_retirement_receipt.zig").ReferenceChange) = .empty;
    // Apply the producer's actual row removals while preserving declaration
    // anchors for the source-owned whole-function consumer.
    for (plan.graph.references.items) |row| {
        if (row.flags.declare or row.node_index.isNone()) continue;
        var inside = false;
        for (plan.subtree) |raw| if (raw == @backingInt(row.node_index)) {
            inside = true;
        };
        if (!inside) continue;
        try editor.removeReference(row.node_index);
        try changes.append(a, .{ .before = row, .after = null });
    }
    const root = parser.ast.nodes.items[parser.ast.nodes.items.len - 1];
    if (mutation != .live_owner) parser.ast.nodes.items[parser.ast.extra_data.items[root.data.list.start + 1]].tag = .empty_statement;
    // The old backing is deliberately rewritten. Only the immutable source
    // snapshot can still identify its original body and declaration edges.
    parser.ast.nodes.items[@backingInt(body)].data.list.len = 0;
    // An actual harmless copy outside the retired closure supplies paired
    // source/target payloads and a reference for independent forgery tests.
    var live_reads: std.ArrayList(Reference) = .empty;
    for (editor.references.items) |row| {
        if (!row.flags.declare and !row.node_index.isNone() and row.scope_id == editor.scopes.items[known.scope.toIndex()].parent)
            try live_reads.append(a, row);
    }
    try std.testing.expectEqual(@as(usize, 2), live_reads.items.len);
    const from = live_reads.items[0].node_index;
    const to = live_reads.items[1].node_index;
    var copies = [_]@import("function_retirement_receipt.zig").Copy{.{
        .source = from,
        .target = to,
        .source_node = parser.ast.getNode(from),
        .target_node = parser.ast.getNode(to),
        .source_reference = live_reads.items[0],
        .source_owner = null,
        .source_reachable = true,
        .target_reachable = true,
    }};
    parser.ast.nodes.items[@backingInt(to)] = parser.ast.getNode(from);
    var receipt: @import("function_retirement_receipt.zig").ApplicationReceipt = .{
        .domain = &parser.ast,
        .reference_changes = changes.items,
        .owner_changes = &.{},
        .provenance_changes = &.{},
        .copies = &copies,
    };
    var foreign_header = parser.ast;
    switch (mutation) {
        .none, .live_owner => {},
        .foreign_domain => receipt.domain = &foreign_header,
        .missing_reference_receipt => receipt.reference_changes = &.{},
        .changed_binding => {
            for (editor.references.items) |row| if (row.flags.declare and !row.declaration_node_index.isNone() and row.scope_id == known.scope) {
                editor.symbol_ids.items[@backingInt(row.declaration_node_index)] = null;
                break;
            };
        },
        .changed_owner => _ = editor.scope_owner_map.remove(@backingInt(owner)),
        .forged_source_payload => copies[0].source_node.span.start += 1,
        .forged_target_payload => copies[0].target_node.span.start += 1,
        .forged_copy_reference => copies[0].source_reference.?.flags.write = true,
        .forged_copy_owner => copies[0].source_owner = known.scope,
        .forged_reference_flags, .forged_reference_scope => {
            const before = live_reads.items[1];
            if (mutation == .forged_reference_flags) {
                var flags = before.flags;
                flags.write = true;
                try editor.updateReferenceFlags(to, flags);
            } else try editor.moveReference(to, known.scope, before.stmt_idx, before.scope_stmt_idx);
            var after: ?Reference = null;
            for (editor.references.items) |row| if (row.node_index == to) {
                after = row;
            };
            try changes.append(a, .{ .before = before, .after = after.? });
            receipt.reference_changes = changes.items;
        },
    }
    const before_ids = try a.dupe(?u32, editor.symbol_ids.items);
    const before_symbols = try a.dupe(Symbol, editor.symbols.items);
    const before_rows = try a.dupe(Reference, editor.references.items);
    const before_scopes = try a.dupe(Scope, editor.scopes.items);
    const before_owner_count = editor.scope_owner_map.count();
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_at orelse std.math.maxInt(usize) });
    editor.allocator = failing.allocator();
    const accepted = editor.retireSourceOwnedFunction(plan, receipt) catch |err| {
        try std.testing.expect(err == error.OutOfMemory);
        try std.testing.expectEqualSlices(?u32, before_ids, editor.symbol_ids.items);
        try std.testing.expectEqualDeep(before_symbols, editor.symbols.items);
        try std.testing.expectEqualDeep(before_rows, editor.references.items);
        try std.testing.expectEqualDeep(before_scopes, editor.scopes.items);
        try std.testing.expectEqual(before_owner_count, editor.scope_owner_map.count());
        editor.allocator = a;
        try std.testing.expect(try editor.retireSourceOwnedFunction(plan, receipt));
        return false;
    };
    // Retirement has returned successfully. The independent finish check is
    // not another allocation window inside that operation.
    editor.allocator = a;
    if (mutation != .none) {
        try std.testing.expect(!accepted);
        try std.testing.expectEqualSlices(?u32, before_ids, editor.symbol_ids.items);
        try std.testing.expectEqualDeep(before_rows, editor.references.items);
        try std.testing.expectEqualDeep(before_symbols, editor.symbols.items);
        try std.testing.expectEqualDeep(before_scopes, editor.scopes.items);
        try std.testing.expectEqual(before_owner_count, editor.scope_owner_map.count());
    } else {
        try std.testing.expect(accepted);
        try std.testing.expect(!editor.scope_owner_map.contains(@backingInt(owner)));
        try std.testing.expectEqual(@as(usize, 0), editor.scope_maps.items[known.scope.toIndex()].count());
        try std.testing.expectEqual(@as(u16, 0), editor.scopes.items[known.scope.toIndex()].symbol_count);
        _ = try editor.finish();
    }
    return accepted;
}

test "Buffer source owned function retirement uses immutable pre rewrite closure and rejects foreign receipts" {
    inline for (std.meta.tags(SourceFunctionRetirementMutation)) |mutation| _ = try sourceFunctionRetirementForTest(mutation, null);
}

test "Buffer source owned function retirement batch OOM preserves graph and retries" {
    var failures: usize = 0;
    var success = false;
    for (0..256) |index| {
        if (try sourceFunctionRetirementForTest(.none, index)) {
            success = true;
            break;
        }
        failures += 1;
    }
    try std.testing.expect(success and failures > 0);
    std.debug.print("BUFFER_SOURCE_FUNCTION_RETIREMENT_OOM windows={d} retry=true\n", .{failures});
}

test "empty arrow elision preserves actual source identities and refuses stale plans" {
    const Parser = @import("../parser/parser.zig").Parser;
    const Analyzer = @import("analyzer.zig").SemanticAnalyzer;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "const value=42;function sibling(){};console.log((()=>value)());");
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".js");
    _ = try parser.parse();
    var analyzer = Analyzer.init(a, &parser.ast);
    try analyzer.analyze();
    var editor = try analyzer.beginEdit();
    var owner: NodeIndex = .none;
    var sibling_scope: ScopeId = .none;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag == .arrow_function_expression) owner = @fromBackingInt(@as(u32, @intCast(raw)));
        if (node.tag == .function_declaration) sibling_scope = @fromBackingInt(editor.scope_owner_map.get(@intCast(raw)).?);
    }
    try std.testing.expect(!owner.isNone() and !sibling_scope.isNone());
    const scope: ScopeId = @fromBackingInt(editor.scope_owner_map.get(@backingInt(owner)).?);
    const parent = editor.scopes.items[scope.toIndex()].parent;
    const plan: SemanticEditor.EmptyArrowScopeElision = .{ .owner = owner, .scope = scope, .parent = parent, .source = parser.ast.getNode(owner) };
    var original: ?Reference = null;
    for (editor.references.items) |reference| if (!reference.flags.declare and reference.scope_id == scope) {
        original = reference;
    };
    const reference = original orelse return error.MissingActualArrowReference;
    var stale = plan;
    stale.parent = sibling_scope;
    try std.testing.expectError(error.InvalidScope, editor.elideEmptyArrowScopeOwner(stale));
    stale = plan;
    stale.source.tag = .function_expression;
    try std.testing.expectError(error.InvalidNode, editor.elideEmptyArrowScopeOwner(stale));
    editor.scopes.items[scope.toIndex()].subtree_has_direct_eval = true;
    try std.testing.expectError(error.InvalidScope, editor.elideEmptyArrowScopeOwner(plan));
    editor.scopes.items[scope.toIndex()].subtree_has_direct_eval = false;
    try editor.scope_maps.items[scope.toIndex()].put(a, "poison", @backingInt(reference.symbol_id));
    try std.testing.expectError(error.InvalidScope, editor.elideEmptyArrowScopeOwner(plan));
    _ = editor.scope_maps.items[scope.toIndex()].remove("poison");
    try std.testing.expectEqual(@as(?u32, @backingInt(scope)), editor.scope_owner_map.get(@backingInt(owner)));
    try std.testing.expectEqual(scope, (try editor.referenceForNode(reference.node_index)).?.scope_id);
    try editor.elideEmptyArrowScopeOwner(plan);
    try std.testing.expectEqual(@as(?u32, null), editor.scope_owner_map.get(@backingInt(owner)));
    const actual = (try editor.referenceForNode(reference.node_index)).?;
    try std.testing.expectEqual(reference.symbol_id, actual.symbol_id);
    try std.testing.expectEqual(reference.node_index, actual.node_index);
    try std.testing.expectEqualDeep(reference.flags, actual.flags);
    try std.testing.expectEqual(parent, actual.scope_id);
}

const SourceFunctionSelectionMutation = enum { none, select_live, duplicate, unknown, materialized_node, materialized_sid, materialized_role, live_copy };

fn sourceFunctionSelectionForTest(mutation: SourceFunctionSelectionMutation) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = "var keep=10;(function(p){let x=p;return x+keep});function live(){return keep}console.log(keep);";
    var scanner = try Scanner.init(a, input);
    var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(".js");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    var editor = try SemanticEditor.init(a, &parser.ast, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, analyzer.scope_owner_map, analyzer.references.items, analyzer.symbol_ids.items, analyzer.helper_scope_map);
    var functions: std.ArrayList(KnownUnreachableFunction) = .empty;
    var dead_owner: NodeIndex = .none;
    var live_owner: NodeIndex = .none;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .function_expression and node.tag != .function_declaration) continue;
        const owner: NodeIndex = @fromBackingInt(@intCast(raw));
        const body = parser.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.body);
        try functions.append(a, .{
            .owner = owner,
            .scope = @fromBackingInt(editor.scope_owner_map.get(@intCast(raw)).?),
            .params = parser.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.params),
            .body = body,
            .body_scope = if (editor.scope_owner_map.get(@backingInt(body))) |scope| @fromBackingInt(scope) else .none,
        });
        if (node.tag == .function_expression) dead_owner = owner else live_owner = owner;
    }
    try std.testing.expectEqual(@as(usize, 2), functions.items.len);
    const full = try editor.captureFunctionRetirementSources(functions.items);
    try std.testing.expect(full.subtree.len != 0);
    const plan = try editor.borrowFunctionRetirementCandidates(a, functions.items, full.graph);
    try std.testing.expectEqual(@as(usize, 0), plan.subtree.len);
    try std.testing.expectError(error.InvalidNode, editor.borrowFunctionRetirementCandidates(a, &.{ functions.items[0], functions.items[0] }, full.graph));
    var invalid = functions.items[0];
    invalid.body = .none;
    try std.testing.expectError(error.InvalidNode, editor.borrowFunctionRetirementCandidates(a, &.{invalid}, full.graph));
    const dead = try @import("../parser/ast_walk.zig").collectReachableNodeIndicesFrom(a, plan.source, dead_owner);
    const dead_scope: ScopeId = @fromBackingInt(editor.scope_owner_map.get(@backingInt(dead_owner)).?);
    var materialized_row: ?Reference = null;
    var target_row: ?Reference = null;
    for (editor.references.items) |row| {
        if (!row.flags.read or row.node_index.isNone() or editor.symbols.items[@backingInt(row.symbol_id)].scope_id != editor.scopes.items[dead_scope.toIndex()].parent) continue;
        if (row.scope_id == dead_scope) materialized_row = row;
        if (row.scope_id == editor.scopes.items[dead_scope.toIndex()].parent) target_row = row;
    }
    const original = materialized_row.?;
    const before_node = parser.ast.getNode(original.node_index);
    var numeric: ?ast_mod.Node = null;
    for (parser.ast.nodes.items) |node| if (node.tag == .numeric_literal) {
        numeric = node;
    };
    var materialized = [_]@import("function_retirement_receipt.zig").MaterializedRead{.{
        .node = original.node_index,
        .before_node = before_node,
        .after_node = numeric.?,
        .before_reference = original,
        .before_symbol_id = @backingInt(original.symbol_id),
    }};
    var copies = [_]@import("function_retirement_receipt.zig").Copy{.{
        .source = original.node_index,
        .target = target_row.?.node_index,
        .source_node = before_node,
        .target_node = parser.ast.getNode(target_row.?.node_index),
        .source_reference = original,
        .source_owner = null,
        .source_reachable = false,
        .target_reachable = true,
    }};
    if (mutation == .live_copy) {
        parser.ast.nodes.items[@backingInt(target_row.?.node_index)] = before_node;
    } else parser.ast.nodes.items[@backingInt(original.node_index)] = numeric.?;
    var changes: std.ArrayList(@import("function_retirement_receipt.zig").ReferenceChange) = .empty;
    for (plan.graph.references.items) |row| {
        if (row.flags.declare or row.node_index.isNone()) continue;
        var inside = false;
        for (dead) |raw| if (raw == @backingInt(row.node_index)) {
            inside = true;
        };
        if (!inside) continue;
        try editor.removeReference(row.node_index);
        try changes.append(a, .{ .before = row, .after = null });
    }
    const root = parser.ast.nodes.items[parser.ast.nodes.items.len - 1];
    parser.ast.nodes.items[parser.ast.extra_data.items[root.data.list.start + 1]].tag = .empty_statement;
    for (functions.items) |known| if (known.owner == dead_owner) {
        parser.ast.nodes.items[@backingInt(known.body)].data.list.len = 0;
    };
    const receipt: @import("function_retirement_receipt.zig").ApplicationReceipt = .{
        .domain = &parser.ast,
        .reference_changes = changes.items,
        .owner_changes = &.{},
        .provenance_changes = &.{},
        .copies = if (mutation == .live_copy) &copies else &.{},
        .materialized_reads = if (mutation == .live_copy) &.{} else &materialized,
    };
    switch (mutation) {
        .materialized_node => materialized[0].before_node.span.start += 1,
        .materialized_sid => materialized[0].before_symbol_id += 1,
        .materialized_role => materialized[0].after_node.tag = .identifier_reference,
        else => {},
    }
    const owners: []const NodeIndex = switch (mutation) {
        .select_live => &[_]NodeIndex{ dead_owner, live_owner },
        .duplicate => &[_]NodeIndex{ dead_owner, dead_owner },
        .unknown => &[_]NodeIndex{.none},
        else => &[_]NodeIndex{dead_owner},
    };
    const before_ids = try a.dupe(?u32, editor.symbol_ids.items);
    const before_rows = try a.dupe(Reference, editor.references.items);
    const before_symbols = try a.dupe(Symbol, editor.symbols.items);
    const before_scopes = try a.dupe(Scope, editor.scopes.items);
    const owner_count = editor.scope_owner_map.count();
    // The lightweight selection must never authorize a whole-function edit.
    try std.testing.expect(!try editor.retireSourceOwnedFunction(plan, receipt));
    if (mutation == .none) {
        const walk = @import("../parser/ast_walk.zig");
        const root_idx: NodeIndex = @fromBackingInt(@intCast(parser.ast.nodes.items.len - 1));
        var all = try walk.reachableSet(a, plan.source, root_idx);
        try std.testing.expectEqual(@as(usize, 0), (try plan.selectDead(a, &all, receipt)).len);
        for (dead) |raw| _ = all.remove(raw);
        try std.testing.expectEqualSlices(NodeIndex, &.{dead_owner}, try plan.selectDead(a, &all, receipt));
    }
    const accepted = try editor.retireSelectedSourceOwnedFunctions(plan, owners, receipt);
    if (mutation == .none) {
        try std.testing.expect(accepted);
        try std.testing.expect(!editor.scope_owner_map.contains(@backingInt(dead_owner)));
        try std.testing.expect(editor.scope_owner_map.contains(@backingInt(live_owner)));
        try std.testing.expectEqual(@as(usize, 0), editor.scope_maps.items[dead_scope.toIndex()].count());
        _ = try editor.finish();
    } else {
        try std.testing.expect(!accepted);
        try std.testing.expectEqualSlices(?u32, before_ids, editor.symbol_ids.items);
        try std.testing.expectEqualDeep(before_rows, editor.references.items);
        try std.testing.expectEqualDeep(before_symbols, editor.symbols.items);
        try std.testing.expectEqualDeep(before_scopes, editor.scopes.items);
        try std.testing.expectEqual(owner_count, editor.scope_owner_map.count());
    }
}

test "Buffer source owned function selection materializes known reads and rejects live copied descendants" {
    inline for (std.meta.tags(SourceFunctionSelectionMutation)) |mutation| try sourceFunctionSelectionForTest(mutation);
}

test "Buffer source owned function retirement preserves dynamic parent declaration visibility" {
    for ([_][]const u8{
        "var keep=10;function removed(p){return p+keep}console.log(keep);",
        "var keep=10;function removed(p){return p+keep}eval('typeof removed');",
        "var keep=10;function removed(p){return p+keep}with({}){this['removed']}",
    }, 0..) |input, case_index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var scanner = try Scanner.init(a, input);
        var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
        parser.configureFromExtension(".js");
        _ = try parser.parse();
        try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
        var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
        analyzer.enable_stmt_info = true;
        analyzer.enable_exact_declaration_anchors = true;
        try analyzer.analyze();
        var editor = try SemanticEditor.init(a, &parser.ast, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, analyzer.scope_owner_map, analyzer.references.items, analyzer.symbol_ids.items, analyzer.helper_scope_map);
        var owner: NodeIndex = .none;
        for (parser.ast.nodes.items, 0..) |node, raw| if (node.tag == .function_declaration) {
            owner = @fromBackingInt(@intCast(raw));
        };
        const node = parser.ast.getNode(owner);
        const body = parser.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.body);
        const name = parser.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name);
        const sid = editor.symbol_ids.items[@backingInt(name)].?;
        const symbol = editor.symbols.items[sid];
        try std.testing.expectEqual(case_index != 0, editor.scopes.items[symbol.scope_id.toIndex()].blocksMangling());
        try std.testing.expectEqual(case_index != 0, editor.scopes.items[symbol.origin_scope.toIndex()].blocksMangling());
        const known: KnownUnreachableFunction = .{
            .owner = owner,
            .scope = @fromBackingInt(editor.scope_owner_map.get(@backingInt(owner)).?),
            .params = parser.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.params),
            .body = body,
            .body_scope = if (editor.scope_owner_map.get(@backingInt(body))) |raw| @fromBackingInt(raw) else .none,
        };
        const plan = try editor.captureFunctionRetirementSources(&.{known});
        var changes: std.ArrayList(@import("function_retirement_receipt.zig").ReferenceChange) = .empty;
        for (plan.graph.references.items) |row| {
            if (row.flags.declare or row.node_index.isNone()) continue;
            var inside = false;
            for (plan.subtree) |raw| if (raw == @backingInt(row.node_index)) {
                inside = true;
            };
            if (!inside) continue;
            try editor.removeReference(row.node_index);
            try changes.append(a, .{ .before = row, .after = null });
        }
        const root_index: NodeIndex = @fromBackingInt(@intCast(parser.ast.nodes.items.len - 1));
        const root = parser.ast.getNode(root_index);
        var removed_statements: usize = 0;
        var write: usize = 0;
        for (parser.ast.extra_data.items[root.data.list.start..][0..root.data.list.len]) |raw| {
            if (raw == @backingInt(owner)) {
                removed_statements += 1;
                continue;
            }
            parser.ast.extra_data.items[root.data.list.start + write] = raw;
            write += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), removed_statements);
        parser.ast.nodes.items[@backingInt(root_index)].data.list.len = @intCast(write);
        parser.ast.transformed_root = root_index;
        const positions = try @import("statement_coordinates.zig").collect(a, &parser.ast, root_index);
        const remaining_rows = try a.dupe(Reference, editor.references.items);
        for (remaining_rows) |before| {
            if (before.flags.declare or before.node_index.isNone()) continue;
            const position = positions[@backingInt(before.node_index)].?;
            if (before.stmt_idx == position.stmt_idx and before.scope_stmt_idx == position.scope_stmt_idx) continue;
            try editor.moveReference(before.node_index, before.scope_id, position.stmt_idx, position.scope_stmt_idx);
            var after = before;
            after.stmt_idx = position.stmt_idx;
            after.scope_stmt_idx = position.scope_stmt_idx;
            try changes.append(a, .{ .before = before, .after = after });
            std.debug.print("BUFFER_PARENT_COORD case={d} node={d} top={d}->{d} scope={d}->{d}\n", .{ case_index, @backingInt(before.node_index), before.stmt_idx, after.stmt_idx, before.scope_stmt_idx, after.scope_stmt_idx });
        }
        const receipt: @import("function_retirement_receipt.zig").ApplicationReceipt = .{
            .domain = &parser.ast,
            .reference_changes = changes.items,
            .owner_changes = &.{},
            .provenance_changes = &.{},
            .copies = &.{},
        };
        const before_ids = try a.dupe(?u32, editor.symbol_ids.items);
        const before_rows = try a.dupe(Reference, editor.references.items);
        const before_symbols = try a.dupe(Symbol, editor.symbols.items);
        const before_scopes = try a.dupe(Scope, editor.scopes.items);
        const owner_count = editor.scope_owner_map.count();
        const accepted = try editor.retireSelectedSourceOwnedFunctions(plan, &.{owner}, receipt);
        std.debug.print("BUFFER_PARENT_DYNAMIC case={d} scope={d} origin={d} source_refs={d} accepted={}\n", .{ case_index, @backingInt(symbol.scope_id), @backingInt(symbol.origin_scope), symbol.reference_count, accepted });
        try std.testing.expectEqual(case_index == 0, accepted);
        if (accepted) continue;
        try std.testing.expectEqualSlices(?u32, before_ids, editor.symbol_ids.items);
        try std.testing.expectEqualDeep(before_rows, editor.references.items);
        try std.testing.expectEqualDeep(before_symbols, editor.symbols.items);
        try std.testing.expectEqualDeep(before_scopes, editor.scopes.items);
        try std.testing.expectEqual(owner_count, editor.scope_owner_map.count());
    }
}

test "source function retirement includes only its actual named expression self frame" {
    const Mutation = enum { none, kind, parent, origin, map, owner, name_span, declaration_span, name_tag, foreign_sid };
    for ([_][]const u8{ "(function self(p){const local=p;return local});console.log(42);", "(function self(p){const local=arguments[0];return local});console.log(42);" }) |source| {
        inline for (std.meta.tags(Mutation)) |mutation| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var scanner = try Scanner.init(a, source);
            var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
            parser.configureFromExtension(".js");
            const root = try parser.parse();
            var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
            analyzer.enable_exact_declaration_anchors = true;
            analyzer.collect_unresolved_reference_nodes = true;
            try analyzer.analyze();
            var editor = try analyzer.beginEdit();
            var owner: NodeIndex = .none;
            for (parser.ast.nodes.items, 0..) |node, raw| if (node.tag == .function_expression) {
                owner = @fromBackingInt(@as(u32, @intCast(raw)));
            };
            const node = parser.ast.getNode(owner);
            const scope: ScopeId = @fromBackingInt(editor.scope_owner_map.get(@backingInt(owner)).?);
            const name = parser.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name);
            const sid = editor.symbol_ids.items[@backingInt(name)].?;
            const frame = editor.symbols.items[sid].scope_id;
            try std.testing.expectEqual(frame, editor.scopes.items[scope.toIndex()].parent);
            try std.testing.expectEqual(.block, editor.scopes.items[frame.toIndex()].kind);
            const body = parser.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.body);
            const known: KnownUnreachableFunction = .{ .owner = owner, .scope = scope, .params = parser.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.params), .body = body, .body_scope = if (editor.scope_owner_map.get(@backingInt(body))) |value| @fromBackingInt(value) else .none };
            // Remove the actual source expression statement edge, preserving the
            // function's immutable backing and every known declaration witness.
            const list = &parser.ast.nodes.items[@backingInt(root)].data.list;
            list.start += 1;
            list.len -= 1;
            switch (mutation) {
                .none => {},
                .kind => editor.scopes.items[frame.toIndex()].kind = .function,
                .parent => editor.scopes.items[frame.toIndex()].parent = .none,
                .origin => editor.symbols.items[sid].origin_scope = scope,
                .map => {
                    var values = editor.scope_maps.items[frame.toIndex()].valueIterator();
                    values.next().?.* = sid + 1;
                },
                .owner => try editor.scope_owner_map.put(a, @backingInt(name), frame.toIndex()),
                .name_span => editor.symbols.items[sid].name.end -= 1,
                .declaration_span => editor.symbols.items[sid].declaration_span.end -= 1,
                .name_tag => parser.ast.nodes.items[@backingInt(name)].tag = .identifier_reference,
                .foreign_sid => editor.symbol_ids.items[@backingInt(name)] = sid + 1,
            }
            try std.testing.expectEqual(mutation == .none, try editor.retireUnreachableFunctionSubtree(known));
            if (mutation == .none) {
                const retirement = @import("source_owned_retirement.zig");
                const live_nodes = try @import("../parser/ast_walk.zig").collectReachableNodeIndicesFrom(a, &parser.ast, root);
                var live = try std.DynamicBitSet.initEmpty(a, parser.ast.nodes.items.len);
                for (live_nodes) |raw| live.set(raw);
                try std.testing.expect(editor.source_owned_retirements.contains(sid));
                try std.testing.expect(try retirement.validate(a, &parser.ast, &editor.source_owned_retirements, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &editor.helper_scope_map, .{ .node_scope_provenance = &editor.node_scope_provenance }));
                const coverage = @import("../transformer/symbol_coverage.zig");
                const empty_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
                const empty_origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
                const legacy = try coverage.checkExactQuiet(a, &parser.ast, root, @intCast(parser.ast.nodes.items.len), editor.symbol_ids.items, editor.symbols.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &.{}, &editor.helper_scope_map, &analyzer.unresolved_reference_nodes, &empty_nodes, &empty_origins, .{ .pre_transform_scope_count = editor.scopes.items.len });
                try std.testing.expectEqual(editor.source_owned_retirements.count(), legacy.scope_map_mismatch);
                try std.testing.expect(!legacy.isClean());
                var legacy_strict = try coverage.checkOutputSymbolIdentity(a, &parser.ast, root, @intCast(parser.ast.nodes.items.len), editor.symbol_ids.items, editor.symbols.items, editor.scopes.items, &editor.scope_owner_map, editor.references.items, .{ .unresolved_reference_nodes = &analyzer.unresolved_reference_nodes, .explicit_global_reference_nodes = &empty_nodes, .reference_origin_map = &empty_origins }, null);
                defer legacy_strict.deinit(a);
                var retired_arguments: usize = 0;
                for (editor.source_owned_retirements.values()) |*entry| if (entry.before.synthetic_kind == .implicit_arguments) {
                    retired_arguments += 1;
                };
                try std.testing.expectEqual(retired_arguments, legacy_strict.orphan_symbols);
                var normal = try coverage.checkOutputNormalFormQuiet(a, &parser.ast, root, @intCast(parser.ast.nodes.items.len), editor.symbol_ids.items, editor.symbols.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &.{}, &editor.helper_scope_map, &analyzer.unresolved_reference_nodes, &empty_nodes, &empty_origins, .{ .pre_transform_scope_count = 0 }, &editor.source_owned_retirements, .{ .node_scope_provenance = &editor.node_scope_provenance });
                defer normal.deinit(a);
                try std.testing.expectEqual(@as(usize, 0), normal.retirement_state_mismatch);
                try std.testing.expectEqual(@as(usize, 0), normal.strict.orphan_symbols);
                try std.testing.expect(normal.exact.isClean());
                try std.testing.expect(normal.hasCompleteOutputIdentityBeforeNames());
                const witness = editor.source_owned_retirements.get(sid).?;
                editor.source_owned_retirements.getPtr(sid).?.before.origin_scope = scope;
                try std.testing.expect(!try retirement.validate(a, &parser.ast, &editor.source_owned_retirements, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &editor.helper_scope_map, .{ .node_scope_provenance = &editor.node_scope_provenance }));
                editor.source_owned_retirements.getPtr(sid).?.* = witness;
                editor.symbol_ids.items[@backingInt(name)] = sid;
                try std.testing.expect(!try retirement.validate(a, &parser.ast, &editor.source_owned_retirements, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &editor.helper_scope_map, .{ .node_scope_provenance = &editor.node_scope_provenance }));
                editor.symbol_ids.items[@backingInt(name)] = null;
                editor.scopes.items[frame.toIndex()].subtree_has_direct_eval = true;
                try std.testing.expect(!try retirement.validate(a, &parser.ast, &editor.source_owned_retirements, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &editor.helper_scope_map, .{ .node_scope_provenance = &editor.node_scope_provenance }));
                editor.scopes.items[frame.toIndex()].subtree_has_direct_eval = false;
                try editor.node_scope_provenance.put(a, name, .{ .scope = scope, .source_node = name });
                try std.testing.expect(!try retirement.validate(a, &parser.ast, &editor.source_owned_retirements, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &editor.helper_scope_map, .{ .node_scope_provenance = &editor.node_scope_provenance }));
                _ = editor.node_scope_provenance.remove(name);
                try editor.scope_owner_map.put(a, @backingInt(name), scope.toIndex());
                try std.testing.expect(!try retirement.validate(a, &parser.ast, &editor.source_owned_retirements, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &editor.helper_scope_map, .{ .node_scope_provenance = &editor.node_scope_provenance }));
                _ = editor.scope_owner_map.remove(@backingInt(name));
                try std.testing.expect(!try retirement.validate(a, &parser.ast, &editor.source_owned_retirements, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &editor.helper_scope_map, .{ .symbol_ids = &.{sid}, .node_scope_provenance = &editor.node_scope_provenance }));
                analyzer.applyEdit(try editor.finish());
                const repeated = try analyzer.beginEdit();
                try std.testing.expectEqualDeep(witness.before, repeated.source_owned_retirements.get(sid).?.before);
                try std.testing.expect(try retirement.validate(a, &parser.ast, &repeated.source_owned_retirements, &live, repeated.symbols.items, repeated.symbol_ids.items, repeated.scopes.items, repeated.scope_maps.items, &repeated.scope_owner_map, repeated.references.items, &repeated.helper_scope_map, .{ .node_scope_provenance = &repeated.node_scope_provenance }));
                var data: @import("../bundler/domain/graph/module.zig").ModuleSemanticData = .{
                    .symbols = analyzer.symbols,
                    .scopes = analyzer.scopes.items,
                    .scope_maps = analyzer.scope_maps.items,
                    .scope_owner_map = analyzer.scope_owner_map,
                    .symbol_ids = analyzer.symbol_ids.items,
                    .references = analyzer.references.items,
                    .exported_names = analyzer.exported_names,
                    .unresolved_references = analyzer.unresolved_references,
                    .helper_scope_map = analyzer.helper_scope_map,
                    .node_scope_provenance = analyzer.node_scope_provenance,
                    .source_owned_retirements = analyzer.source_owned_retirements,
                };
                var wire: std.ArrayList(u8) = .empty;
                try @import("../bundler/domain/cache/semantic_codec.zig").serialize(&data, &wire, a);
                var decoded = try @import("../bundler/domain/cache/semantic_codec.zig").deserialize(wire.items, a);
                var cached_edit = try decoded.beginEdit(a, &parser.ast);
                decoded.applyEdit(try cached_edit.finish());
                try std.testing.expect(retirement.equalSymbol(witness.before, decoded.source_owned_retirements.get(sid).?.before));
                try std.testing.expect(try retirement.validate(a, &parser.ast, &decoded.source_owned_retirements, &live, decoded.symbols.items, decoded.symbol_ids, decoded.scopes, decoded.scope_maps, &decoded.scope_owner_map, decoded.references, &decoded.helper_scope_map, .{ .node_scope_provenance = &decoded.node_scope_provenance }));
            }
        }
    }
}

test "default facade materialization preserves the source SID beside a user default binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "const _default = 'user'; export default _default + '!';");
    defer scanner.deinit();
    var parser = @import("../parser/parser.zig").Parser.init(allocator, &scanner);
    parser.is_module = true;
    defer parser.deinit();
    _ = try parser.parse();
    var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    defer analyzer.deinit();
    try analyzer.analyze();
    var source: NodeIndex = .none;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag == .export_default_declaration) source = @fromBackingInt(@intCast(raw));
    }
    try std.testing.expect(!source.isNone());
    const raw = analyzer.symbol_ids.items[@backingInt(source)].?;
    const scope = analyzer.symbols.items[raw].scope_id;
    var editor = try analyzer.beginEdit();
    defer editor.deinit();
    const user = editor.scope_maps.items[scope.toIndex()].get("_default").?;
    try std.testing.expect(user != raw);
    const collision_name = try parser.ast.addString("_default");
    const collision = try parser.ast.addNode(.{ .tag = .binding_identifier, .span = collision_name, .data = .{ .string_ref = collision_name } });
    try std.testing.expectError(error.DuplicateBinding, editor.materializeDefaultExportFacade(source, collision, scope));
    const name = try parser.ast.addString("_default2");
    const binding = try parser.ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    editor.symbol_ids.items[@backingInt(source)] = @intCast(user);
    try std.testing.expectError(error.InvalidSymbol, editor.materializeDefaultExportFacade(source, binding, scope));
    editor.symbol_ids.items[@backingInt(source)] = raw;
    try editor.materializeDefaultExportFacade(source, binding, scope);
    try std.testing.expectEqual(@as(?u32, raw), editor.symbol_ids.items[@backingInt(binding)]);
    try std.testing.expectEqual(@as(?usize, user), editor.scope_maps.items[scope.toIndex()].get("_default"));
    try std.testing.expectEqual(@as(?usize, raw), editor.scope_maps.items[scope.toIndex()].get("_default2"));
    var anchored: usize = 0;
    for (editor.references.items) |row| {
        if (@backingInt(row.symbol_id) == raw and row.flags.declare and row.declaration_node_index == binding) anchored += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), anchored);
}

test "lazy iterator for region requires exact source and generated owner edges" {
    const Mutation = enum { healthy, source, initializer, region, ready, loop, scope, ready_parent, loop_parent, order, initialized_prefix, duplicate_owner, source_layout, loop_layout, region_layout };
    inline for (std.meta.tags(Mutation)) |mutation| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var scanner = try Scanner.init(allocator, "for(let [value]=[1];false;){}");
        var parser = @import("../parser/parser.zig").Parser.init(allocator, &scanner);
        parser.configureFromExtension(".mjs");
        const root = try parser.parse();
        var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(allocator, &parser.ast);
        analyzer.is_module = parser.is_module;
        analyzer.is_strict_mode = parser.is_strict_mode;
        try analyzer.analyze();
        var editor = try analyzer.beginEdit();
        defer editor.deinit();
        editor.scope_history = try @import("scope_frame_history.zig").Recorder.init(allocator, &parser.ast, editor.scopes.items, &editor.scope_owner_map);
        const tree = &parser.ast;
        const source = tree.readExtraNode(tree.getNode(root).data.list.start, 0);
        const original = tree.getNode(source);
        const initializer = tree.readExtraNode(original.data.extra, 0);
        const owned: ScopeId = @fromBackingInt(editor.scope_owner_map.get(@backingInt(source)).?);
        const parent = editor.scopes.items[owned.toIndex()].parent;
        const ready = try tree.addNode(.{ .tag = .block_statement, .span = original.span, .data = .{ .list = try tree.addNodeList(&.{}) } });
        _ = try editor.addScope(if (mutation == .ready_parent) parent else owned, ready, .block, false);
        const loop_extra = try tree.addExtras(&.{ @backingInt(NodeIndex.none), @backingInt(tree.readExtraNode(original.data.extra, 1)), @backingInt(tree.readExtraNode(original.data.extra, 2)), @backingInt(tree.readExtraNode(original.data.extra, 3)) });
        const loop = try tree.addNode(.{ .tag = .for_statement, .span = original.span, .data = .{ .extra = loop_extra } });
        _ = try editor.addScope(if (mutation == .loop_parent) parent else owned, loop, .block, false);
        const children: []const NodeIndex = if (mutation == .order) &.{ loop, ready } else if (mutation == .initialized_prefix) &.{ initializer, ready, loop } else &.{ ready, loop };
        const region = try tree.addNode(.{ .tag = .block_statement, .span = original.span, .data = .{ .list = try tree.addNodeList(children) } });
        if (mutation == .duplicate_owner) _ = try editor.addScope(parent, region, .block, false);
        if (mutation == .source_layout) tree.nodes.items[@backingInt(source)].data.extra = @intCast(tree.extra_data.items.len);
        if (mutation == .loop_layout) tree.nodes.items[@backingInt(loop)].data.extra = @intCast(tree.extra_data.items.len);
        if (mutation == .region_layout) tree.nodes.items[@backingInt(region)].data.list.start = @intCast(tree.extra_data.items.len);
        const result = editor.publishIteratorForRegion(
            if (mutation == .source) ready else source,
            if (mutation == .initializer) .none else initializer,
            if (mutation == .region) source else region,
            if (mutation == .ready) loop else ready,
            if (mutation == .loop) ready else loop,
            if (mutation == .scope) .none else owned,
        );
        if (mutation == .healthy) {
            try result;
            try std.testing.expect(!editor.scope_owner_map.contains(@backingInt(source)));
            try std.testing.expectEqual(@backingInt(owned), editor.scope_owner_map.get(@backingInt(region)).?);
        } else if (mutation == .scope or mutation == .ready_parent or mutation == .loop_parent) {
            try std.testing.expectError(error.InvalidScope, result);
        } else if (mutation == .duplicate_owner) {
            try std.testing.expectError(error.ScopeOwnerConflict, result);
        } else try std.testing.expectError(error.InvalidNode, result);
    }
}

test "iterator Reference for publication rejects foreign source scope and reset identities" {
    const Mutation = enum { healthy, healthy_label, wrong_source, wrong_loop, wrong_region, region_parent, body_parent, scope, history, source_reset, reference_scope, reset_value, label_edge, body_children };
    inline for (std.meta.tags(Mutation)) |mutation| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var scanner = try Scanner.init(allocator, "var outside=0; outer:for(let value=0;false;){continue outer;}");
        var parser = @import("../parser/parser.zig").Parser.init(allocator, &scanner);
        parser.configureFromExtension(".mjs");
        const root = try parser.parse();
        var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(allocator, &parser.ast);
        analyzer.is_module = parser.is_module;
        analyzer.is_strict_mode = parser.is_strict_mode;
        try analyzer.analyze();
        var editor = try analyzer.beginEdit();
        defer editor.deinit();
        editor.scope_history = try @import("scope_frame_history.zig").Recorder.init(allocator, &parser.ast, editor.scopes.items, &editor.scope_owner_map);
        const tree = &parser.ast;
        const label = tree.readExtraNode(tree.getNode(root).data.list.start, 1);
        const source = tree.getNode(label).data.binary.right;
        const original = tree.getNode(source);
        const owned: ScopeId = @fromBackingInt(editor.scope_owner_map.get(@backingInt(source)).?);
        const parent = editor.scopes.items[owned.toIndex()].parent;
        const region = try tree.addNode(.{ .tag = .block_statement, .span = original.span, .data = .{ .list = try tree.addNodeList(&.{}) } });
        const region_scope = try editor.addScope(if (mutation == .region_parent) owned else parent, region, .block, false);
        const body = try tree.addNode(.{ .tag = .block_statement, .span = original.span, .data = .{ .list = try tree.addNodeList(&.{source}) } });
        const body_scope = try editor.addScope(if (mutation == .body_parent) parent else region_scope, body, .block, false);
        const duplicate = try tree.addNode(original);
        const use_label = mutation == .healthy_label or mutation == .label_edge;
        if (use_label) {
            var copied = tree.getNode(label);
            copied.data.binary.right = if (mutation == .label_edge) duplicate else source;
            const output_label = try tree.addNode(copied);
            tree.nodes.items[@backingInt(body)].data.list = try tree.addNodeList(&.{output_label});
        }
        if (mutation == .body_children) tree.nodes.items[@backingInt(body)].data.list = try tree.addNodeList(&.{ source, duplicate });
        const catch_body = try tree.addNode(.{ .tag = .block_statement, .span = original.span, .data = .{ .list = try tree.addNodeList(&.{}) } });
        const caught = try tree.addNode(.{ .tag = .catch_clause, .span = original.span, .data = .{ .binary = .{ .left = .none, .right = catch_body, .flags = 0 } } });
        const caught_scope = try editor.addScope(region_scope, caught, .catch_clause, false);
        _ = try editor.addScope(caught_scope, catch_body, .block, false);
        const final = try tree.addNode(.{ .tag = .block_statement, .span = original.span, .data = .{ .list = try tree.addNodeList(&.{}) } });
        _ = try editor.addScope(region_scope, final, .block, false);
        const statement = try tree.addNode(.{ .tag = .try_statement, .span = original.span, .data = .{ .ternary = .{ .a = body, .b = caught, .c = final } } });
        var prefix: [2]NodeIndex = undefined;
        for (&prefix, 0..) |*slot, offset| {
            const name = try tree.addString(if (offset == 0) "record" else "thrown");
            const temp = try editor.reserveSyntheticTempSymbol(name, original.span, region_scope);
            const sid: SymbolId = if (mutation == .source_reset and offset == 0)
                @fromBackingInt(@as(u32, @intCast(editor.scope_maps.items[parent.toIndex()].get("outside").?)))
            else
                temp;
            const reference = try tree.addNode(.{ .tag = .identifier_reference, .span = original.span, .data = .{ .string_ref = editor.symbols.items[@backingInt(sid)].name } });
            try editor.addReference(reference, sid, if (mutation == .reference_scope and offset == 0) owned else region_scope, .{ .write = true }, Reference.NO_STMT, Reference.NO_STMT);
            const value = if (offset == 0) value: {
                const zero = try tree.addNode(.{ .tag = .numeric_literal, .span = try tree.addString("0"), .data = .{ .none = 0 } });
                break :value try tree.addNode(.{ .tag = .unary_expression, .span = original.span, .data = .{ .extra = try tree.addExtras(&.{ @backingInt(zero), @backingInt(@import("../lexer/token.zig").Kind.kw_void) }) } });
            } else try tree.addNode(.{ .tag = .boolean_literal, .span = try tree.addString(if (mutation == .reset_value) "true" else "false"), .data = .{ .none = if (mutation == .reset_value) 1 else 0 } });
            const assignment = try tree.addNode(.{ .tag = .assignment_expression, .span = original.span, .data = .{ .binary = .{ .left = reference, .right = value, .flags = 0 } } });
            slot.* = try tree.addNode(.{ .tag = .expression_statement, .span = original.span, .data = .{ .unary = .{ .operand = assignment, .flags = 0 } } });
        }
        tree.nodes.items[@backingInt(region)].data.list = try tree.addNodeList(&.{ prefix[0], prefix[1], statement });
        if (mutation == .history) for (editor.scope_history.source_owners) |*row| {
            if (row.owner.node == source) row.scope = parent;
        };
        const result = editor.publishIteratorForReferenceRegion(
            if (mutation == .wrong_source) region else source,
            if (use_label) label else .none,
            if (mutation == .wrong_region) source else region,
            body,
            if (mutation == .wrong_loop) duplicate else source,
            if (mutation == .scope) .none else owned,
        );
        if (mutation == .healthy or mutation == .healthy_label) {
            try result;
            try std.testing.expectEqual(body_scope, editor.scopes.items[owned.toIndex()].parent);
            try std.testing.expectEqual(@backingInt(owned), editor.scope_owner_map.get(@backingInt(source)).?);
        } else if (mutation == .region_parent or mutation == .body_parent or mutation == .scope) {
            try std.testing.expectError(error.InvalidScope, result);
        } else if (mutation == .source_reset or mutation == .reference_scope) {
            try std.testing.expectError(error.InvalidSymbol, result);
        } else try std.testing.expectError(error.InvalidNode, result);
    }
}

test "removeUnreachableDeclarations does what removeDeclarationAtNode does for each of them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const NodeSet = @import("../parser/ast_walk.zig").NodeMap(void);
    var ast = Ast.init(a, "");
    var editors: [2]SemanticEditor = undefined;
    var bindings: [5]NodeIndex = undefined;
    for (&bindings, 0..) |*binding, i| {
        const name = try ast.addString(try std.fmt.allocPrint(a, "name{d}", .{i}));
        binding.* = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    }
    for (&editors) |*editor| {
        editor.* = try SemanticEditor.init(a, &ast, &.{}, &.{}, &.{}, .empty, &.{}, &.{}, .empty);
        const root = try editor.addScope(.none, .none, .global, false);
        for (bindings) |binding| _ = try editor.declare(binding, ast.getNode(binding).span, Span.EMPTY, root, .variable_let, 0, 0);
    }
    var reachable: NodeSet = .empty;
    for ([_]usize{ 0, 3 }) |i| try reachable.put(a, @backingInt(bindings[i]), {});
    try editors[0].removeUnreachableDeclarations(&reachable, null);
    for ([_]usize{ 4, 2, 1 }) |i| {
        const id: SymbolId = @fromBackingInt(editors[1].symbol_ids.items[@backingInt(bindings[i])].?);
        _ = try editors[1].removeDeclarationAtNode(bindings[i], id);
    }
    try std.testing.expectEqual(@as(usize, 2), editors[0].references.items.len);
    for (editors[0].references.items, editors[1].references.items) |batched, single| try std.testing.expectEqual(single, batched);
    for (editors[0].symbols.items, editors[1].symbols.items) |batched, single| try std.testing.expectEqual(single.reference_count, batched.reference_count);

    // A row that is there twice is refused before anything changes.
    var twice = try SemanticEditor.init(a, &ast, editors[1].symbols.items, editors[1].scopes.items, editors[1].scope_maps.items, editors[1].scope_owner_map, editors[1].references.items, editors[1].symbol_ids.items, .empty);
    try twice.references.append(a, twice.references.items[0]);
    var nothing: NodeSet = .empty;
    try std.testing.expectError(error.DuplicateBinding, twice.removeUnreachableDeclarations(&nothing, null));
    try std.testing.expectEqual(@as(usize, 3), twice.references.items.len);
}

test "transform snapshots reserve exact source rows and grow independently" {
    const a = std.testing.allocator;
    var scanner = try Scanner.init(a, "export function read(x) { const value = [x, x]; return value; }");
    defer scanner.deinit();
    var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
    defer parser.deinit();
    parser.is_module = true;
    _ = try parser.parse();
    var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = true;
    try analyzer.analyze();
    var ast = try parser.ast.cloneForTransformer(a);
    defer ast.deinit();
    try std.testing.expectEqual(parser.ast.nodes.items.len * 2, ast.nodes.capacity);
    try std.testing.expectEqual(parser.ast.extra_data.items.len * 21 / 10, ast.extra_data.capacity);
    var edit = try SemanticEditor.init(a, &ast, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, analyzer.scope_owner_map, analyzer.references.items, analyzer.symbol_ids.items, analyzer.helper_scope_map);
    defer edit.deinit();
    inline for (.{ "symbols", "references", "symbol_ids", "scopes", "scope_maps" }) |field| {
        const copy = @field(edit, field);
        const original = @field(analyzer, field);
        try std.testing.expectEqual(original.items.len, copy.capacity);
        try std.testing.expectEqual(original.items.len, copy.items.len);
        if (original.items.len != 0) try std.testing.expect(original.items.ptr != copy.items.ptr);
    }
    const before = analyzer.symbol_ids.items.len;
    try edit.symbol_ids.append(a, null);
    try std.testing.expectEqual(before, analyzer.symbol_ids.items.len);
    try std.testing.expectEqualSlices(?u32, analyzer.symbol_ids.items, edit.symbol_ids.items[0..before]);
}
