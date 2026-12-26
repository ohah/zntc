//! Transformer construction and teardown helpers.

const std = @import("std");
const ast_mod = @import("../../parser/ast.zig");
const Ast = ast_mod.Ast;
const state_mod = @import("../state.zig");
const transformer_mod = @import("../transformer.zig");
const Transformer = transformer_mod.Transformer;
const TransformOptions = transformer_mod.TransformOptions;
const Error = Transformer.Error;
const AstOwnership = state_mod.AstOwnership;

/// 3-constructor 공통: experimental_decorators 가 true 면 use_define_for_class_fields 가 false 여야 한다.
/// stage2 decorator 가 instance field 의 initializer 를 가로채야 하는데, useDefineForClassFields
/// true 는 ECMA-스펙 `[[Define]]` semantics 라 가로챌 곳이 없음. 둘 다 enable 은 모순이라 강제 정정.
fn normalizeOptions(options: TransformOptions, ast: *const Ast) TransformOptions {
    var opts = options;
    opts.use_define_for_class_fields = options.effectiveUseDefineForClassFields();
    // A static element that runs outside its class cannot name `#x`. Engines
    // with private names but no static blocks need both lowered.
    const moves_static_fields = !opts.use_define_for_class_fields or opts.experimental_decorators;
    if (opts.unsupported.class_static_block and !opts.unsupported.requiresPrivateDownlevel() and
        hasMovedStaticBesidePrivateName(ast, moves_static_fields))
    {
        opts.unsupported.class_private_field = true;
        opts.unsupported.class_private_method = true;
    }
    return opts;
}

fn hasMovedStaticBesidePrivateName(ast: *const Ast, moves_static_fields: bool) bool {
    for (ast.nodes.items) |node| {
        if (node.tag != .class_body) continue;
        var has_moved = false;
        var has_private = false;
        var members = ast.iterateExtraList(node.data.list);
        while (members.next()) |index| {
            if (index.isNone()) continue;
            const member = ast.getNode(index);
            switch (member.tag) {
                .static_block => has_moved = true,
                .method_definition, .property_definition, .accessor_property => {
                    const key = ast.readExtraNode(member.data.extra, 0);
                    if (!key.isNone() and ast.getNode(key).tag == .private_identifier) has_private = true;
                    if (moves_static_fields and member.tag == .property_definition and
                        ast.readExtra(member.data.extra, ast_mod.PropertyExtra.flags) & ast_mod.PropertyFlags.is_static != 0) has_moved = true;
                },
                else => {},
            }
        }
        if (has_moved and has_private) return true;
    }
    return false;
}

pub fn init(allocator: std.mem.Allocator, source_ast: *const Ast, options: TransformOptions) Error!Transformer {
    const opts = normalizeOptions(options, source_ast);

    const ast_ptr = try allocator.create(Ast);
    errdefer allocator.destroy(ast_ptr);
    ast_ptr.* = try Ast.cloneForTransformer(source_ast, allocator);
    // D1 (RFC #1672): parser/transformer 영역 경계 스냅샷.
    ast_ptr.transform_boundary = @intCast(ast_ptr.nodes.items.len);

    var result = try finishInit(allocator, ast_ptr, opts, .owned);
    result.semantic_source_ast = source_ast;
    return result;
}

/// 이미 transform 된 ast 를 borrow — `cloneForTransformer` skip (#1961 PR 1d).
/// graph parse 단계의 transformer pre-pass 가 in-place 로 transform 한 ast 를
/// emit 단계 transformer 가 그대로 사용. transform() 은 `ast.transformed_root`
/// cache hit 분기로 즉시 cached root 반환 → 수백 KB AST 의 전량 memcpy 회피.
/// `ast` 는 caller 가 owner — transformer.deinit 은 ast 를 건드리지 않는다.
/// `*const Ast` 받음 — transform() cache hit 분기는 ast mutation 없음. 그 뒤에 ast 를 바꾸는
/// pass 를 돌리려면 `Ast.cloneForOutput` 의 사본을 넘긴다.
pub fn initBorrow(allocator: std.mem.Allocator, ast: *const Ast, options: TransformOptions) Error!Transformer {
    return finishInit(allocator, @constCast(ast), normalizeOptions(options, ast), .borrowed);
}

/// Transformer 가 `source_ast` 의 *mutation 권한* 만 양도받아 직접 transform 한다.
/// `cloneForTransformer` 의 deep copy 를 회피해 peak RSS 절감 — RFC_TRANSFORMER_OWN_AST.
///
/// 호출 후 `source_ast` 는 *transformer.ast 와 동일 instance* (dangling 아님).
/// `Transformer.deinit` 은 ast 를 건드리지 않는다 — 호출자가 `source_ast.deinit()` 책임.
/// `init` (clone 후 owned) 과 달리, `source_ast` 의 후속 사용도 동일 instance 라 안전.
///
/// `transpile path` 전용. bundler 의 graph cache / HMR re-process 는 원본 보존 의무 →
/// 기존 `init` (clone) 사용 유지.
///
/// **사전조건**: caller 의 `source_ast` 는 *pristine parser 결과* 여야 한다.
/// - `transformed_root == null` — 이미 transform 된 ast 면 driver.zig 의 cache-hit 분기가
///   stale root 를 반환하고 transformer 내부 state (symbol_ids/runtime_helpers/refresh registrations)
///   는 비어 emit 시 helper import 가 누락 (silent miscompile).
/// - `transform_boundary == null` — parser 가 아직 boundary 를 세운 적 없어야 한다. 이미
///   세워진 boundary 를 silent overwrite 하면 D1 invariant (boundary 위는 transformer append)
///   가 깨져 resync analyzer 가 transformer 노드를 parser 노드로 오분류한다.
/// debug 빌드에서 assert 로 강제. release 빌드는 doc-contract 만.
pub fn initFromOwnedAst(
    allocator: std.mem.Allocator,
    source_ast: *Ast,
    options: TransformOptions,
) Error!Transformer {
    std.debug.assert(source_ast.transformed_root == null);
    std.debug.assert(source_ast.transform_boundary == null);

    const opts = normalizeOptions(options, source_ast);
    // D1 (RFC #1672): parser/transformer 영역 경계 스냅샷.
    // `init` 의 clone 직후와 동일 시점 = 호출 시점의 nodes.items.len.
    // assert 통과 후이므로 caller-visible 부작용은 contract 의 일부.
    source_ast.transform_boundary = @intCast(source_ast.nodes.items.len);
    return finishInit(allocator, source_ast, opts, .owned_from_caller);
}

fn finishInit(
    allocator: std.mem.Allocator,
    ast_ptr: *Ast,
    opts: TransformOptions,
    ownership: AstOwnership,
) Error!Transformer {
    const parser_count: u32 = switch (ownership) {
        // `.owned` 는 clone 직후 → nodes.items.len 이 parser 영역 끝.
        // `.owned_from_caller` 는 source_ast 자체가 parser 결과 → 동일.
        .owned, .owned_from_caller => @intCast(ast_ptr.nodes.items.len),
        .borrowed => ast_ptr.transform_boundary orelse @intCast(ast_ptr.nodes.items.len),
    };
    var self: Transformer = .{
        .ast = ast_ptr,
        .semantic_source_ast = ast_ptr,
        .parser_node_count = parser_count,
        .options = opts,
        .refresh_enabled_cached = @import("refresh.zig").computeRefreshEnabled(opts),
        .keeps_unchanged_nodes = keepsUnchangedNodes(opts, ast_ptr),
        .allocator = allocator,
        .scratch = .empty,
        .pending_nodes = .empty,
        .ast_ownership = ownership,
    };
    if (opts.unsupported.arrow) self.runtime_es5_compat = true;
    return self;
}

/// Lowering syntax visits some of the source twice, puts one node in two places or edits the nodes
/// that it has visited. It needs copies for that. Where the target reads everything as it is written,
/// an expression without a change can stay in the tree. Decorators, enums and namespaces are built
/// from their source more than once for every target, plugins may do the same.
fn keepsUnchangedNodes(opts: TransformOptions, ast: *const Ast) bool {
    var lowered = opts.unsupported;
    inline for (.{
        "hashbang",           "using",                   "regex_sticky",                 "regex_dotall",
        "regex_named_groups", "unicode_brace_escape",    "regex_duplicate_named_groups", "regex_modifiers",
        "regex_lookbehind",   "decorator_auto_accessor",
    }) |name| @field(lowered, name) = false;
    return !lowered.hasAny() and opts.plugins.len == 0 and opts.use_define_for_class_fields and
        !ast.has_decorator and !ast.has_ts_namespace_or_enum and !ast.has_flow_enum_declaration;
}

pub fn deinit(self: *Transformer) void {
    // `.borrowed` 는 외부 owner (보통 module.parse_arena) 가 ast 를 free.
    // `.owned_from_caller` 는 호출자가 ast 인스턴스의 lifetime 보유 (transpile path
    // 에서는 ast 가 arena 안에 있어 arena.deinit() 으로 일괄 회수). transformer 는
    // ast 를 건드리지 않는다.
    // method 호출 = exhaustive switch → 미래 variant 추가 시 컴파일 에러로 누락 방지.
    if (self.ast_ownership.transformerFreesAst()) {
        self.ast.deinit();
        self.allocator.destroy(self.ast);
    }
    self.deinitExceptAst();
}

/// AST를 제외한 모든 리소스를 해제한다.
/// 테스트에서 AST를 별도로 관리할 때 사용. `.ast` 는 `*Ast` 이므로 호출자가
/// `ast.deinit()` + `allocator.destroy(ast)` 둘 다 책임.
pub fn deinitExceptAst(self: *Transformer) void {
    self.scratch.deinit(self.allocator);
    if (self.temp_collision_set) |*set| set.deinit(self.allocator);
    self.temp_span_by_counter.deinit(self.allocator);
    self.temp_producer_id_by_counter.deinit(self.allocator);
    self.temp_symbols_by_producer_id.deinit(self.allocator);
    self.hoisted_temp_producer_by_binding.deinit(self.allocator);
    self.temp_symbol_ids_by_counter.deinit(self.allocator);
    self.callback_temp_bindings_by_counter.deinit(self.allocator);
    self.generated_temp_spans.deinit(self.allocator);
    self.value_used_symbols.deinit(self.allocator);
    if (self.decorator_metadata_type_names) |*names| names.deinit(self.allocator);
    self.pending_nodes.deinit(self.allocator);
    self.symbol_ids.deinit(self.allocator);
    self.reference_origin_map.deinit(self.allocator);
    self.static_class_reference_origins.deinit(self.allocator);
    self.lowered_anonymous_class_export_bindings.deinit(self.allocator);
    self.explicit_global_reference_nodes.deinit(self.allocator);
    self.cjs_export_assignment_references.deinit(self.allocator);
    self.erased_const_enum_external_reference_origins.deinit(self.allocator);
    self.erased_type_import_external_references.deinit(self.allocator);
    for (self.erased_const_enum_binding_handoffs.items) |plan| self.allocator.free(plan.reads);
    self.erased_const_enum_binding_handoffs.deinit(self.allocator);
    for (self.dropped_statement_sources.items) |source| source.deinit(self.allocator);
    self.dropped_statement_sources.deinit(self.allocator);
    for (self.erased_const_enum_declaration_sources.items) |source| {
        self.allocator.free(source.declarations);
        self.allocator.free(source.exposed_bindings);
    }
    self.erased_const_enum_declaration_sources.deinit(self.allocator);
    self.runtime_helper_ref_index.deinit(self.allocator);
    self.scope_owner_remaps.deinit(self.allocator);
    self.scope_owner_removed.deinit(self.allocator);
    self.declared_object_homes.deinit(self.allocator);
    var retained_cells = self.retained_loop_key_cells.valueIterator();
    while (retained_cells.next()) |cells| self.allocator.free(cells.*);
    self.retained_loop_key_cells.deinit(self.allocator);
    self.scope_owner_origins.deinit(self.allocator);
    self.generated_class_without_source_anchor.deinit(self.allocator);
    self.generated_class_self_relocated_to_wrapper.deinit(self.allocator);
    self.wrapper_class_self_bindings.deinit(self.allocator);
    self.wrapper_class_self_nodes.deinit(self.allocator);
    self.transformed_scope_owner_map.deinit(self.allocator);
    if (self.semantic_editor) |*editor| editor.deinit();
    self.pending_temp_refs.deinit(self.allocator);
    self.pending_temp_producer_refs.deinit(self.allocator);
    self.pending_exact_symbol_refs.deinit(self.allocator);
    self.static_class_contexts.deinit(self.allocator);
    self.static_class_captures.deinit(self.allocator);
    self.completed_static_class_captures.deinit(self.allocator);
    self.pending_static_initializer_transfers.deinit(self.allocator);
    self.pending_temp_ref_chains.deinit(self.allocator);
    self.lexical_capture_uses.deinit(self.allocator);
    self.capture_refs.deinit(self.allocator);
    self.capture_ref_by_origin.deinit(self.allocator);
    self.exact_output_ref_symbol_ids.deinit(self.allocator);
    self.exact_output_ref_scope_ids.deinit(self.allocator);
    self.deferred_generator_for_in_body_ref_scopes.deinit(self.allocator);
    self.generated_super_call_assignments.deinit(self.allocator);
    self.class_key_super_contexts.deinit(self.allocator);
    self.capture_binding_ids.deinit(self.allocator);
    self.native_constructor_timing_plans.deinit(self.allocator);
    self.native_constructor_timing_fields.deinit(self.allocator);
    self.native_constructor_placement_scopes.deinit(self.allocator);
    self.native_arguments_declaration_origins.deinit(self.allocator);
    self.native_arguments_reference_origins.deinit(self.allocator);
    self.native_arguments_parameter_handoffs.deinit(self.allocator);
    self.native_constructor_reference_origins.deinit(self.allocator);
    self.native_constructor_statement_handoffs.deinit(self.allocator);
    self.native_constructor_statement_nodes.deinit(self.allocator);
    self.live_arguments_cells.deinit(self.allocator);
    self.bound_temp_symbols.deinit(self.allocator);
    self.stage3_metadata_binding_ids.deinit(self.allocator);
    self.generator_state_bindings.deinit(self.allocator);
    self.loop_declaration_births.deinit(self.allocator);
    self.generator_collected_function_roots.deinit(self.allocator);
    self.generator_collected_function_declarations.deinit(self.allocator);
    self.generator_annex_b_var_bindings.deinit(self.allocator);
    var loop_heads = self.loop_head_bindings.valueIterator();
    while (loop_heads.next()) |bindings| bindings.deinit(self.allocator);
    self.loop_head_bindings.deinit(self.allocator);
    self.caught_variables.deinit(self.allocator);
    self.loop_annex_b_setters.deinit(self.allocator);
    self.generator_function_storage_scopes.deinit(self.allocator);
    self.generator_function_statement_value_nodes.deinit(self.allocator);
    self.generator_function_coordinate_handoffs.deinit(self.allocator);
    self.generator_temp_producer_identities.deinit(self.allocator);
    self.generator_state_temp_refs.deinit(self.allocator);
    self.generated_body_binding_moves.deinit(self.allocator);
    self.helper_ref_nodes.deinit(self.allocator);
    self.preserved_simple_class_names.deinit(self.allocator);
    self.class_self_written_symbols.deinit(self.allocator);
    self.tracked_runtime_helper_refs.deinit(self.allocator);
    self.tracked_runtime_helper_ref_index.deinit(self.allocator);
    self.runtime_helper_import_bindings.deinit(self.allocator);
    self.selective_class_applications.deinit(self.allocator);
    self.virtual_provider_visits.deinit(self.allocator);
    self.native_private_field_applications.deinit(self.allocator);
    self.entry_graph_copy_index.deinit(self.allocator);
    self.entry_graph_copies.deinit(self.allocator);
    self.entry_graph_imports.deinit(self.allocator);
    self.native_noop_copy_index.deinit(self.allocator);
    self.native_noop_copies.deinit(self.allocator);
    self.default_export_copies.deinit(self.allocator);
    self.optional_nullish_applications.deinit(self.allocator);
    self.class_initializer_frames.deinit(self.allocator);
    self.legacy_assignment_field_applications.deinit(self.allocator);
    self.computed_object_helper_applications.deinit(self.allocator);
    self.runtime_helper_symbol_ids.deinit(self.allocator);
    self.native_module_using_declaration_extras.deinit(self.allocator);
    self.parameter_capture_statements.deinit(self.allocator);
    self.parameter_body_var_copies.deinit(self.allocator);
    self.async_parameter_wrappers.deinit(self.allocator);
    self.destructuring_temp_bindings.deinit(self.allocator);
    self.synthetic_temp_symbol_ids.deinit(self.allocator);
    for (self.namespace_export_frames.items) |*frame| frame.exported_symbol_ids.deinit(self.allocator);
    self.namespace_export_frames.deinit(self.allocator);
    self.namespace_temp_bindings.deinit(self.allocator);
    self.plugins.worklet.class_factory_display_names.deinit(self.allocator);
    self.plugins.worklet.class_factories.deinit(self.allocator);
    self.plugins.worklet.class_reference_nodes.deinit(self.allocator);
    self.plugins.worklet.class_reference_origins.deinit(self.allocator);
    self.plugins.worklet.class_reference_replacements.deinit(self.allocator);
    self.plugins.worklet.class_publications.deinit(self.allocator);
    self.plugins.refresh.registrations.deinit(self.allocator);
    for (self.plugins.refresh.signatures.items) |s| self.allocator.free(s.signature);
    self.plugins.refresh.signatures.deinit(self.allocator);
    self.plugins.emotion.scope_stack.deinit(self.allocator);
    if (self.plugins.emotion.newline_offsets) |*list| list.deinit(self.allocator);
    self.plugins.styled_components.css_prop_pending_decls.deinit(self.allocator);
    // collision 발생 시 mangled name 은 heap-owned. owned flag 로 free 판정 (Zig 의
    // string-literal pooling 이 implementation-defined 이라 ptr 비교 fragile).
    const sc = &self.plugins.styled_components;
    if (sc.css_prop_inject_name_owned) self.allocator.free(sc.css_prop_inject_name);
    self.trailing_nodes.deinit(self.allocator);
    self.generator_label_stack.deinit(self.allocator);
    self.label_scope.deinit(self.allocator);
    self.object_super_homes.deinit(self.allocator);
    self.object_super_home_references.deinit(self.allocator);
    self.generator_temp_var_spans.deinit(self.allocator);
    self.generator_state_refs.deinit(self.allocator);
    self.generator_state_semantic_refs.deinit(self.allocator);
    self.deferred_generator_loop_owners.deinit(self.allocator);
    self.generator_source_owners.deinit(self.allocator);
    var loop_migrations = self.deferred_generator_loop_migrations.valueIterator();
    while (loop_migrations.next()) |migration| {
        self.allocator.free(migration.header_symbol_ids);
        self.allocator.free(migration.parameter_symbol_ids);
    }
    self.deferred_generator_loop_migrations.deinit(self.allocator);
    self.deferred_generator_helper_refs.deinit(self.allocator);
    self.tagged_template_fns.deinit(self.allocator);
    self.enclosing_private_scopes.deinit(self.allocator);
    self.enclosing_class_names.deinit(self.allocator);
    if (self.name_arena) |*a| a.deinit();
    if (self.block_rename_map) |*m| m.deinit(self.allocator);
    self.parameter_inferred_names.deinit(self.allocator);
    if (self.define_names) |*names| names.deinit();
    if (self.host_name_uses) |*uses| uses.deinit();
    self.pure_classes.deinit(self.allocator);
    self.finished_nodes.deinit(self.allocator);
    self.class_inferred_names.deinit(self.allocator);
    self.runtime_key_class_names.deinit(self.allocator);
    self.synthetic_names.deinit(self.allocator);
    self.scoped_synthetic_names.deinit(self.allocator);
    self.scoped_generated_names.deinit(self.allocator);
    self.runtime_helper_aliases.deinit(self.allocator);
    self.synthetic_taken.deinit(self.allocator);
    self.late_output_name_bases.deinit(self.allocator);
    if (self.user_symbol_names) |*set| set.deinit(self.allocator);
    if (self.synthetic_idents) |*set| set.deinit(self.allocator);
    for (self.const_enums.items) |decl| {
        self.allocator.free(decl.name);
        for (decl.members) |m| {
            self.allocator.free(m.name);
            if (m.value == .string) self.allocator.free(m.value.string);
        }
        self.allocator.free(decl.members);
    }
    self.const_enums.deinit(self.allocator);
    for (self.namespaced_const_enums.items) |entry| self.allocator.free(entry.path);
    self.namespaced_const_enums.deinit(self.allocator);
    self.decorated_class_aliases.deinit(self.allocator);
    self.namespace_path.deinit(self.allocator);
    for (self.enum_values.items) |decl| {
        self.allocator.free(decl.name);
        for (decl.members) |m| {
            self.allocator.free(m.name);
            if (m.value == .string) self.allocator.free(m.value.string);
        }
        self.allocator.free(decl.members);
    }
    self.enum_values.deinit(self.allocator);
    self.enum_outer_storage_bindings.deinit(self.allocator);
    self.enum_outer_source_ids.deinit(self.allocator);
    self.enum_outer_exported_ids.deinit(self.allocator);
    {
        var it = self.regex_var_map.iterator();
        while (it.next()) |entry| self.allocator.free(entry.value_ptr.*);
        self.regex_var_map.deinit(self.allocator);
    }
}

/// semantic analyzer의 symbol_ids를 통합 배열로 복사한다.
/// 파서 노드 영역(0..parser_node_count-1)에 symbol_id를 채운다.
/// Legacy callers guarantee a same-input graph. New owner-aware callers can
/// additionally reject a foreign AST even when its numeric node IDs coincide.
pub fn initSymbolIds(self: *Transformer, analyzer_symbol_ids: []const ?u32) Error!void {
    try importSourceSymbolIds(self, analyzer_symbol_ids);
}

pub fn initSymbolIdsOwned(self: *Transformer, owner: *const Ast, analyzer_symbol_ids: []const ?u32) (Error || error{ InvalidSourceOwner, InvalidSourceLayout })!void {
    if (owner != (self.semantic_source_ast orelse self.ast)) return error.InvalidSourceOwner;
    if (analyzer_symbol_ids.len != owner.nodes.items.len) return error.InvalidSourceLayout;
    try importSourceSymbolIds(self, analyzer_symbol_ids);
}

fn importSourceSymbolIds(self: *Transformer, analyzer_symbol_ids: []const ?u32) Error!void {
    try self.symbol_ids.appendSlice(self.allocator, analyzer_symbol_ids);
    // Consume canonical source enum anchors. No name/span lookup selects an
    // identity, and a namespace preceding its merged enum sees this exact SID.
    for (self.ast.nodes.items[0..self.parser_node_count]) |node| {
        if (node.tag != .ts_enum_declaration) continue;
        const name = self.ast.readExtraNode(node.data.extra, ast_mod.EnumExtra.name);
        if (name.isNone() or @backingInt(name) >= analyzer_symbol_ids.len) continue;
        if (analyzer_symbol_ids[@backingInt(name)]) |id| {
            const entry = try self.enum_outer_source_ids.getOrPut(self.allocator, id);
            if (!entry.found_existing) entry.value_ptr.* = name;
        }
    }
}

/// #2869 helper marker 등록. caller 는 새로 만든 NodeIndex 를 넘긴다.
pub fn markRuntimeHelperRef(self: *Transformer, idx: ast_mod.NodeIndex) Error!void {
    const raw = @backingInt(idx);
    if (self.runtime_helper_ref_index.contains(raw)) return;
    try self.helper_ref_nodes.append(self.allocator, raw);
    try self.runtime_helper_ref_index.put(self.allocator, raw, {});
}

/// #2869 marker 를 caller 소유 sorted slice 로 transfer. resync analyzer 가
/// binary search 로 사용. `alloc` 은 cache lifetime (parse_arena) 의 allocator.
pub fn ownedHelperRefNodes(self: *Transformer, alloc: std.mem.Allocator) Error![]u32 {
    const items = self.helper_ref_nodes.items;
    if (items.len == 0) return &.{};
    const out = try alloc.dupe(u32, items);
    std.mem.sort(u32, out, {}, std.sort.asc(u32));
    return out;
}

/// Copy only live explicit-global reference nodes with no attached user symbol.
/// Semantic resync consumes this sorted sidecar to keep generated globals out of
/// same-named source scopes. `makeRootScopeRef` nodes that were attached to a
/// source binding remain ordinary references.
pub fn ownedExplicitGlobalRefNodes(self: *Transformer, alloc: std.mem.Allocator) Error![]u32 {
    if (self.explicit_global_reference_nodes.count() == 0) return &.{};

    var nodes: std.ArrayListUnmanaged(u32) = .empty;
    defer nodes.deinit(alloc);
    var it = self.explicit_global_reference_nodes.keyIterator();
    while (it.next()) |key| {
        const raw = key.*;
        if (raw >= self.ast.nodes.items.len) continue;
        const node = self.ast.nodes.items[raw];
        if (node.tag != .identifier_reference and node.tag != .assignment_target_identifier) continue;
        if (raw < self.symbol_ids.items.len and self.symbol_ids.items[raw] != null) continue;
        try nodes.append(alloc, raw);
    }
    const out = try nodes.toOwnedSlice(alloc);
    std.mem.sort(u32, out, {}, std.sort.asc(u32));
    return out;
}
