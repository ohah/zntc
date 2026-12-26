const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const lost = @import("../failure.zig").lost;
const ast_mod = @import("../../parser/ast.zig");
const token_mod = @import("../../lexer/token.zig");
const es_helpers = @import("../es_helpers.zig");
const es2015_class = @import("../es2015_class.zig");
const es2020 = @import("../es2020.zig");
const Scanner = @import("../../lexer/scanner.zig").Scanner;
const ScopeId = @import("../../semantic/scope.zig").ScopeId;
const Symbol = @import("../../semantic/symbol.zig").Symbol;

const Node = ast_mod.Node;
const Tag = Node.Tag;
const NodeIndex = ast_mod.NodeIndex;
const Span = token_mod.Span;
const Error = @import("../failure.zig").Error;

fn reanchorCopiedBinding(self: anytype, source: NodeIndex, node: NodeIndex, raw_symbol_id: u32) Error!void {
    if (self.semantic_editor) |*editor| {
        editor.attachCopiedBinding(source, node, @fromBackingInt(@intCast(raw_symbol_id))) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return giveUp(self, "copied binding lost exact declaration identity: {s}", .{@errorName(err)});
        };
    }
}

/// 리프/불변 노드를 identity 로 반환한다 - 새 NodeIndex 를 할당하지 않음.
/// 통합 AST 에서는 parser/transformer 가 같은 배열을 공유하므로 old_idx 그대로
/// 유효하며, Symbol 의 NodeIndex 필드(`single_read_node` 등)가 stale 되지 않는다.
/// 내용이 변하는 리프(unicode escape lowering 등)는 여전히 `self.ast.addNode`
/// 로 새 노드를 만들어야 한다 - 이 함수는 "값 그대로 복제" 경로 전용.
pub fn copyNodeDirect(self: anytype, idx: NodeIndex) Error!NodeIndex {
    _ = self;
    return idx;
}

/// Whether a visited node with the children it had stays what it is. `idx` is none when the caller
/// needs a node of its own. A copy costs more than the node: its symbol, scope and origin are asked
/// for and written again, and every node above it has to be copied as well.
pub fn keepsNode(self: anytype, idx: NodeIndex) bool {
    return self.keeps_unchanged_nodes and !idx.isNone();
}

/// ES2015 block scoping 격리: outer scope 와 충돌하는 inner `let`/`const` 가
/// 심볼 표(`block_rename_map`)에 새 이름이 있으면 `name$N` 으로 치환된 새 노드 반환.
/// identifier_reference / binding_identifier / assignment_target_identifier 가 공유.
/// 호출 후 새 노드의 symbol_id 를 반드시 전파 - 누락 시 linker rename 미적용으로
/// 정의/사용 비대칭 (`acc = acc$1 + n` 같은 strict-mode ReferenceError) 발생.
pub fn tryRenameIdentifierLike(
    self: anytype,
    idx: NodeIndex,
    comptime tag: Tag,
) Error!?NodeIndex {
    if (self.block_rename_map == null) return null;
    const new_name = renamedNameOf(self, idx) orelse return null;
    // 생성된 참조를 generator 등이 다시 방문해도 이름이 같으면 정체성을 유지한다.
    // 새 노드가 필요하지 않은데 복사하면 기존 Reference와 사용 횟수가 끊긴다.
    if (std.mem.eql(u8, self.ast.getText(self.ast.getNode(idx).data.string_ref), new_name)) return idx;
    const new_span = try self.ast.addString(new_name);
    const new_idx = try self.ast.addNode(.{
        .tag = tag,
        .span = new_span,
        .data = .{ .string_ref = new_span },
    });
    try self.propagateSymbolId(idx, new_idx);
    if (tag == .binding_identifier and self.getSymbolIdAt(idx) != null)
        try self.reanchorRenamedSourceBinding(idx, new_idx);
    if (tag == .identifier_reference or tag == .assignment_target_identifier) {
        _ = self.replaceUserReferenceWithCopy(idx, new_idx) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return giveUp(self, "renamed reference lost semantic evidence: {s}", .{@errorName(err)});
        };
    }
    return new_idx;
}

/// 심볼 표(`block_rename_map`)만 본 새 이름 — 이름 스택으로 떨어지지 않는다.
pub fn tableRenameOf(self: anytype, idx: NodeIndex) ?[]const u8 {
    const m = if (self.block_rename_map) |*mm| mm else return null;
    const i = @backingInt(idx);
    if (i >= self.symbol_ids.items.len) return null;
    const sid = self.symbol_ids.items[i] orelse return null;
    return m.get(sid);
}

/// 이 식별자 노드의 블록 스코핑 새 이름 — 심볼 표(`block_rename_map`)로 찾는다 (#4760).
pub fn renamedNameOf(self: anytype, idx: NodeIndex) ?[]const u8 {
    return tableRenameOf(self, idx);
}

/// 변환 시작에 심볼 표를 만든다. es5 블록 스코핑을 낮추고 분석기 스코프가 있을 때만.
pub fn buildBlockRenameMap(self: anytype) Error!void {
    const lower_block_scoping = self.options.unsupported.block_scoping;
    const lower_parameter_object_rest = self.options.unsupported.object_spread;
    const lower_class_fields = self.options.unsupported.class_field or !self.options.use_define_for_class_fields;
    const lower_lexical_arguments = self.options.unsupported.arrow or self.options.unsupported.generator or
        self.options.unsupported.async_await or self.options.unsupported.async_generator;
    if (!lower_block_scoping and !lower_parameter_object_rest and !lower_class_fields and !lower_lexical_arguments and
        !@import("../native_parameter_cells.zig").hasPotentialClassWork(self)) return;
    if (self.scopes.len == 0) return;
    try @import("../parameter_environment.zig").renameParametersHiddenByFunctions(self);
    var parameter_renames = try @import("../parameter_environment.zig").splitMergedParameterBodyVars(self);
    defer parameter_renames.deinit(self.allocator);
    var existing_parameter_renames = try @import("../parameter_environment.zig").collectRenames(self);
    defer existing_parameter_renames.deinit(self.allocator);
    var runtime_global_renames: @import("../block_rename_table.zig").Table = .empty;
    defer runtime_global_renames.deinit(self.allocator);
    if (self.options.unsupported.object_spread and !self.options.emit_runtime_helper_imports) {
        try @import("../runtime_builtin_global_roles.zig").inspectRootSourceBindings(self, &.{ .object, .reflect }, &runtime_global_renames);
        if (runtime_global_renames.count() != 0) {
            // Only a reachable source object spread activates these raw helper
            // roles. Source SIDs are selected above; AST text never finds one.
            const source_root: NodeIndex = @fromBackingInt(@intCast(self.parser_node_count - 1));
            const reachable = try @import("../../parser/ast_walk.zig").collectReachableNodeIndicesFrom(self.allocator, self.ast, source_root);
            defer self.allocator.free(reachable);
            var active = false;
            for (reachable) |raw| {
                const node = self.ast.getNode(@fromBackingInt(@intCast(raw)));
                if (node.tag != .object_expression) continue;
                var properties = self.ast.iterateExtraList(node.data.list);
                while (properties.next()) |property| {
                    if (self.ast.getNode(property).tag == .spread_element) {
                        active = true;
                        break;
                    }
                }
                if (active) break;
            }
            if (!active) runtime_global_renames.clearRetainingCapacity() else if (self.scopes[0].blocksMangling()) {
                self.spread_intrinsics_isolated = true;
                runtime_global_renames.clearRetainingCapacity();
            }
        }
    }
    if (self.effectivePrivateLoweringPlan().fields and !self.options.emit_runtime_helper_imports) {
        const roles = @import("../runtime_builtin_global_roles.zig");
        var weak_map_renames: @import("../block_rename_table.zig").Table = .empty;
        defer weak_map_renames.deinit(self.allocator);
        try roles.collectRootSourceBindings(self, &.{.weak_map}, &weak_map_renames);
        if (weak_map_renames.count() != 0 and try roles.hasPrivateWrite(self, @fromBackingInt(@as(u32, @intCast(self.parser_node_count - 1))))) {
            var bindings = weak_map_renames.keyIterator();
            while (bindings.next()) |sid| try runtime_global_renames.put(self.allocator, sid.*, {});
        }
    }
    if (self.lexical_tdz_plan) |plan| if (plan.hasDemand()) {
        const globals = @import("../runtime_builtin_global_roles.zig");
        try globals.collectRootSourceBindings(self, &.{ .reference_error, .type_error }, &runtime_global_renames);
    };
    if (!self.options.emit_runtime_helper_imports and self.options.unsupported.destructuring and self.options.unsupported.block_scoping) {
        const globals = @import("../runtime_builtin_global_roles.zig");
        var symbol_candidates: @import("../block_rename_table.zig").Table = .empty;
        defer symbol_candidates.deinit(self.allocator);
        try globals.collectRootSourceBindings(self, &.{.symbol}, &symbol_candidates);
        if (symbol_candidates.count() != 0) {
            const ast_walk = @import("../../parser/ast_walk.zig");
            var pending: std.ArrayList(NodeIndex) = .empty;
            defer pending.deinit(self.allocator);
            try pending.append(self.allocator, @fromBackingInt(self.parser_node_count - 1));
            while (pending.pop()) |node| {
                if (node.isNone()) continue;
                const source = self.ast.getNode(node);
                if (source.tag == .array_pattern) {
                    var selected = symbol_candidates.keyIterator();
                    while (selected.next()) |sid| try runtime_global_renames.put(self.allocator, sid.*, {});
                    break;
                }
                var children = ast_walk.children(self.ast, source);
                while (children.next()) |child| try pending.append(self.allocator, child);
            }
        }
    }
    // Constructor bindings that hide a name a lowered field initializer reads
    // are renamed like a split parameter environment (#5668).
    var field_capture_blocks: @import("../block_rename_table.zig").Table = .empty;
    defer field_capture_blocks.deinit(self.allocator);
    var field_capture_renames = try @import("../parameter_environment.zig").collectFieldCaptureRenames(self, &field_capture_blocks);
    defer field_capture_renames.deinit(self.allocator);
    var field_captures = field_capture_renames.keyIterator();
    while (field_captures.next()) |id| try parameter_renames.put(self.allocator, id.*, {});
    const symbols = if (self.semantic_editor) |*editor| editor.symbols.items else self.symbols;
    var existing_renames = existing_parameter_renames.keyIterator();
    while (existing_renames.next()) |id| try parameter_renames.put(self.allocator, id.*, {});
    const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
    const scope_maps = if (self.semantic_editor) |*editor| editor.scope_maps.items else self.scope_maps;
    const references = if (self.semantic_editor) |*editor| editor.references.items else self.references;
    var arguments_capture_scopes: @import("../live_arguments.zig").CaptureScopes = .{};
    defer arguments_capture_scopes.deinit(self.allocator);
    const capture_scopes_complete = if (self.semantic_edit_enabled and lower_lexical_arguments)
        try @import("../live_arguments.zig").collectCaptureScopes(self, self.allocator, &arguments_capture_scopes)
    else
        false;
    const Ctx = struct {
        fn nameOf(ctx: *const anyopaque, s: @import("../../semantic/symbol.zig").Symbol) []const u8 {
            const ast: *const @import("../../parser/ast.zig").Ast = @ptrCast(@alignCast(ctx));
            return ast.getText(s.name);
        }
    };
    var table: @import("../block_rename_table.zig").Table = .empty;
    defer table.deinit(self.allocator);
    var parameter_scopes = try @import("../parameter_environment.zig").parameterScopesByBody(self);
    defer parameter_scopes.deinit(self.allocator);
    if (lower_block_scoping) {
        const unresolved = self.unresolved_references orelse return;
        const source_ast = self.semantic_source_ast;
        var nfe_names: ?@import("../nfe_name_environment.zig").Set = null;
        if (source_ast) |source| nfe_names = try @import("../nfe_name_environment.zig").collect(self.allocator, .{
            .source = source,
            .source_node_count = self.parser_node_count,
            .symbols = symbols,
            .scopes = scopes,
            .symbol_ids = self.symbol_ids.items,
            .owners = &self.scope_owner_map,
            .references = references,
        });
        defer if (nfe_names) |*names| names.deinit(self.allocator);
        table = try @import("../block_rename_table.zig").build(self.allocator, .{
            .source_ast = source_ast,
            .nfe_self_bindings = if (nfe_names) |*names| names else null,
            .parameter_scopes = &parameter_scopes,
            .scopes = scopes,
            .symbols = symbols,
            .scope_maps = scope_maps,
            .references = references,
            .unresolved = unresolved,
            .ctx = self.ast,
            .nameOf = Ctx.nameOf,
        });
        var block_captures = field_capture_blocks.keyIterator();
        while (block_captures.next()) |id| if (!scopes[symbols[id.*].scope_id.toIndex()].blocksMangling()) try table.put(self.allocator, id.*, {});
    }
    var map: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    errdefer map.deinit(self.allocator);
    if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
    const arena = self.name_arena.?.allocator();
    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    defer reserved.deinit(self.allocator);
    for (symbols) |sym| try reserved.put(self.allocator, try canonicalIdentifier(arena, self.ast.getText(sym.name)), {});
    if (self.unresolved_references) |unresolved| {
        var globals = unresolved.keyIterator();
        while (globals.next()) |name| try reserved.put(self.allocator, try canonicalIdentifier(arena, name.*), {});
    }
    const live_arguments = @import("../live_arguments.zig");
    const LivePlan = struct { id: u32, name: []const u8, owner: live_arguments.Owner };
    var live_plans: std.ArrayList(LivePlan) = .empty;
    defer live_plans.deinit(self.allocator);
    // 심볼 번호 순서로 이름을 매겨 결정적으로 만든다.
    for (symbols, 0..) |sym, i| {
        const annex_role = @import("../../semantic/annex_b_function.zig").forSymbol(symbols, @fromBackingInt(@as(u32, @intCast(i)))) catch
            return giveUp(self, "invalid native Annex B name allocation role", .{});
        if (annex_role) |role| if (role.state == .native) {
            // Source syntax still performs V=L. Only a previously allocated
            // exact V alias may change this group's spelling; L never receives
            // an independent lexical-block rename.
            if (map.get(@backingInt(role.variable))) |name| try map.put(self.allocator, @intCast(i), name);
            continue;
        };
        const parameter_rename = parameter_renames.contains(@intCast(i));
        const block_rename = lower_block_scoping and table.contains(@intCast(i));
        const runtime_global_rename = runtime_global_renames.contains(@intCast(i));
        // Explicit lexical bindings do not use a function's implicit arguments
        // object. Give that exact binding a non-special spelling so generated
        // ordinary functions can close over its live cell, including writes.
        const engine_owner: ?live_arguments.Owner = if (self.semantic_edit_enabled and lower_lexical_arguments and
            sym.synthetic_kind == .implicit_arguments and sym.scope_id.toIndex() < scopes.len and !scopes[sym.scope_id.toIndex()].blocksMangling())
        blk: {
            if (capture_scopes_complete and
                !live_arguments.requiresLiveCell(@intCast(i), &arguments_capture_scopes)) break :blk null;
            break :blk live_arguments.cellOwner(self, sym.scope_id);
        } else null;
        const namespace_property = if (self.namespace_member_owners) |members| members.contains(@intCast(i)) else false;
        const arguments_rename = engine_owner != null or (lower_lexical_arguments and sym.synthetic_kind == null and !namespace_property and
            (sym.kind == .parameter or sym.kind == .variable_let or sym.kind == .variable_const or
                (sym.kind == .variable_var and live_arguments.isArrowLocal(self, sym.scope_id))) and
            sym.scope_id.toIndex() < scopes.len and !scopes[sym.scope_id.toIndex()].blocksMangling() and
            std.mem.eql(u8, try canonicalIdentifier(arena, self.ast.getText(sym.name)), "arguments"));
        if (!block_rename and !parameter_rename and !arguments_rename and !runtime_global_rename) continue;
        const base_name = try canonicalIdentifier(arena, self.ast.getText(sym.name));
        const name = while (true) {
            self.block_rename_counter += 1;
            const candidate = try std.fmt.allocPrint(arena, "{s}${d}", .{ base_name, self.block_rename_counter });
            if (!reserved.contains(candidate)) break candidate;
        };
        try reserved.put(self.allocator, name, {});
        try map.put(self.allocator, @intCast(i), name);
        if (engine_owner) |owner| try live_plans.append(self.allocator, .{ .id = @intCast(i), .name = name, .owner = owner });
        if (parameter_rename) {
            if (sym.scope_id.toIndex() < scopes.len and scopes[sym.scope_id.toIndex()].blocksMangling()) {
                try @import("semantic_edit.zig").renameParameterEnvironmentBindingForDynamicBody(self, @intCast(i), name);
            } else {
                try @import("semantic_edit.zig").renameParameterEnvironmentBinding(self, @intCast(i), name);
            }
        }
    }
    for (live_plans.items) |plan| try live_arguments.prepare(self, plan.id, plan.name, plan.owner);
    self.block_rename_map = map;
    try @import("../parameter_environment.zig").collectInferredNames(self, &parameter_renames);
    try @import("../parameter_environment.zig").collectInferredNames(self, &runtime_global_renames);
}

/// Source spellings such as x, \\u0078 and \\u{78} reserve the same JS name.
/// The parser already validated identifiers; reuse the cooked-name decoder
/// instead of introducing another Unicode escape parser for fresh aliases.
fn canonicalIdentifier(allocator: std.mem.Allocator, name: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, name, '\\') == null) return name;
    var decoded: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < name.len) {
        const cp = @import("../cooked_name.zig").nextCookedCp(name, &i) orelse return name;
        var bytes: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &bytes) catch return name;
        try decoded.appendSlice(allocator, bytes[0..len]);
    }
    return decoded.toOwnedSlice(allocator);
}

/// 클래스 이름 노드에서 Span 추출. 익명 클래스(none)면 null 반환.
/// ES2022 static block의 this -> 클래스 이름 치환에 사용.
pub fn getClassNameSpan(self: anytype, name_idx: NodeIndex) ?Span {
    if (name_idx.isNone()) return null;
    return self.ast.getNode(name_idx).data.string_ref;
}

/// symbol_ids를 target_idx까지 null로 확장.
fn ensureSymbolIds(self: anytype, target_idx: usize) Error!void {
    if (self.symbol_ids.items.len <= target_idx) {
        const needed = target_idx + 1 - self.symbol_ids.items.len;
        try self.symbol_ids.appendNTimes(self.allocator, null, needed);
    }
}

/// 합성 노드(`synthetic_idents`, 누락 검사기가 켜졌을 때만 기록)에서 물려받은 노드도 합성이다 —
/// 합성 바인딩을 원래 노드로 삼아 다시 만든 바인딩·참조(es5 클래스 낮추기의 `function Foo`)를
/// 사용자 식별자 누락으로 세지 않게 한다.
fn inheritSynthetic(self: anytype, from: NodeIndex, to: NodeIndex) Error!void {
    const set = if (self.synthetic_idents) |*s| s else return;
    if (from.isNone() or to.isNone()) return;
    if (set.contains(@backingInt(from))) try set.put(self.allocator, @backingInt(to), {});
}

fn recordReferenceOrigin(self: anytype, source: NodeIndex, clone: NodeIndex) Error!void {
    if (!self.semantic_edit_enabled or source.isNone() or clone.isNone() or source == clone) return;
    const source_tag = self.ast.getNode(source).tag;
    const clone_tag = self.ast.getNode(clone).tag;
    const source_is_ref = source_tag == .identifier_reference or source_tag == .assignment_target_identifier or source_tag == .jsx_identifier;
    const clone_is_ref = clone_tag == .identifier_reference or clone_tag == .assignment_target_identifier;
    if (!source_is_ref or !clone_is_ref) return;
    const has_symbol = self.getSymbolIdAt(source) != null;
    const source_raw = @backingInt(source);
    const origin = self.reference_origin_map.get(source_raw) orelse source_raw;
    const explicit_globals = &self.explicit_global_reference_nodes;
    const unresolved = self.unresolved_reference_nodes;
    const has_external_origin = explicit_globals.contains(source_raw) or explicit_globals.contains(origin) or
        (if (unresolved) |nodes| nodes.contains(source_raw) or nodes.contains(origin) else false);
    const tracked_helper = self.tracked_runtime_helper_ref_index.get(source_raw);
    const has_capture_origin = self.capture_ref_by_origin.contains(source_raw);
    if (!has_symbol and !has_external_origin and tracked_helper == null and !has_capture_origin and self.synthetic_idents == null) return;
    const key = @backingInt(clone);
    // A replaced user reference can become a generated capture reference in
    // visitNodeInner. Its exact capture origin was recorded at construction;
    // the source user's Reference must not overwrite that new identity.
    if (self.capture_ref_by_origin.contains(key)) return;
    if (self.reference_origin_map.get(key)) |existing| {
        if (existing == key and @import("../static_class_capture.zig").validOwnReferenceOrigin(self, clone)) return;
        if (existing != origin) return giveUp(self, "reference clone has conflicting origins", .{});
        return;
    }
    try self.reference_origin_map.put(self.allocator, key, origin);
    if (tracked_helper) |tracked_index| {
        if (tracked_index >= self.tracked_runtime_helper_refs.items.len)
            return giveUp(self, "runtime helper clone lost its exact source record", .{});
        const symbol_id = self.tracked_runtime_helper_refs.items[tracked_index].symbol_id;
        try self.markRuntimeHelperRef(clone);
        try self.trackRuntimeHelperRefWithId(clone, @fromBackingInt(@intCast(symbol_id)));
    }
}

/// 파서 노드 -> 트랜스포머 노드로 symbol_id 전파.
/// 통합 AST에서는 old_idx와 new_idx가 같은 배열의 인덱스.
fn copyExpressionScopeProvenance(self: anytype, src_idx: NodeIndex, dst_idx: NodeIndex) Error!void {
    if (src_idx == dst_idx) return;
    const source = if (self.semantic_editor) |*editor|
        editor.node_scope_provenance.get(src_idx)
    else
        self.transformed_node_scope_provenance.get(src_idx) orelse self.node_scope_provenance.get(src_idx);
    if (source) |scope| {
        try self.transformed_node_scope_provenance.put(self.allocator, dst_idx, scope);
        self.node_scope_provenance_changed = true;
        if (self.semantic_editor) |*editor| editor.copyNodeScopeProvenance(src_idx, dst_idx) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return giveUp(self, "copied expression lost its exact scope provenance", .{});
        };
    }
}

fn copyDeferredGeneratorForInReference(self: anytype, src_raw: u32, dst_idx: NodeIndex) Error!void {
    if (src_raw == @backingInt(dst_idx)) return;
    const owner = self.deferred_generator_for_in_body_ref_scopes.get(src_raw) orelse return;
    const symbol_id = self.exact_output_ref_symbol_ids.get(src_raw) orelse
        return giveUp(self, "deferred generator for-in reference lost its exact SymbolId before copy", .{});
    try self.trackExactOutputReference(dst_idx, symbol_id);
    const dst_raw = @backingInt(dst_idx);
    if (self.deferred_generator_for_in_body_ref_scopes.get(dst_raw)) |existing| {
        if (existing != owner)
            return giveUp(self, "copied generator for-in reference changed its deferred owner", .{});
    } else {
        try self.deferred_generator_for_in_body_ref_scopes.put(self.allocator, dst_raw, owner);
    }
}

/// `propagateSymbolId` for a node that stayed: it has what it had, except for a name that an
/// earlier step has chosen for it.
fn settleSymbolId(self: anytype, idx: NodeIndex) Error!void {
    if (self.symbol_ids.items.len == 0 or idx.isNone()) return;
    const raw = @backingInt(idx);
    if (self.capture_ref_by_origin.contains(raw)) return;
    if (self.exact_output_ref_symbol_ids.get(raw)) |exact| {
        try ensureSymbolIds(self, raw);
        self.symbol_ids.items[raw] = exact;
        return;
    }
    if (self.tracked_runtime_helper_ref_index.contains(raw)) return;
    try ensureSymbolIds(self, raw);
    if (self.ast.getNode(idx).tag == .binding_identifier) {
        if (self.symbol_ids.items[raw]) |sid| try reanchorCopiedBinding(self, idx, idx, sid);
    }
}

pub fn propagateSymbolId(self: anytype, old_idx: NodeIndex, new_idx: NodeIndex) Error!void {
    if (old_idx == new_idx) return settleSymbolId(self, new_idx);
    try inheritSynthetic(self, old_idx, new_idx);
    // `_arguments` stands in for a top-level `arguments`; it is a binding of
    // its own and must not carry the record of that undeclared name.
    if (new_idx.isNone() or !self.capture_ref_by_origin.contains(@backingInt(new_idx)))
        try copyExpressionScopeProvenance(self, old_idx, new_idx);
    if (self.symbol_ids.items.len == 0) return; // 전파 비활성
    if (old_idx.isNone() or new_idx.isNone()) return;

    const old_i = @backingInt(old_idx);
    const new_i = @backingInt(new_idx);

    if (self.native_constructor_reference_origins.get(old_i)) |origin|
        try self.native_constructor_reference_origins.put(self.allocator, new_i, origin);

    // The visitor intentionally replaced this user reference with a fresh
    // lexical-capture use. Its symbol is bound from the capture declaration,
    // never inherited from the replaced source identifier.
    if (self.capture_ref_by_origin.contains(new_i)) return;

    try copyDeferredGeneratorForInReference(self, old_i, new_idx);

    const class_replacement = @import("../worklet_class_clone.zig").isClassSelfReplacement(self, old_idx, new_idx);
    if (self.plugins.worklet.class_reference_replacements.contains(new_i) and !class_replacement)
        return giveUp(self, "worklet class-self replacement lost its exact creator pair", .{});
    if (!class_replacement) if (self.exact_output_ref_scope_ids.get(old_i)) |planned_scope| {
        if (self.exact_output_ref_scope_ids.get(new_i)) |existing_scope| {
            if (existing_scope != planned_scope)
                return giveUp(self, "copied generated reference changed its producer-selected output ScopeId", .{});
        } else {
            try self.exact_output_ref_scope_ids.put(self.allocator, new_i, planned_scope);
        }
    };

    // Some producers deliberately remap a copied reference to a different
    // output identity, such as a Worklet class-self reference copied into its
    // reconstructed class. Preserve that exact handoff across this generic
    // source-to-output propagation step.
    if (self.exact_output_ref_symbol_ids.get(new_i)) |exact_symbol_id| {
        try ensureSymbolIds(self, new_i);
        self.symbol_ids.items[new_i] = exact_symbol_id;
        try recordReferenceOrigin(self, old_idx, new_idx);
        return;
    }

    // A helper node has an exact helper SymbolId already. Cloning it must be
    // rebound to that identity instead of copying a same-spelled user binding.
    if (self.tracked_runtime_helper_ref_index.contains(old_i)) {
        try ensureSymbolIds(self, new_i);
        self.symbol_ids.items[new_i] = null;
        try recordReferenceOrigin(self, old_idx, new_idx);
        return;
    }

    try ensureSymbolIds(self, new_i);

    if (old_i < self.symbol_ids.items.len) {
        // ts_as_expression 등 wrapper 노드가 내부 노드와 같은 new_idx를 반환하면
        // wrapper의 null symbol_id가 내부 노드의 유효한 symbol_id를 덮어쓸 수 있음.
        // 이미 유효한 symbol_id가 설정되어 있으면 null로 덮어쓰지 않음.
        if (self.symbol_ids.items[old_i] != null or self.symbol_ids.items[new_i] == null) {
            self.symbol_ids.items[new_i] = self.symbol_ids.items[old_i];
        }
    }
    if (self.ast.getNode(new_idx).tag == .binding_identifier) {
        if (self.symbol_ids.items[new_i]) |sid| try reanchorCopiedBinding(self, old_idx, new_idx, sid);
    }
    try recordReferenceOrigin(self, old_idx, new_idx);
}

/// AST 내에서 노드 간 symbol_id 복사.
/// 노드 복제 시 symbol_id가 누락되지 않도록 사용.
pub fn copySymbolId(self: anytype, src_idx: NodeIndex, dst_idx: NodeIndex) Error!void {
    try inheritSynthetic(self, src_idx, dst_idx);
    try copyExpressionScopeProvenance(self, src_idx, dst_idx);
    if (self.symbol_ids.items.len == 0) return;
    if (src_idx.isNone() or dst_idx.isNone()) return;

    const src_i = @backingInt(src_idx);
    const dst_i = @backingInt(dst_idx);

    try copyDeferredGeneratorForInReference(self, src_i, dst_idx);

    try ensureSymbolIds(self, dst_i);

    if (src_i < self.symbol_ids.items.len) {
        if (self.symbol_ids.items[src_i]) |sid| {
            self.symbol_ids.items[dst_i] = sid;
            if (self.ast.getNode(dst_idx).tag == .binding_identifier)
                try reanchorCopiedBinding(self, src_idx, dst_idx, sid);
        }
    }
    try recordReferenceOrigin(self, src_idx, dst_idx);
}

/// 사용자 변수 참조를 `name` 으로 만들고 원래 바인딩(`origin`)의 심볼을 물려준다 (#4760).
/// 이름이 원래 노드 텍스트와 다를 수 있을 때(블록 스코핑 리네임 등) 쓴다. `origin` 이
/// `.none` 이면(익명 클래스의 합성 이름 등) 심볼 없이 만든다.
pub fn makeUserRefNamed(self: anytype, name: []const u8, origin: NodeIndex) Error!NodeIndex {
    return makeUserRefNamedAtScope(self, name, origin, self.current_scope);
}

/// Creates a renamed user read in the scope that owns its emitted use.
/// Some rewrites assemble calls outside the lexical scope where their
/// synthesized argument will live, so `current_scope` is not sufficient.
pub fn makeUserRefNamedAtScope(self: anytype, name: []const u8, origin: NodeIndex, scope: @import("../../semantic/scope.zig").ScopeId) Error!NodeIndex {
    const name_span = try self.ast.addString(name);
    // An explicit known foreign origin wins over a same-spelled class context.
    // Preserve legacy graphless and absent-origin synthesis; they do not carry
    // a known foreign SymbolId that can authorize this narrower decision.
    const origin_symbol_id = if (origin.isNone()) null else self.getSymbolIdAt(origin);
    const class_declaration_symbol_id = if (self.current_class_name_node.isNone()) null else self.getSymbolIdAt(self.current_class_name_node);
    const known_foreign_origin = self.semantic_edit_enabled and origin_symbol_id != null and
        origin_symbol_id != self.current_class_self_symbol_id and origin_symbol_id != class_declaration_symbol_id;
    const same_class_name = !known_foreign_origin and !self.current_class_name_node.isNone() and
        std.mem.eql(u8, self.ast.getText(self.ast.getNode(self.current_class_name_node).data.string_ref), name);
    const static_class_name = isCurrentStaticClassName(self, name_span);
    if (self.semantic_edit_enabled and same_class_name) {
        const output_scope = if (static_class_name)
            classNameOutputLookupScope(self, scope)
        else
            classNameOutputScopeOutsideFunction(self, scope);
        if (output_scope) |lookup_scope| if (outputScopeResolvesCurrentClass(self, name, lookup_scope)) {
            const ref = try makeLexicalScopeRefAtScope(self, name, lookup_scope);
            const symbol_id = self.getSymbolIdAt(ref) orelse
                return giveUp(self, "generated class-name read has no output binding", .{});
            try self.trackExactOutputReference(ref, symbol_id);
            return ref;
        };
    }
    if (same_class_name) {
        return makeCurrentClassRefAtScope(self, name_span, scope);
    }
    const ref = try makeIdentifierRefWithSymbol(self, name_span, origin);
    try self.trackUserReadFromBinding(ref, origin, scope);
    return ref;
}

/// 모듈(루트) 스코프 바인딩을 뜻하는 생성 참조. 그런 바인딩이 없으면 전역이다.
pub fn makeRootScopeRef(self: anytype, name: []const u8) Error!NodeIndex {
    const ref = try es_helpers.makeGlobalRef(self, name);
    try self.attachRootScopeSymbolByName(ref, name);
    return ref;
}

/// Create a generated read that resolves as ordinary code at the JSX use site.
/// Unlike makeRootScopeRef, a JSX factory can be shadowed by a parameter or a
/// local binding, so bind it through the current lexical scope chain.
pub fn makeLexicalScopeRef(self: anytype, name: []const u8) Error!NodeIndex {
    return makeLexicalScopeRefAtScope(self, name, self.current_scope);
}

pub fn lexicalSymbolIdAtScope(self: anytype, name: []const u8, scope: ScopeId) ?u32 {
    const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
    const scope_maps = if (self.semantic_editor) |*editor| editor.scope_maps.items else self.scope_maps;
    const symbols: []const Symbol = if (self.semantic_editor) |*editor| editor.symbols.items else self.symbols;
    var cursor = scope;
    var hops: usize = 0;
    while (!cursor.isNone() and hops < scopes.len) : (hops += 1) {
        const scope_index = cursor.toIndex();
        if (scope_index >= scopes.len or scope_index >= scope_maps.len) return null;
        if (scope_maps[scope_index].get(name)) |raw_symbol| {
            if (scopeMapOwnerId(self, symbols, cursor, name, raw_symbol)) |symbol_id| return symbol_id;
            // A stale row may point at a same-named symbol in another scope,
            // which remains visible here. Recover only from a unique existing
            // Symbol record that owns this exact lexical scope and spelling.
            switch (scopeSymbolIdByName(self, symbols, cursor, name)) {
                .none => {},
                .unique => |symbol_id| return symbol_id,
                .ambiguous => return lost(self, @as(?u32, null), "lexical scope has multiple owners for one spelling", .{}),
            }
        }
        cursor = scopes[scope_index].parent;
    }
    return null;
}

fn scopeMapOwnerId(self: anytype, symbols: []const Symbol, scope: ScopeId, name: []const u8, raw_symbol: usize) ?u32 {
    if (raw_symbol >= symbols.len or symbols[raw_symbol].scope_id != scope or
        !symbolNameMatches(self, symbols[raw_symbol], name)) return null;
    return @intCast(raw_symbol);
}

const ScopeSymbolMatch = union(enum) { none, unique: u32, ambiguous };

fn scopeSymbolIdByName(self: anytype, symbols: []const Symbol, scope: ScopeId, name: []const u8) ScopeSymbolMatch {
    var found: ?u32 = null;
    for (symbols, 0..) |symbol, raw| {
        if (symbol.scope_id != scope or !symbolNameMatches(self, symbol, name)) continue;
        if (found != null and found.? != raw) return .ambiguous;
        found = @intCast(raw);
    }
    return if (found) |symbol_id| .{ .unique = symbol_id } else .none;
}

fn symbolNameMatches(self: anytype, symbol: Symbol, name: []const u8) bool {
    const symbol_name = if (symbol.synthetic_name.len > 0) symbol.synthetic_name else self.ast.getText(symbol.name);
    return Scanner.identifierNamesEqual(symbol_name, name);
}

/// Create a generated read that resolves as ordinary code in an explicitly
/// chosen output scope. Plugin metadata can be emitted beside a function or
/// inside a wrapper, so the function's own scope is not always the scope where
/// the generated read will execute.
pub fn makeLexicalScopeRefAtScope(
    self: anytype,
    name: []const u8,
    scope: @import("../../semantic/scope.zig").ScopeId,
) Error!NodeIndex {
    // This starts with global provenance as a fallback; remove it below if
    // the exact lexical lookup finds a local binding.
    const ref = try es_helpers.makeGlobalRef(self, name);
    if (lexicalSymbolIdAtScope(self, name, scope)) |symbol_id| {
        // makeGlobalRef marks a no-binding fallback before this lookup.
        // Once this exact lexical binding is found, remove that external
        // provenance so a later analyzer refresh resolves the local read.
        _ = self.explicit_global_reference_nodes.remove(@backingInt(ref));
        if (self.semantic_edit_enabled) {
            try self.addSyntheticRefInScope(ref, @fromBackingInt(@intCast(symbol_id)), scope, .{ .read = true });
        } else {
            const raw_node = @backingInt(ref);
            if (self.symbol_ids.items.len <= raw_node)
                try self.symbol_ids.appendNTimes(self.allocator, null, raw_node + 1 - self.symbol_ids.items.len);
            if (self.symbol_ids.items[raw_node]) |existing| {
                if (existing != symbol_id) return giveUp(self, "lexical generated reference changed SymbolId", .{});
            } else self.symbol_ids.items[raw_node] = symbol_id;
        }
        return ref;
    }
    try self.markExplicitGlobalReference(ref);
    return ref;
}

/// 지금 낮추는 클래스(`current_class_name_node`)를 `name_span` 으로 가리키는 참조.
/// static private descriptor 는 클래스 이름을 새 문자열 span 에 복사하므로 span 위치가
/// 아니라 이름의 내용으로 현재 클래스 바인딩인지 확인한다.
pub fn makeCurrentClassRef(self: anytype, name_span: Span) Error!NodeIndex {
    return makeCurrentClassRefAtScope(self, name_span, self.current_scope);
}

/// A generated class-name read can live in a different lexical scope from the
/// source member currently being visited (for example, a prototype assignment).
pub fn makeCurrentClassRefAtScope(self: anytype, name_span: Span, scope: @import("../../semantic/scope.zig").ScopeId) Error!NodeIndex {
    const cls = self.current_class_name_node;
    const same = !cls.isNone() and std.mem.eql(u8, self.ast.getText(self.ast.getNode(cls).data.string_ref), self.ast.getText(name_span));
    if (self.semantic_edit_enabled and isCurrentStaticClassName(self, name_span)) {
        // Native-class static postludes use the declaration handle. A lowered
        // class instead owns its implementation binding inside the generated
        // IIFE. Both handles are already known; never select one by spelling.
        const output_id = if (self.options.unsupported.class)
            self.current_class_self_symbol_id orelse
                return giveUp(self, "generated static class-name read has no implementation SymbolId", .{})
        else
            self.getSymbolIdAt(cls) orelse
                return giveUp(self, "generated static class-name read has no declaration SymbolId", .{});
        const ref = try es_helpers.makeIdentifierRefFromSpan(self, name_span);
        try self.addSyntheticRefInScope(ref, @fromBackingInt(@intCast(output_id)), scope, .{ .read = true });
        try self.trackExactOutputReference(ref, output_id);
        return ref;
    }
    // 클래스 이름 노드가 합성(`const C = class {}` 의 안쪽 `C`)이면 `propagateSymbolId` 가 합성 표시를
    // 물려준다. 심볼이 없다는 이유만으로 합성이라 하지 않는다 — 그러면 심볼을 빠뜨린 경우도 가려진다.
    if (same) if (self.current_class_self_symbol_id) |raw_id| {
        const visible = if (!self.semantic_edit_enabled)
            true
        else if (self.semantic_editor) |*editor|
            editor.symbolVisibleFrom(@fromBackingInt(@intCast(raw_id)), scope)
        else blk: {
            if (raw_id >= self.symbols.len or scope.isNone() or scope.toIndex() >= self.scopes.len) break :blk false;
            var cursor = scope;
            var hops: usize = 0;
            while (!cursor.isNone() and hops < self.scopes.len) : (hops += 1) {
                if (cursor == self.symbols[raw_id].scope_id) break :blk true;
                cursor = self.scopes[cursor.toIndex()].parent;
            }
            break :blk false;
        };
        if (visible) {
            const ref = try es_helpers.makeIdentifierRefFromSpan(self, name_span);
            if (self.semantic_edit_enabled) {
                self.addSyntheticRefInScope(ref, @fromBackingInt(@intCast(raw_id)), scope, .{ .read = true }) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    return giveUp(self, "generated class-self read lost semantic evidence: {s}", .{@errorName(err)});
                };
            } else {
                const slot = @backingInt(ref);
                if (self.symbol_ids.items.len <= slot)
                    try self.symbol_ids.appendNTimes(self.allocator, null, slot + 1 - self.symbol_ids.items.len);
                if (self.symbol_ids.items[slot]) |existing| {
                    if (existing != raw_id) return giveUp(self, "generated class-self read has another SymbolId", .{});
                } else self.symbol_ids.items[slot] = raw_id;
            }
            return ref;
        }
    };
    const ref = try makeIdentifierRefWithSymbol(self, name_span, if (same) cls else .none);
    if (same) if (self.getSymbolIdAt(cls) != null) {
        self.trackUserReadFromBinding(ref, cls, scope) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return giveUp(self, "generated class-name read lost semantic evidence: {s}", .{@errorName(err)});
        };
    };
    return ref;
}

/// Static initializers are emitted after the class body. Resolve their class
/// name from the output parent of that class body, which may be a wrapper
/// function for a downlevel class expression.
fn classNameOutputLookupScope(self: anytype, start: @import("../../semantic/scope.zig").ScopeId) @import("../../semantic/scope.zig").ScopeId {
    if (start.isNone()) return start;
    const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
    // 중첩 클래스의 계산된 키(`static { class C { [super.s]() {} } }`)는 그 클래스 스코프에서
    // 방문되지만 static 문맥은 바깥 클래스의 것이다 (#4735). 클래스 자기 바인딩의 스코프가
    // 조상이면 그 클래스 바디를 기준으로 삼는다.
    const owner = currentClassSelfScope(self, scopes);
    var cursor = start;
    var hops: usize = 0;
    while (!cursor.isNone() and hops < scopes.len) : (hops += 1) {
        if (cursor.toIndex() >= scopes.len) return start;
        const current = scopes[cursor.toIndex()];
        if (current.kind == .class_body and (owner == null or owner.? == cursor or !scopeIsAncestor(scopes, owner.?, cursor)))
            return current.parent;
        cursor = current.parent;
    }
    return start;
}

fn currentClassSelfScope(self: anytype, scopes: anytype) ?@import("../../semantic/scope.zig").ScopeId {
    const raw_id = self.current_class_self_symbol_id orelse return null;
    const symbols = if (self.semantic_editor) |*editor| editor.symbols.items else self.symbols;
    if (raw_id >= symbols.len) return null;
    const scope = symbols[raw_id].scope_id;
    if (scope.isNone() or scope.toIndex() >= scopes.len or scopes[scope.toIndex()].kind != .class_body) return null;
    return scope;
}

fn scopeIsAncestor(scopes: anytype, ancestor: @import("../../semantic/scope.zig").ScopeId, start: @import("../../semantic/scope.zig").ScopeId) bool {
    var cursor = scopes[start.toIndex()].parent;
    var hops: usize = 0;
    while (!cursor.isNone() and cursor.toIndex() < scopes.len and hops < scopes.len) : (hops += 1) {
        if (cursor == ancestor) return true;
        cursor = scopes[cursor.toIndex()].parent;
    }
    return false;
}

fn isCurrentStaticClassName(self: anytype, name_span: Span) bool {
    const static_span = self.static_block_class_name orelse return false;
    if (self.current_class_name_node.isNone()) return false;
    const current_span = self.ast.getNode(self.current_class_name_node).data.string_ref;
    return std.meta.eql(current_span, static_span) and
        std.mem.eql(u8, self.ast.getText(static_span), self.ast.getText(name_span));
}

fn outputScopeResolvesCurrentClass(self: anytype, name: []const u8, scope: @import("../../semantic/scope.zig").ScopeId) bool {
    const output_symbol_id = lexicalSymbolIdAtScope(self, name, scope) orelse return false;
    const class_self_symbol_id = self.current_class_self_symbol_id orelse return true;
    return output_symbol_id == class_self_symbol_id;
}

/// Deferred class initializer helpers can be created after the static-context
/// frame has closed. A class-body scope with no intervening function still
/// identifies an emitted use outside the class body.
fn classNameOutputScopeOutsideFunction(self: anytype, start: @import("../../semantic/scope.zig").ScopeId) ?@import("../../semantic/scope.zig").ScopeId {
    if (start.isNone()) return null;
    const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
    var cursor = start;
    var hops: usize = 0;
    while (!cursor.isNone() and hops < scopes.len) : (hops += 1) {
        if (cursor.toIndex() >= scopes.len) return null;
        const current = scopes[cursor.toIndex()];
        if (current.kind == .function) return null;
        if (current.kind == .class_body) return current.parent;
        cursor = current.parent;
    }
    return null;
}

/// 사용자 변수 **바인딩**을 `name_span` 으로 새로 만들고 원래 바인딩(`origin`)의 심볼을 물려준다
/// (#4760). 변환이 선언을 다시 짤 때(구조 분해 풀기·클래스 낮추기 등) 쓴다. `origin` 이 `.none`
/// 이면 심볼 없이 만든다.
pub fn makeUserBinding(self: anytype, name_span: Span, origin: NodeIndex) Error!NodeIndex {
    const binding = try es_helpers.makeBindingIdentifier(self, name_span);
    try self.propagateSymbolId(origin, binding);
    return binding;
}

/// `makeIdentifierRefWithSymbol` 의 노드 위치 지정판 (소스맵 위치 보존).
pub fn makeIdentifierRefWithSymbolAt(self: anytype, name_span: Span, node_span: Span, old_idx: NodeIndex) Error!NodeIndex {
    const ref = try es_helpers.identifierRefNode(self, name_span, node_span);
    try self.propagateSymbolId(old_idx, ref);
    return ref;
}

/// span + old_idx로 identifier_reference 생성 + symbol_id 전파.
/// ES5 class lowering, decorator 등에서 renamed 이름이 반영되도록 사용.
pub fn makeIdentifierRefWithSymbol(self: anytype, name_span: Span, old_idx: NodeIndex) Error!NodeIndex {
    const ref = try es_helpers.makeIdentifierRefFromSpan(self, name_span);
    try self.propagateSymbolId(old_idx, ref);
    return ref;
}

/// Create a reference to the active class IIFE's exact `_super` parameter.
/// Callers that refer to source bindings continue through the explicit fallback.
pub fn makeCurrentClassSuperRef(
    self: anytype,
    name_span: Span,
    old_idx: NodeIndex,
    reference_scope: @import("../../semantic/scope.zig").ScopeId,
) Error!NodeIndex {
    if (self.active_class_super_parameter) |parameter| {
        const ref = try es_helpers.makeExactSyntheticRefFromSpan(self, parameter.name_span);
        try self.addSyntheticRefInScope(ref, parameter.symbol_id, reference_scope, .{ .read = true });
        return ref;
    }
    return makeIdentifierRefWithSymbol(self, name_span, old_idx);
}

/// JSX -> `React.createElement` 변환처럼 transformer 가 *원본 AST 에 없는*
/// 식별자 노드를 만들 때, 그 이름으로 root scope (module/global) 의 binding
/// 을 lookup 하여 symbol_id 를 attach 한다 (#2196).
pub fn attachRootScopeSymbolByName(self: anytype, node_idx: NodeIndex, name: []const u8) Error!void {
    if (self.symbols.len == 0) return;
    if (self.symbol_ids.items.len == 0) return;
    if (node_idx.isNone()) return;

    for (self.symbols, 0..) |sym, i| {
        if (sym.scope_id.isNone()) continue;
        if (sym.scope_id.toIndex() != 0) continue;
        const sym_name = sym.nameText(self.ast.source);
        if (std.mem.eql(u8, sym_name, name)) {
            const ni = @backingInt(node_idx);
            try ensureSymbolIds(self, ni);
            if (ni < self.symbol_ids.items.len) {
                self.symbol_ids.items[ni] = @intCast(i);
            }
            return;
        }
    }
}

/// 단항 노드: operand를 재귀 방문 후 복사.
pub fn visitUnaryNode(self: anytype, idx: NodeIndex) Error!NodeIndex {
    const node = self.ast.getNode(idx);
    var old_operand = node.data.unary.operand;

    // statement context(`this.#x++;`)는 postfix 반환값이 폐기되므로 prefix 와
    // 의미 동일. private-field 다운레벨이 활성일 때 postfix→prefix 정규화하면
    // `(_t=get(),set(_t+1),_t)` 3-part 시퀀스 대신 compact `set(get()+1)` 로
    // lowering (lru-cache@es2021 등 private-heavy es2021 size 회수, 의미 보존).
    if (node.tag == .expression_statement and
        self.effectivePrivateLoweringPlan().fields)
    {
        const opn = self.ast.getNode(old_operand);
        if (opn.tag == .update_expression) {
            const ue = opn.data.extra;
            if (ue + 1 < self.ast.extra_data.items.len) {
                const inner_idx = readNodeIdx(self, ue, 0);
                const op_flags = readU32(self, ue, 1);
                if ((op_flags & ast_mod.UnaryFlags.postfix) != 0 and
                    self.ast.getNode(inner_idx).tag == .private_field_expression)
                {
                    old_operand = try addExtraNode(self, .update_expression, opn.span, &.{
                        @backingInt(inner_idx),
                        op_flags & ~ast_mod.UnaryFlags.postfix,
                    });
                }
            }
        }
    }

    const new_operand = try self.visitNode(old_operand);
    // 자식 unchanged -> 부모도 identity. 단 위에서 operand 를 재작성했으면
    // (old_operand != 원본) 반드시 새 노드로 재구성 (early-return 시 원본 operand 유지 버그).
    if (new_operand == old_operand and old_operand == node.data.unary.operand) return idx;
    return self.ast.addNode(.{
        .tag = node.tag,
        .span = node.span,
        .data = .{ .unary = .{ .operand = new_operand, .flags = node.data.unary.flags } },
    });
}

/// left 노드가 lowering 없이 visitBinaryNode 로 직행하는 "일반" 좌결합 스파인 노드인지.
/// node_dispatch.zig:276-305 의 per-node 다운레벨링 트리거(`**`→Math.pow, `??`→삼항,
/// `#x in`)를 제외 — 그 노드들은 평탄화로 건너뛰면 안 되고 visitNode 로 재-dispatch 되어
/// lowering 돼야 하므로 스파인 경계가 된다. (#4123 좌 스파인 평탄화용.)
fn binarySpineContinues(self: anytype, idx: NodeIndex) bool {
    if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return false;
    const n = self.ast.getNode(idx);
    if (n.tag != .binary_expression and n.tag != .logical_expression) return false;
    const op: token_mod.Kind = @fromBackingInt(@intCast(n.data.binary.flags));
    if (n.tag == .binary_expression and op == .star2 and self.options.unsupported.exponentiation) return false;
    if (n.tag == .logical_expression and op == .question2 and self.options.unsupported.nullish_coalescing) return false;
    if (n.tag == .binary_expression and op == .kw_in and
        (self.current_private_fields.len > 0 or self.current_private_methods.len > 0)) return false;
    return true;
}

/// 이항 노드: left, right를 방문 후 복사. 좌결합 체인(a+b+c+…)은 좌 스파인이 N-deep 라
/// 순수 재귀면 스택 오버플로우(#4123) → 좌 스파인을 명시 스택으로 평탄화해 반복 처리한다.
/// 방문 순서(최좌단 leaf → 각 right bottom-up = 소스순)와 "자식 불변 시 idx 재사용" 동작은
/// 재귀판과 동일 → 출력 byte-identical.
pub fn visitBinaryNode(self: anytype, idx: NodeIndex) Error!NodeIndex {
    const node = self.ast.getNode(idx);
    const root_left = node.data.binary.left;

    // 빠른 경로(depth 1, 대부분의 `a OP b`): 좌 자식이 스파인 노드가 아니면 기존 재귀형(할당 0).
    if (!binarySpineContinues(self, root_left)) {
        const old_right = node.data.binary.right;
        const new_left = try self.visitNode(root_left);
        const new_right = try self.visitNode(old_right);
        if (new_left == root_left and new_right == old_right) return idx;
        const copied = try self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = .{ .binary = .{
            .left = new_left,
            .right = new_right,
            .flags = node.data.binary.flags,
        } } });
        try self.remapCopiedScopeOwner(idx, copied);
        return copied;
    }

    // 느린 경로: 좌 스파인 평탄화. 체인당 1회만 할당(노드당 아님).
    var spine: std.ArrayListUnmanaged(NodeIndex) = .empty;
    defer spine.deinit(self.allocator);
    var cur = idx;
    while (true) {
        try spine.append(self.allocator, cur);
        const left = self.ast.getNode(cur).data.binary.left;
        if (binarySpineContinues(self, left)) cur = left else break;
    }
    // 최좌단 leaf(최하단 스파인 노드의 left)는 정식 dispatch 로 방문(여기서 lowering 가능).
    var acc = try self.visitNode(self.ast.getNode(spine.items[spine.items.len - 1]).data.binary.left);
    // bottom→top: 각 스파인 노드의 right 방문 후 재조립(자식 불변이면 원본 idx 재사용).
    // (재조립된 중간 스파인 노드는 visitNode 를 거치지 않아 propagateSymbolId 가 호출되지
    //  않지만, binary/logical 연산자 노드는 symbol_id 를 갖지 않으므로 무해. leaf/right 는
    //  여전히 visitNode 로 방문돼 정상 전파된다.)
    var i = spine.items.len;
    while (i > 0) : (i -= 1) {
        const sidx = spine.items[i - 1];
        const n = self.ast.getNode(sidx);
        const old_right = n.data.binary.right;
        const new_right = try self.visitNode(old_right);
        if (acc == n.data.binary.left and new_right == old_right) {
            acc = sidx;
        } else {
            const copied = try self.ast.addNode(.{ .tag = n.tag, .span = n.span, .data = .{ .binary = .{
                .left = acc,
                .right = new_right,
                .flags = n.data.binary.flags,
            } } });
            try self.remapCopiedScopeOwner(sidx, copied);
            acc = copied;
        }
    }
    return acc;
}

/// unary/update expression: extra = [operand, operator_and_flags]
pub fn visitUnaryExtra(self: anytype, idx: NodeIndex, node: Node) Error!NodeIndex {
    const Transformer = @TypeOf(self.*);
    const e = node.data.extra;
    if (e + 1 >= self.ast.extra_data.items.len) return NodeIndex.none;

    const operand_idx = self.readNodeIdx(e, 0);
    const op_flags = self.readU32(e, 1);

    // private field update: this.#x++ -> _x.set(this, _x.get(this) + 1)
    // super property update: super.x++ -> __superSet 기반 lowering
    // (#3680-F4) needsSuperLowering 케이스도 outer 가드에 포함 — 추출된 standalone fn body
    // 안에서 `super.x++` 가 그대로 leak 되면 raw `super` SyntaxError 또는 invalid LHS `(__superGet(...))++`
    // 가 emit 된다. 두 lowering 은 독립적으로 가드한다 (super 와 private field 는 서로 다른 operand).
    if (node.tag == .update_expression) {
        const operand = self.ast.getNode(operand_idx);
        if (self.needsSuperLowering()) {
            if (es2015_class.ES2015Class(Transformer).lowerSuperPropertyUpdate(self, operand, op_flags, node.span)) |result| {
                return try result;
            }
        }
        if (self.effectivePrivateLoweringPlan().fields and
            operand.tag == .private_field_expression)
        {
            if (es2015_class.ES2015Class(Transformer).lowerPrivateFieldUpdate(self, operand, op_flags, node.span)) |result| {
                return try result;
            }
        }
    }

    // `delete obj?.a?.b` lowering: 일반 optional chain lowering 결과인
    // `delete (cond ? void 0 : _a.b)` 는 ConditionalExpression이라 Reference가 아니어서 실제 삭제 안 됨.
    // -> `cond ? true : delete _a.b` 형태로 별도 lowering.
    if (node.tag == .unary_expression and (op_flags & 0xff) == @backingInt(token_mod.Kind.kw_delete)) {
        const operand = self.ast.getNode(operand_idx);
        if (try @import("../private_reference.zig").PrivateReference(Transformer).lower(self, operand, .delete)) |result| return result;
        if (self.options.unsupported.optional_chaining) {
            if (es2020.ES2020(Transformer).findOptionalChainBase(self, operand)) |base_idx| {
                return es2020.ES2020(Transformer).lowerOptionalChainCtx(self, operand, base_idx, .delete);
            }
        }
    }

    const new_operand = try self.visitNode(operand_idx);
    if (new_operand == operand_idx and keepsNode(self, idx)) return idx;
    const new_extra = try self.ast.addExtras(&.{ @backingInt(new_operand), op_flags });
    return self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = .{ .extra = new_extra } });
}

/// member expression: extra = [object, property, flags]
pub fn visitMemberExpression(self: anytype, idx: NodeIndex, node: Node) Error!NodeIndex {
    const e = node.data.extra;
    if (e + 2 >= self.ast.extra_data.items.len) return NodeIndex.none;

    // const enum 인라인: `EnumName.Member` -> literal
    if (try self.tryInlineConstEnumMember(node)) |inlined| return inlined;

    const left_idx = self.readNodeIdx(e, 0);
    const right_idx = self.readNodeIdx(e, 1);
    const flags = self.readU32(e, 2);
    const new_left = try self.visitNode(left_idx);
    // computed member의 property만 expression이다. dot/private member의 property는
    // lexical reference가 아니라 property key라 block-scoping rename 대상이 아니다.
    const new_right = if (node.tag == .computed_member_expression)
        try self.visitNode(right_idx)
    else
        right_idx;
    if (new_left == left_idx and new_right == right_idx and keepsNode(self, idx)) return idx;
    const new_extra = try self.ast.addExtras(&.{ @backingInt(new_left), @backingInt(new_right), flags });
    return self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = .{ .extra = new_extra } });
}

/// 삼항 노드: a, b, c를 재귀 방문 후 복사.
pub fn visitTernaryNode(self: anytype, idx: NodeIndex, node: Node) Error!NodeIndex {
    const new_a = try self.visitNode(node.data.ternary.a);
    const new_b = try self.visitNode(node.data.ternary.b);
    const new_c = try self.visitNode(node.data.ternary.c);
    if (new_a == node.data.ternary.a and new_b == node.data.ternary.b and new_c == node.data.ternary.c and
        keepsNode(self, idx)) return idx;
    return self.ast.addNode(.{
        .tag = node.tag,
        .span = node.span,
        .data = .{ .ternary = .{ .a = new_a, .b = new_b, .c = new_c } },
    });
}

/// 노드의 symbol_id 조회 (없으면 null).
pub fn getSymbolIdAt(self: anytype, idx: NodeIndex) ?u32 {
    if (idx.isNone()) return null;
    const i = @backingInt(idx);
    if (i >= self.symbol_ids.items.len) return null;
    return self.symbol_ids.items[i];
}

/// extra 인덱스로 NodeIndex 읽기.
pub fn readNodeIdx(self: anytype, extra_start: u32, offset: u32) NodeIndex {
    return @fromBackingInt(@intCast(self.ast.extra_data.items[extra_start + offset]));
}

/// extra 인덱스로 u32 읽기.
pub fn readU32(self: anytype, extra_start: u32, offset: u32) u32 {
    return self.ast.extra_data.items[extra_start + offset];
}

/// 노드를 extra_data로 만들어 새 AST에 추가.
pub fn addExtraNode(self: anytype, tag: Tag, span: Span, extras: []const u32) Error!NodeIndex {
    const new_extra = try self.ast.addExtras(extras);
    return self.ast.addNode(.{ .tag = tag, .span = span, .data = .{ .extra = new_extra } });
}
