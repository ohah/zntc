//! ZNTC Transformer — 핵심 변환 엔진
//!
//! 단일 AST를 append-only로 변환한다.
//!
//! 작동 원리:
//!   1. 파서 AST 를 확보 — 두 경로:
//!      - `init`: cloneForTransformer() 로 복제 (bundler/HMR — 원본 보존 의무).
//!      - `initFromOwnedAst`: 복제 없이 parser.ast 의 ownership 양도받아 in-place mutate
//!        (transpile path — RFC_TRANSFORMER_OWN_AST, clone deep copy 회피).
//!   2. 파서 노드(0..parser_node_count-1)를 읽기 전용으로 탐색
//!   3. 변환된 노드를 같은 AST 끝에 append
//!   4. string_table이 하나이므로 파서에서 만든 합성 이름도 codegen에서 읽을 수 있음
//!
//! 메모리:
//!   - `init`: ast 는 트랜스포머 allocator 로 복제됨 (원본 module.ast 보존).
//!   - `initFromOwnedAst`: ast 는 caller (parser.ast) 와 동일 instance — 복제 없음.
//!   - source는 원본과 같은 슬라이스를 참조 (zero-copy)

const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const ast_mod = @import("../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Ast = ast_mod.Ast;
const VariableDeclarationKind = ast_mod.VariableDeclarationKind;
const token_mod = @import("../lexer/token.zig");
const Span = token_mod.Span;
const plugin_state = @import("plugin_state.zig");
const PluginState = plugin_state.PluginState;
const jsx_lowering_mod = @import("jsx_lowering.zig");
const Symbol = @import("../semantic/symbol.zig").Symbol;
const SymbolId = @import("../semantic/symbol.zig").SymbolId;
const SemanticReference = @import("../semantic/symbol.zig").Reference;
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const SemanticEditor = @import("../semantic/editor.zig").SemanticEditor;
const ReferenceFlags = @import("../semantic/symbol.zig").ReferenceFlags;
const tagged_template_mod = @import("transformer/tagged_template.zig");
const flow_mod = @import("transformer/flow.zig");
const define_mod = @import("transformer/define.zig");
const namespace_mod = @import("transformer/namespace.zig");
const drop_mod = @import("transformer/drop.zig");
const type_only_mod = @import("transformer/type_only.zig");
const options_mod = @import("options.zig");
const runtime_helper_bits = @import("runtime_helper_bits.zig");
const state_mod = @import("state.zig");
pub const ast_plugin_mod = @import("ast_plugin.zig");
pub const AstTransformCtx = ast_plugin_mod.AstTransformCtx;
pub const FunctionInfo = ast_plugin_mod.FunctionInfo;
pub const AutoLabelMode = options_mod.AutoLabelMode;
pub const BindingLite = options_mod.BindingLite;

pub const ErasedTypeImportInlineSpecifierProof = struct {
    specifier_index: NodeIndex,
    specifier_node: Node,
    imported_index: NodeIndex,
    imported_node: Node,
};

pub const ErasedTypeImportExternalReferenceProof = struct {
    import_node: Node,
    import_node_index: NodeIndex,
    import_local_node: Node,
    import_local_node_index: NodeIndex,
    inline_specifier: ?ErasedTypeImportInlineSpecifierProof = null,
    import_symbol_id: u32,
    import_symbol: Symbol,
    reference_node: Node,
    reference: SemanticReference,
};
pub const DefineEntry = options_mod.DefineEntry;
pub const ModuleSpecifierMapEntry = options_mod.ModuleSpecifierMapEntry;
pub const Plugin = options_mod.Plugin;
pub const RuntimeHelpers = runtime_helper_bits.RuntimeHelpers;
pub const TransformOptions = options_mod.TransformOptions;
pub const LexicalCaptureKind = enum { this_value, arguments_value, new_target_value };
pub const StatementPublication = struct {
    symbol_id: @import("../semantic/symbol.zig").SymbolId,
    scope: ScopeId,
    stmt: u32,
    scope_stmt: u32,
};
/// Field visits and the source constructor share one actual storage identity
/// even when traversal opens different capture frames for them.
pub const NativeFieldCapturePlan = struct {
    derived: bool = false,
    initialize_on_super: bool = false,
    frame: u32 = 0,
    scope: ScopeId = .none,
    this_declaration: NodeIndex = .none,
    symbol_id: ?u32 = null,
};
/// Actual ordinary enum IIFE storage, allocated before its member expressions.
pub const EnumCapturePlan = struct {
    frame: u32,
    scope: ScopeId,
    this_declaration: NodeIndex = .none,
    symbol_id: ?u32 = null,
};
pub const DeferredGeneratorLoopMigration = struct {
    loop_function: NodeIndex,
    body: NodeIndex,
    enclosing_function_scope: ScopeId,
    /// The loop's own header scope. A loop without one (`do`, `while`) is called from the
    /// surrounding block, whose bindings do not move with the loop body: `.none`.
    header_scope: ScopeId,
    header_symbol_ids: []const u32,
    parameter_symbol_ids: []const u32,
    state_callback: NodeIndex = .none,
    state_callback_scope: ScopeId = .none,
    function_reparented: bool = false,
    body_migrated: bool = false,
};

pub const DeferredGeneratorLoopOwner = struct {
    function_scope: ?ScopeId = null,
    migration_complete: bool = false,
};

pub const NamespaceExportFrame = struct {
    parameter_symbol_id: u32,
    /// Canonical SymbolId for the namespace object shared by merged declarations.
    owner_symbol_id: ?u32 = null,
    exported_symbol_ids: std.AutoHashMapUnmanaged(u32, void) = .empty,
};

/// 단일 AST append-only 변환기.
///
/// 사용법:
/// ```zig
/// var t = try Transformer.init(allocator, &source_ast, .{});
/// const new_root = try t.transform();
/// // t.ast 에 변환된 AST가 들어있다
/// ```
pub const GeneratedTempBinding = struct {
    binding: NodeIndex,
    name_span: Span,
    /// Existing source bindings retain their SymbolId when moved into output storage.
    symbol_id: ?u32 = null,
    /// `true` means this declaration belongs to the generated state-machine
    /// callback. Otherwise the exact wrapper `owner_scope` is required.
    callback_local: bool = false,
    /// Exact var owner recorded when the wrapper binding is produced.
    owner_scope: ScopeId = .none,
    /// Stable allocator identity for a capture whose binding is deferred.
    temp_producer_id: ?u64 = null,
};

pub const PendingTempProducerReference = struct {
    temp_producer_id: u64,
    name_span: Span,
    node: NodeIndex,
    scope: ScopeId,
    flags: @import("../semantic/symbol.zig").ReferenceFlags,
};

/// Exact identity reserved for one generator temp at producer creation. The
/// record is aligned by index with `generator_temp_var_spans` so hoisting
/// preserves emission order without recovering identity from a span.
pub const GeneratorTempProducerIdentity = struct {
    /// Allocator handle selected when this generator temp was created.
    temp_producer_id: ?u64 = null,
    symbol_id: ?u32 = null,
    owner_scope: ScopeId = .none,
    producer_owned: bool = false,
    /// Exact AST binding supplied by the registration caller, even when the
    /// semantic ID is deferred until the wrapper declaration is emitted.
    binding: NodeIndex = .none,
    /// Exact source binding when a generated wrapper var preserves a binding
    /// that existed before state-machine lowering.
    source_binding: NodeIndex = .none,
};

/// Generated state-callback references retain their producer-selected binding
/// node until the callback's final scope exists.
pub const GeneratedTempReference = struct {
    binding: NodeIndex,
    reference: NodeIndex,
    scope: ScopeId,
    flags: @import("../semantic/symbol.zig").ReferenceFlags,
};

/// Temporary references are deferred until their generated binding is
/// available. Keep the exact full spelling span and owning state-machine
/// scope in the key so nested callbacks cannot consume one another's refs.
pub const PendingTempRefKey = struct {
    name_start: u32,
    name_end: u32,
    producer_scope: ScopeId = .none,

    pub fn fromSpan(name_span: Span, producer_scope: ScopeId) PendingTempRefKey {
        return .{
            .name_start = name_span.start,
            .name_end = name_span.end,
            .producer_scope = producer_scope,
        };
    }
};

pub const ParameterBodyVarCopy = struct {
    function_scope: ScopeId,
    body_var_symbol_id: u32,
    parameter_symbol_id: u32,
    source_span: Span,
    native_fdi_role: bool = false,
};

pub const Transformer = struct {
    pub const WrapperClassSelf = struct {
        source_class: NodeIndex,
        declaration: NodeIndex,
        binding: NodeIndex,
        symbol: u32,
        wrapper_scope: ScopeId,
        wrapper: NodeIndex,

        pub fn insert(self: @This(), allocator: std.mem.Allocator, records: *std.AutoHashMapUnmanaged(NodeIndex, @This())) error{ OutOfMemory, DuplicateSourceClass }!void {
            const entry = try records.getOrPut(allocator, self.source_class);
            if (entry.found_existing) return error.DuplicateSourceClass;
            entry.value_ptr.* = self;
        }
    };

    pub const LoweredClassOwner = struct { node: NodeIndex, source_scope: ScopeId };
    pub const GeneratedSuperCall = struct {
        /// External original input anchor; cloning output never remaps it.
        source_call: NodeIndex = .none,
        constructor_frame: u32,
        constructor_scope: ScopeId,
        use_scope: ScopeId,
        target_symbol: ?SymbolId,
        callee_symbol: ?SymbolId = null,
        result_assignment: NodeIndex = .none,
        result_symbol: ?SymbolId = null,
        pending_result_producer_id: u64 = 0,
        result_scope: ScopeId = .none,
        evaluation_sequence: NodeIndex = .none,
        check_symbol: ?SymbolId = null,
        flags: ReferenceFlags = .{ .write = true },
        native: bool,
    };
    pub const DerivedConstructorNewTarget = struct {
        owner_scope: ScopeId = .none,
        this_declaration: NodeIndex = .none,
        this_symbol_id: ?SymbolId = null,
        binding: NodeIndex,
        name_span: Span,
        symbol_id: ?SymbolId,
        capture_frame: u32,
    };

    pub const ClassSuperParameter = struct {
        binding: NodeIndex,
        name_span: Span,
        symbol_id: ?SymbolId,
    };

    pub const ClassSelfWriteTarget = struct {
        inner_id: u32,
        target_name: []const u8,
        target_id: ?@import("../semantic/symbol.zig").SymbolId,
        previous: ?*@This(),
    };
    active_lowered_class: ?LoweredClassOwner = null,
    class_factory_statement_lists_changed: bool = false,
    pending_deferred_super_class_plan: ?@import("deferred_super_class_lowering.zig").Plan = null,
    computed_object_helper_source: ?@import("computed_object_helper_authority.zig").Source = null,
    computed_object_helper_applications: std.ArrayListUnmanaged(@import("computed_object_helper_authority.zig").Application) = .empty,
    native_noop_source: ?@import("native_noop_graph.zig").Source = null,
    native_noop_copy_index: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    native_noop_copies: std.ArrayListUnmanaged(@import("native_noop_graph.zig").Copy) = .empty,
    native_noop_invalid: bool = false,
    entry_graph_source: ?@import("sideeffect_entry_graph.zig").Source = null,
    entry_graph_copy_index: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    entry_graph_copies: std.ArrayListUnmanaged(@import("sideeffect_entry_graph.zig").Copy) = .empty,
    entry_graph_imports: std.ArrayListUnmanaged(@import("sideeffect_entry_graph.zig").ImportEvent) = .empty,
    entry_graph_invalid: bool = false,
    entry_graph_before_binder: bool = false,
    entry_graph_before_binder_root: ?NodeIndex = null,
    entry_graph_metadata_seal: ?@import("sideeffect_entry_graph.zig").MetadataSeal = null,
    native_noop_before_binder: bool = false,
    native_noop_before_binder_root: ?NodeIndex = null,
    optional_nullish_source: ?@import("optional_nullish_composition.zig").Source = null,
    optional_nullish_published_root: ?NodeIndex = null,
    optional_nullish_capture: ?*@import("optional_nullish_composition.zig").Capture = null,
    optional_nullish_applications: std.ArrayListUnmanaged(@import("optional_nullish_composition.zig").Application) = .empty,
    virtual_provider_source: ?@import("virtual_helper_provider_certificate.zig").Source = null,
    virtual_provider_visits: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    virtual_provider_before_binder_root: NodeIndex = .none,
    native_private_field_source: ?@import("native_private_field_certificate.zig").Source = null,
    native_private_field_applications: std.ArrayListUnmanaged(@import("native_private_field_certificate.zig").Applied) = .empty,
    legacy_assignment_field_source: ?@import("legacy_assignment_field_certificate.zig").Source = null,
    class_initializer_source: ?@import("class_initializer_publication.zig").Source = null,
    class_initializer_domain: ?*const Ast = null,
    class_initializer_frames: std.ArrayListUnmanaged(@import("class_initializer_publication.zig").Frame) = .empty,
    legacy_assignment_field_applications: std.ArrayListUnmanaged(@import("legacy_assignment_field_certificate.zig").Applied) = .empty,
    selective_class_candidate: ?@import("selective_class_certificate.zig").Source = null,
    selective_class_applications: std.ArrayListUnmanaged(@import("selective_class_certificate.zig").Applied) = .empty,
    active_class_self_write_target: ?*ClassSelfWriteTarget = null,
    class_self_written_symbols: std.AutoHashMapUnmanaged(u32, void) = .empty,
    class_self_written_symbols_built: bool = false,
    /// 통합 AST. 파서 노드(0..parser_node_count-1)는 읽기 전용,
    /// 트랜스포머가 추가한 노드(parser_node_count..)는 append-only.
    /// `*Ast` — Transformer 가 소유권을 가진다 (clone 경로). D1b-2 의 `initInPlace` 는
    /// 외부 소유 AST 를 borrow 하는 variant 로 같은 필드를 공유.
    ast: *Ast,
    /// Opaque identity of the live semantic input domain (clone preserves indices).
    semantic_source_ast: ?*const Ast = null,

    /// 파서 노드 수. transform() 시작 시 루트 인덱스(parser_node_count - 1) 계산에 사용.
    parser_node_count: u32,

    /// ast ownership — `init` 은 owned (clone 후 transformer 가 free), `initBorrow` 는
    /// borrowed (외부 owner 가 free). deinit 분기에 사용 (#1961 후속).
    ast_ownership: AstOwnership = .owned,

    /// 설정
    options: TransformOptions,

    /// `options.react_refresh` + `options.jsx_filename` 의 Vite plugin-react path filter
    /// (`.[jt]sx?$`/`.mjs$` + `node_modules` 제외) 결합 결과. jsx_filename 이 모듈 단위
    /// 고정이라 init 시점에 한 번 계산. 함수 노드마다 호출되는 hot path 에서 path 재스캔 회피.
    refresh_enabled_cached: bool = false,

    /// A node whose children did not change is not copied, see `lifecycle.zig`.
    keeps_unchanged_nodes: bool = false,

    /// allocator (ArrayList 호출에 필요)
    allocator: std.mem.Allocator,

    /// 임시 버퍼 (리스트 변환 시 재사용)
    scratch: std.ArrayList(NodeIndex),

    /// 보류 노드 버퍼 (1→N 노드 확장용).
    /// enum/namespace 변환 시 원래 노드 앞에 삽입할 문장(예: `var Color;`)을 저장.
    /// visitExtraList가 각 자식 방문 후 이 버퍼를 드레인하여 리스트에 삽입한다.
    pending_nodes: std.ArrayList(NodeIndex),

    /// 통합 symbol_ids. 파서 노드 영역은 semantic analyzer가 채우고,
    /// 트랜스포머 노드 영역은 propagateSymbolId/copySymbolId가 채운다.
    /// 빈 슬라이스이면 symbol 전파 비활성.
    symbol_ids: std.ArrayList(?u32) = .empty,
    /// 새 참조 노드 → 최초 출처 참조 노드. `SymbolId` 복사와 별개로
    /// read/write·문장 위치의 출처를 보존한다. 바인딩→참조 생성은 여기에 넣지 않는다.
    reference_origin_map: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Exact identity-changing class-self replacements, recorded by their creator.
    static_class_reference_origins: std.AutoHashMapUnmanaged(u32, struct {
        source: NodeIndex,
        source_symbol_id: u32,
        class_value_symbol_id: u32,
        class_binding: NodeIndex,
        reference: @import("../semantic/symbol.zig").Reference,
    }) = .empty,
    /// Provenance for generated refs that intentionally remain external.
    /// Coverage audits and bundler semantic resync both consume this marker set.
    explicit_global_reference_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty,
    cjs_export_assignment_references: std.ArrayList(@import("cjs_export_assignment.zig").ModuleReference) = .empty,
    /// Standalone lenient-JS mangling may detach exact reads left after a local
    /// const enum is erased, but only after proving that no output binding of
    /// the same spelling survives. The value is the source enum binding node.
    erased_const_enum_external_reference_origins: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    detach_erased_const_enum_external_reads: bool = false,
    /// Exact source proof for reads detached from an erased declaration-level
    /// type import. The key is the surviving external output reference node.
    erased_type_import_external_references: std.AutoHashMapUnmanaged(u32, ErasedTypeImportExternalReferenceProof) = .empty,
    erased_const_enum_binding_handoffs: std.ArrayList(@import("erased_const_enum_handoff.zig").Plan) = .empty,
    dropped_statement_sources: std.ArrayList(@import("drop_statement_retirement.zig").Source) = .empty,
    erased_const_enum_declaration_sources: std.ArrayList(@import("erased_const_enum_handoff.zig").DeclarationSource) = .empty,
    /// Graph prepass can retain this provenance across a later semantic resync.
    record_explicit_global_references: bool = false,
    /// Where the end of the transform leaves what the output contains, for a caller that asks for it.
    output_program: ?*@import("../semantic/reference_walk.zig").Program = null,
    /// A standalone caller that leaves syntax alone needs just the final set.
    /// Only valid until the next edit of the tree.
    output_reachable: ?*@import("../parser/ast_walk.zig").NodeMap(void) = null,
    /// Bundler retention must not treat opaque define text as an exact graph
    /// replacement; its lexical references are intentionally not represented
    /// by AST nodes or SymbolIds.
    has_opaque_define_replacement: bool = false,
    unresolved_reference_nodes: ?*const std.AutoHashMapUnmanaged(u32, void) = null,
    /// Exact unresolved source nodes the semantic analyzer resolved as writes.
    /// Erased-import graph exceptions must reject them, including shorthand
    /// destructuring leaves that keep the `identifier_reference` AST tag.
    unresolved_reference_write_nodes: ?*const std.AutoHashMapUnmanaged(u32, void) = null,

    /// #2869 transformer 가 emit 한 runtime helper identifier_reference 노드 인덱스.
    /// resync 의 SemanticAnalyzer 가 이 marker 를 보고 user scope 와 격리된 별도
    /// `helper_scope_map` 으로 binding → user 의 동일 이름 local 선언이 helper call
    /// 을 shadow 하지 못한다. esbuild/swc 의 symbol-bound runtime helper 모델.
    /// invariant: `markRuntimeHelperRef` 호출처는 매번 새로 만든 NodeIndex 만 넣으므로
    /// 중복 entry 가 발생하지 않음 — dedupe 불필요.
    helper_ref_nodes: std.ArrayListUnmanaged(u32) = .empty,
    runtime_helper_ref_index: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Exact named simple-class constructor bindings that need their source
    /// name-preservation flag after bundler semantic resync.
    preserved_simple_class_names: std.ArrayListUnmanaged(u32) = .empty,
    tracked_runtime_helper_refs: std.ArrayListUnmanaged(struct {
        node: NodeIndex,
        scope: ScopeId,
        symbol_id: u32,
    }) = .empty,
    tracked_runtime_helper_ref_index: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    /// Import binding nodes attached to helper symbols during finalization.
    /// Generated call references already own their SymbolId before this point.
    runtime_helper_import_bindings: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Callsite-reserved helper IDs keyed by canonical helper export name.
    /// Aggregated helper imports consume these exact handles even when local
    /// aliases are minified.
    runtime_helper_symbol_ids: std.StringHashMapUnmanaged(SymbolId) = .empty,
    /// Generated this/arguments capture declarations needed by parameter
    /// defaults. Pass 2 inserts default initializers after these statements.
    parameter_capture_statements: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Non-simple parameter lists use a separate environment from body vars.
    /// ES5 lowering copies each shared parameter's final value into its body var
    /// binding after parameter initializers run.
    parameter_body_var_copies: std.ArrayListUnmanaged(ParameterBodyVarCopy) = .empty,
    /// Exact binding nodes created while lowering destructuring declarations.
    /// Namespace export printing keeps these temporary stores local to its IIFE.
    destructuring_temp_bindings: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// The expression an expression statement is visiting: its value is
    /// dropped (an array destructuring then needs no value temp, #4799).
    discarded_expression: NodeIndex = .none,
    /// Visiting an async generator's inner `function*` body: an `await` lowers
    /// to `yield __await(…)` rather than a plain `yield` (#4798).
    in_async_generator_body: bool = false,
    /// Whether the file has a `super`. Asked for the first loop.
    file_has_super: ?bool = null,
    /// for-await lowering temp span + var scope -> exact SymbolId. Its later
    /// hoisted declaration reuses this ID without merging unrelated temps.
    synthetic_temp_symbol_ids: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Output declaration kind while lowering one destructuring declaration.
    namespace_iife_scope: ScopeId = .none,
    /// Directly emitted namespace variable references are materialized as
    /// symbol-bound member expressions while their namespace body is visited.
    namespace_export_frames: std.ArrayListUnmanaged(NamespaceExportFrame) = .empty,
    /// Semantic analyzer maps used to resolve merged namespace member proxies
    /// while lowering references into ordinary member expressions.
    namespace_member_owners: ?*const std.AutoHashMapUnmanaged(u32, u32) = null,
    namespace_declaration_owners: ?*const std.AutoHashMapUnmanaged(u32, u32) = null,
    namespace_temp_bindings: std.ArrayListUnmanaged(struct { binding: NodeIndex, span: token_mod.Span, scope: ScopeId }) = .empty,

    /// semantic analyzer의 심볼 테이블 (unused import 판별용).
    /// 비어 있으면 unused import 제거 비활성.
    symbols: []const Symbol = &.{},

    /// #4220: 합성 temp(_a, _b2 …)와 충돌하는 사용자 심볼 이름 집합 (lazy).
    /// 키는 source 슬라이스 (ast/source 수명 — transform 동안 안정).
    temp_collision_set: ?std.StringHashMapUnmanaged(void) = null,
    /// Exact spans allocated for generated transform temps. Unlike the
    /// per-function counter map, this history survives nested counter resets.
    generated_temp_spans: std.ArrayListUnmanaged(@import("../lexer/token.zig").Span) = .empty,

    /// #1791 per-reference 기록 (`semantic/analyzer::SemanticAnalyzer.references`).
    /// import binding elision 판정은 `Symbol.reference_count` 대신 여기서 symbol 별
    /// Reference 를 돌며 **value-use 가 하나라도 있는지** 로 판단한다. 비어있으면
    /// elision 비활성 (보수적 보존). caller 가 symbols 와 함께 설정.
    references: []const @import("../semantic/symbol.zig").Reference = &.{},
    lexical_tdz_plan: ?*@import("lexical_tdz.zig").Plan = null,
    /// 분석기 스코프·스코프별 이름 표·선언 없는 전역 — 심볼 기준 블록 스코핑 표(#4760 4단계)용.
    scopes: []const @import("../semantic/scope.zig").Scope = &.{},
    scope_maps: []const std.StringHashMapUnmanaged(usize) = &.{},
    /// analyzer가 기록한 원본 스코프 생성 노드 → ScopeId. 별도 소유권은 analyzer/module에 있다.
    scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    pending_erased_import_bindings: @import("../semantic/source_owned_retirement.zig").Map = .empty,
    source_owned_retirements: @import("../semantic/source_owned_retirement.zig").Map = .empty,
    scope_history: @import("../semantic/scope_frame_history.zig").History = .{},
    node_scope_provenance: @import("../semantic/node_scope_provenance.zig").Map = .empty,
    transformed_node_scope_provenance: @import("../semantic/node_scope_provenance.zig").Map = .empty,
    node_scope_provenance_changed: bool = false,
    class_self_symbol_map: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Transient producer receipts for a fresh wrapper-local class self.
    /// These are consumed before publication; no cache or source identity is inferred.
    wrapper_class_self_bindings: std.AutoHashMapUnmanaged(NodeIndex, WrapperClassSelf) = .empty,
    /// The wrapper and the declaration of such a receipt, with its source class. The content of a static
    /// block is visited again when the block itself is lowered, and both nodes are copied then.
    wrapper_class_self_nodes: std.AutoHashMapUnmanaged(NodeIndex, NodeIndex) = .empty,

    /// Anonymous default class declarations lower to an outer synthetic var.
    /// Keep its exact binding node so the export reference targets its SymbolId.
    lowered_anonymous_class_export_bindings: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty,
    /// 원본 scope owner가 동일한 종류의 새 노드로 복사되었을 때의 old → new 매핑.
    /// scope_owner_map 자체는 analyzer 소유라 변환 중 수정하지 않는다.
    scope_owner_remaps: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Source owner indices overwritten in-place by a wrapper node. Their
    /// analyzer scope ownership must not remain on the replacement node.
    scope_owner_removed: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Intermediate copies of a parsed or generated owner retain their origin.
    /// Final reachability chooses one live copy for each scope.
    scope_owner_origins: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Producer-marked classes with no source class self anchor.
    generated_class_without_source_anchor: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// While visiting a copied worklet class body, scope-owning source nodes
    /// are copied onto the factory path so the two emitted class bodies keep
    /// independent output ScopeIds.
    generated_class_copy_depth: u32 = 0,
    /// A copied factory method's class-self read must get its own reference
    /// node and bind directly to the reconstructed class's inner identity.
    generated_class_copy_source_self_symbol: ?u32 = null,
    generated_class_copy_target_self_symbol: ?u32 = null,
    /// Stage 3 class wrappers move a named source class-self SymbolId to the
    /// wrapper local; the anonymous implementation class gets its own name.
    generated_class_self_relocated_to_wrapper: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Pass 2에서 복사된 함수 노드의 원래 스코프를 찾는다.
    transformed_scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    current_scope: ScopeId = .none,
    /// Static field initializers are visited before being moved out of the
    /// class body. Their generated var temps must wait for the output hoist
    /// owner before their SymbolIds are reserved.
    static_field_initializer_depth: u32 = 0,
    static_class_contexts: std.ArrayListUnmanaged(@import("static_class_capture.zig").Frame) = .empty,
    static_class_captures: std.AutoHashMapUnmanaged(u32, @import("static_class_capture.zig").Capture) = .empty,
    /// Creator records consumed by takeDeclaration; active lifecycle stays empty.
    completed_static_class_captures: std.AutoHashMapUnmanaged(u32, @import("static_class_capture.zig").Capture) = .empty,
    pending_static_initializer_transfers: std.ArrayList(@import("class_strict_context.zig").PendingInitializer) = .empty,
    initializer_temps: ?@import("class_strict_context.zig").InitializerTemps = null,
    /// Manual generator operation collection carries lexical insertion context
    /// separately from `current_scope`, which remains the visitor's source scope.
    generator_operation_scope: ScopeId = .none,
    /// Exact function scope owning the state machine currently being collected.
    /// Source-node scope owners can still point outside extracted generator
    /// loops, so generated wrapper temps must use this scope when available.
    generator_state_machine_scope: ScopeId = .none,
    /// Reserved switch lexical owner for native-region writes before operation collection.
    generator_native_var_scope: ScopeId = .none,
    /// 첫 합성 바인딩이 필요할 때만 기존 의미 정보를 복사한다.
    semantic_edit_enabled: bool = false,
    /// Query-local bundler capability; never part of parser cache options.
    native_module_using_boundary: bool = false,
    /// Graph-owned startup phase; excluded from standalone/file-boundary output.
    legacy_default_name_instantiation: bool = false,
    /// Exact constructor-owned declaration payloads whose lexical storage survives copies.
    native_module_using_declaration_extras: std.AutoHashMapUnmanaged(u32, ast_mod.VariableDeclarationKind) = .empty,
    /// An AST plugin supplied trailing code that could not be copied with
    /// exact syntax and lexical identity. The graph prepass turns this into a
    /// diagnostic so generated code is never silently omitted.
    plugin_injection_failed: bool = false,
    /// What the first `onFunction` hook that threw said. The graph reports it.
    plugin_failure: ?@import("ast_plugin.zig").PluginFailure = null,
    /// Why `LoweringFailed` was returned.
    failure: ?@import("failure.zig").Failure = null,
    semantic_editor: ?SemanticEditor = null,
    /// 선언보다 먼저 만들어진 nullish temp 참조. 생성 Span으로 hoist와 연결한다.
    pending_temp_refs: std.ArrayListUnmanaged(struct {
        name_start: u32,
        name_end: u32,
        producer_scope: ScopeId = .none,
        node: NodeIndex,
        scope: ScopeId,
        flags: ReferenceFlags,
        next: ?usize = null,
    }) = .empty,
    /// Generated references with producer-selected identity whose final
    /// output ScopeId is determined after their AST owner is assembled.
    pending_exact_symbol_refs: std.ArrayListUnmanaged(struct {
        node: NodeIndex,
        symbol_id: u32,
    }) = .empty,
    pending_temp_ref_chains: std.AutoHashMapUnmanaged(PendingTempRefKey, struct { first: usize, last: usize }) = .empty,
    /// Captured-temp references carry the allocator's stable producer identity
    /// until the corresponding hoisted binding receives its SymbolId.
    pending_temp_producer_refs: std.ArrayListUnmanaged(PendingTempProducerReference) = .empty,
    /// Exact generated lexical-capture uses, paired with the function frame
    /// that will emit their `_this` or `_arguments` declaration.
    lexical_capture_uses: std.ArrayListUnmanaged(struct {
        frame: u32,
        kind: LexicalCaptureKind,
        span: Span,
    }) = .empty,
    capture_refs: std.ArrayListUnmanaged(struct {
        node: NodeIndex,
        source: NodeIndex,
        scope: ScopeId,
        frame: u32,
        kind: LexicalCaptureKind,
        flags: ReferenceFlags = .{ .read = true },
    }) = .empty,
    capture_ref_by_origin: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    capture_binding_ids: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    live_arguments_cells: std.AutoHashMapUnmanaged(u32, @import("live_arguments.zig").Cell) = .empty,
    capture_frame: u32 = 0,
    native_field_capture_plan: ?*NativeFieldCapturePlan = null,
    native_constructor_timing_plans: std.AutoHashMapUnmanaged(u32, @import("native_constructor_timing.zig").Plan) = .empty,
    native_constructor_timing_fields: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    native_constructor_placement_scopes: std.AutoHashMapUnmanaged(u32, void) = .empty,
    native_arguments_declaration_origins: std.AutoHashMapUnmanaged(u32, ScopeId) = .empty,
    native_arguments_reference_origins: std.AutoHashMapUnmanaged(u32, @import("native_arguments.zig").ReferenceOrigin) = .empty,
    native_arguments_parameter_handoffs: std.AutoHashMapUnmanaged(u32, @import("native_arguments.zig").ParameterHandoff) = .empty,
    /// The exact ordinary callback currently being built from a define value.
    /// Nested define arrows inherit it; ordinary callbacks replace it.
    define_native_arguments_owner: ?ScopeId = null,
    native_constructor_reference_origins: std.AutoHashMapUnmanaged(u32, @import("native_constructor_guard.zig").ReferenceOrigin) = .empty,
    /// Borrowed only during transform; restored on every success/error return.
    native_arrow_statement_batch: ?*@import("native_arrow_statement_publication.zig").Batch = null,
    native_constructor_statement_handoffs: std.AutoHashMapUnmanaged(u32, StatementPublication) = .empty,
    native_constructor_statement_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty,
    enum_capture_plan: ?*EnumCapturePlan = null,
    /// Variables for literals whose methods read `super` that are declared before the literal is visited.
    declared_object_homes: std.AutoHashMapUnmanaged(u32, @import("object_super.zig").Home.Declared) = .empty,
    lowered_loop_key_classes: std.AutoHashMapUnmanaged(u32, void) = .empty,
    retained_loop_key_cells: std.AutoHashMapUnmanaged(u32, []@import("retained_class_keys.zig").Cell) = .empty,
    class_private_keys: ?*const class_deco.PrivateKeys = null,
    retained_class_key_plan: ?*@import("retained_class_keys.zig").Plan = null,
    retained_field_name_cell: ?@import("retained_class_keys.zig").Cell = null,
    retained_field_initializer_frame: u32 = 0,
    retained_field_initializer_static: bool = false,
    retained_field_this_plan: ?*@import("retained_field_arrow.zig").Plan = null,
    next_capture_frame: u32 = 1,
    /// Frame of captures that no function owns: `const f = () => this` at the
    /// top level. `capture_frame` stays 0 there; `captureProgramValues` declares them.
    program_capture_frame: u32 = std.math.maxInt(u32),
    /// Formal-parameter initializers evaluate in a separate environment from
    /// the function body. Downleveled arrows there must capture lexical values
    /// at creation time instead of reading body aliases.
    native_parameter_initializer_frame: u32 = 0,
    /// Pass 2 retains this function's native parameters when dynamic lookup
    /// prevents safe lowering. Lowered arrows in that environment need lexical
    /// capture wrappers because body aliases are out of scope.
    native_parameter_list_retained_for_dynamic_lookup: bool = false,
    lowered_parameter_temp_output_owner: NodeIndex = .none,
    native_parameter_default_root: NodeIndex = .none,
    native_parameter_name_hint: ?[]const u8 = null,
    /// Prepared wrapper parameter for lexical new.target in native defaults.
    /// Its binding and scope exist before any arrow child is visited.
    native_parameter_arrow_capture: ?@import("es_helpers.zig").TempIdentityCapture = null,
    native_parameter_arrow_this_capture: ?@import("es_helpers.zig").NativeParameterThisCapture = null,
    native_parameter_arrow_arguments_capture: ?@import("es_helpers.zig").TempIdentityCapture = null,
    native_parameter_property_capture_context: ?@import("es_helpers.zig").NativeParameterPropertyCaptureContext = null,
    /// Only initialized this environments can be snapshotted in native params.
    /// Derived constructors and their lexical arrows retain their live binding.
    native_parameter_this_snapshot_allowed: bool = true,
    /// Generated refs whose producer already selected an exact SymbolId are
    /// bound by node handle after the final output-scope walk; output spelling
    /// is never used to select their identity. Some producers also reserve the
    /// final output ScopeId before that walk.
    /// Producer-owned private storage/function IDs. State-machine placement
    /// uses this typed set to move only this family's lexical bindings/uses.
    private_helper_symbol_ids: std.AutoHashMapUnmanaged(u32, void) = .empty,
    exact_output_ref_symbol_ids: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    exact_output_ref_scope_ids: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Generator for-in body reads whose final switch scope is selected only
    /// after an extracted callback's state machine has been built.
    deferred_generator_for_in_body_ref_scopes: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    capture_scope: ScopeId = .none,
    outermost_lowered_arrow_scope: ScopeId = .none,
    /// Exact name Span to the first SymbolId allocated for that transform temp.
    /// Later duplicate `var` declarations for the same generated temp
    /// reuse this identity instead of inventing a second symbol by text.
    bound_temp_symbols: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Exact generated `var` bindings emitted beside a state-machine callback.
    /// They are registered only after the callback scope exists, so references
    /// can be attached with their final output ScopeIds.
    stage3_metadata_binding_ids: std.AutoHashMapUnmanaged(u32, @import("../semantic/symbol.zig").SymbolId) = .empty,
    generator_state_bindings: std.ArrayListUnmanaged(GeneratedTempBinding) = .empty,
    /// Actual retained native-region visitor; nested state machines have a different depth.
    generator_native_region_state_depth: ?u32 = null,
    loop_declaration_births: @import("loop_declaration_handoff.zig").Registry = .empty,
    generator_collected_function_roots: std.AutoHashMapUnmanaged(u32, ScopeId) = .empty,
    generator_collected_function_declarations: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    generator_annex_b_var_bindings: std.AutoHashMapUnmanaged(u32, NodeIndex) = .empty,
    /// Setter values are created at the known outer Annex B variable owner.
    /// The head variables of loops that became functions, by symbol. Loops next to each other
    /// share the `var`, and with it the symbol.
    loop_head_bindings: std.AutoHashMapUnmanaged(u32, std.ArrayListUnmanaged(NodeIndex)) = .empty,
    /// The parameter of the `catch` around a `var` of the same name, by the binding of the `var`.
    caught_variables: std.AutoHashMapUnmanaged(u32, NodeIndex) = .empty,
    loop_annex_b_setters: std.AutoHashMapUnmanaged(u32, struct { binding: NodeIndex, value: NodeIndex, symbol: SymbolId, owner: ScopeId }) = .empty,
    generator_function_storage_changed: bool = false,
    generator_function_storage_scopes: std.AutoHashMapUnmanaged(u32, void) = .empty,
    generator_function_coordinate_program_changed: bool = false,
    generator_function_statement_value_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty,
    generator_function_coordinate_handoffs: std.AutoHashMapUnmanaged(u32, StatementPublication) = .empty,
    /// Exact pending uses for generated callback temps; these do not use the
    /// temp-name reference chain.
    generator_state_temp_refs: std.ArrayListUnmanaged(GeneratedTempReference) = .empty,
    generated_body_binding_moves: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Lowering helpers can run while their output is being assembled into a
    /// generated state-machine callback. Their temps must wait for that
    /// callback's scope instead of binding to the still-current source function.
    state_machine_depth: u32 = 0,
    unresolved_references: ?*const std.StringHashMapUnmanaged(void) = null,
    /// 심볼 → 블록 스코핑 새 이름(`x$N`). es5 블록 스코핑을 낮추고 분석기 스코프가 있을 때
    /// 변환 시작에 `block_rename_table` 로 만든다 (#4760). 없으면(스코프 정보 없는 경로)
    /// 예전 이름 스택 판정을 쓴다.
    block_rename_map: ?std.AutoHashMapUnmanaged(u32, []const u8) = null,
    /// Set while lowering the parameters of a sloppy function whose body reads
    /// `arguments` (#5668): its identifier parameters bind body `var`s fed
    /// from placeholder formals, so assigning one no longer writes the mapped
    /// `arguments` slot. Collects those bindings for the caller.
    unlinked_parameter_bindings: ?*std.ArrayList(NodeIndex) = null,
    /// The operand of the `export default` being visited: an anonymous class
    /// there is named "default" (#5669).
    default_export_operand: NodeIndex = .none,
    /// Ephemeral producer edges for emit-local native default declarations.
    default_export_copies: std.ArrayListUnmanaged(@import("module_lexical_initialization.zig").DefaultExportCopy) = .empty,
    /// Source initializer NodeIndex -> original inferred function/class name.
    parameter_inferred_names: std.AutoHashMapUnmanaged(u32, Span) = .empty,
    /// Output that stands in code which is still to be visited, like the fields of a class in its
    /// constructor. A second visit would lower what is lowered already.
    finished_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Classes without effects, see `pure_classes.zig`.
    pure_classes: @import("pure_classes.zig").Set = .empty,
    /// Nodes that a define must not replace, see `define.zig`. Collected at the first match.
    define_names: ?std.DynamicBitSet = null,
    host_name_uses: ?@import("host_names.zig").Uses = null,
    /// Anonymous source class NodeIndex -> the name its NamedEvaluation would
    /// give it ("" without a naming context). Class lowering that binds the
    /// class to a generated name (`_a`, `_Class`) restores it (#5519).
    class_inferred_names: std.AutoHashMapUnmanaged(u32, Span) = .empty,
    /// Sentinel inferred-name span start -> the runtime computed key that names
    /// an anonymous class value (#5527). `nameValue` reads the key instead.
    runtime_key_class_names: std.AutoHashMapUnmanaged(u32, struct {
        key: NodeIndex,
        class_raw: u32,
        temp_producer_id: ?u64 = null,
        named: bool = false,
    }) = .empty,
    /// Base spelling → module-wide collision-free spelling. Dynamic-eval names
    /// that need scope-specific choices live in `scoped_synthetic_names`.
    synthetic_names: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Early collision names are scope-specific when direct eval can observe
    /// them. Do not let a stricter scope rewrite another scope's spelling.
    scoped_synthetic_names: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Generated output names have the same per-scope direct-eval constraint,
    /// while retaining a module-wide preferred spelling when scopes agree.
    scoped_generated_names: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Standalone runtime helpers share the output's top-level scope with user
    /// declarations. Cache collision-free helper locals by their emitted name.
    runtime_helper_aliases: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// 이미 쓴 합성 결과 이름 — 서로 다른 합성 이름이 같은 결과로 겹치지 않게 (`_loop`→`_loop2` 와 두 번째 루프의 `_loop2`).
    synthetic_taken: std.StringHashMapUnmanaged(void) = .empty,
    /// Late standalone staging spelling -> readable output-name base. Includes
    /// collision-free names so final output can verify every deferred request
    /// has an exact late-name SymbolId (#5451).
    late_output_name_bases: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// 합성 생성 함수가 만든 식별자 노드 — 심볼 누락 검사기(`symbol_coverage`)가 켜졌을 때만 기록한다
    /// (null 이면 기록 안 함). 사용자 이름을 빌려 쓰는 합성 바인딩(`const C = class {}` 의 안쪽 `C`)을
    /// 사용자 식별자 누락으로 세지 않게 한다.
    synthetic_idents: ?std.AutoHashMapUnmanaged(u32, void) = null,
    /// 사용자 심볼 이름 집합 — 합성 이름 충돌 판정용, 처음 필요할 때 만든다.
    user_symbol_names: ?std.StringHashMapUnmanaged(void) = null,

    /// `isImportSpecifierUnused` 가 specifier 마다 `references` 전체를 선형 스캔(O(N²))하지
    /// 않도록, **value-use 가 있는 symbol_id 집합**을 1회 구축해 캐시한다(대형 fan-out 만).
    /// `value_used_symbols_built_for` = 집합을 구축한 `references` slice(ptr+len) — 현재
    /// transformer 는 모듈마다 fresh 생성이라 intra-module 1회 구축이지만, references 가
    /// 바뀌면(다른 slice) ptr/len 불일치로 자동 재구축(stale 방지). self.allocator 소유,
    /// deinitExceptAst 에서 해제.
    value_used_symbols: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// emitDecoratorMetadata: type names its `design:paramtypes` reads as
    /// values, collected once before import elision (#5587).
    decorator_metadata_type_names: ?std.StringHashMapUnmanaged(void) = null,
    value_used_symbols_built_for: ?[]const @import("../semantic/symbol.zig").Reference = null,

    /// Full semantic을 건너뛰는 standalone transpile 경로에서 named import elision만
    /// 판단하기 위한 lightweight binding facts.
    binding_lite: ?*const BindingLite = null,

    /// ES 다운레벨링 임시 변수 카운터.
    /// `foo() ?? bar` → `(_a = foo()) != null ? _a : bar`에서 _a, _b, _c, ... 생성에 사용.
    temp_var_counter: u32 = 0,
    /// 카운터를 되감아 같은 이름을 재사용해도 각 temp의 생성 위치는 고유하다.
    /// hoist는 이름을 다시 만들지 않고 이 위치를 가져와야 한다.
    temp_span_by_counter: std.AutoHashMapUnmanaged(u32, Span) = .empty,
    temp_producer_id_by_counter: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    temp_symbols_by_producer_id: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Exact allocator producer attached to each emitted hoisted binding.
    /// Read clones can retain this handle even before the binding gets a SymbolId.
    hoisted_temp_producer_by_binding: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    next_temp_producer_id: u64 = 1,
    /// Producer-owned exact identities for temp slots whose output scope is
    /// known when the temp is created.
    temp_symbol_ids_by_counter: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Callback-local producer bindings keyed by the temp allocator slot that
    /// created them. Hoisting carries this NodeIndex forward without scanning
    /// deferred references for a matching name span.
    callback_temp_bindings_by_counter: std.AutoHashMapUnmanaged(u32, NodeIndex) = .empty,
    /// #4598: `es2022_tla.lowerProgram` 이 만든 async IIFE **statement** 의 인덱스.
    /// emitter 가 `__esm` factory 본문에서 이 문장을 `return <expr>;` 로 방출해
    /// `init_X()` 가 **초기화 완료 promise** 를 돌려주게 한다(소비자가 기다릴 대상).
    /// 구조적 추측(마지막 문장이 IIFE 인가) 대신 생성자가 직접 알려 주는 채널이다.
    tla_iife_stmt: ?ast_mod.NodeIndex = null,

    /// ES2022 static block: `this` → 클래스 이름 치환을 위한 컨텍스트.
    /// static block body를 visit하는 동안만 설정된다.
    /// null이면 치환 비활성, 값이 있으면 해당 Span의 이름으로 this를 치환.
    static_block_class_name: ?Span = null,

    /// static block 안에서 일반 함수(non-arrow) 깊이 추적.
    /// 0이면 static block 최상위 (this 치환 대상), >0이면 중첩 함수 안 (치환 안 함).
    /// arrow function은 this를 상속하므로 depth를 올리지 않는다.
    this_depth: u32 = 0,

    /// ES2015 arrow function this/arguments 캡처.
    /// arrow_this_depth > 0이면 현재 다운레벨링 중인 arrow function body 안에 있으므로
    /// this → _this, arguments → _arguments로 치환한다.
    /// 일반 함수 진입 시 0으로 리셋 (자체 this/arguments 바인딩).
    arrow_this_depth: u32 = 0,
    /// `with` body 안을 방문 중인지 추적한다. Arrow downleveling that needs
    /// lexical capture aliases must preserve its syntax because a WithEnvironmentRecord
    /// can intercept any generated identifier at runtime.
    with_statement_depth: u32 = 0,

    /// ES2015 new.target: 현재 함수의 종류 (new.target 변환에 사용).
    /// constructor: this.constructor, method: void 0,
    /// function_named: this instanceof Fn ? this.constructor : void 0
    new_target_ctx: NewTargetCtx = .none,
    /// Exact `_newTarget` handle shared by an explicit derived constructor's
    /// generated declaration and every lowered `super()` reference.
    active_derived_constructor_new_target: ?DerivedConstructorNewTarget = null,
    /// Exact `_super` parameter created for the active ES5 class IIFE.
    /// Generated reads inherit this binding directly instead of being found
    /// later by walking the completed wrapper and matching its text.
    active_class_super_parameter: ?ClassSuperParameter = null,

    /// ES2015 class extends: 현재 클래스의 super class 이름 Span.
    /// class body 방문 중 설정되어, super() → Parent.call(this),
    /// super.method() → Parent.prototype.method.call(this) 변환에 사용.
    current_super_class: ?Span = null,
    current_super_class_old_idx: NodeIndex = .none,
    /// Staticness of the nearest source method body. Kept separately from
    /// `current_super_is_static`, which requests lowering for operations such
    /// as extracted callbacks and static field initializers.
    current_method_is_static: bool = false,
    /// 현재 super member 접근이 static class element 안에서 발생하는지 여부.
    /// static method/field/block 에서는 super base가 Parent.prototype이 아니라 Parent constructor다.
    current_super_is_static: bool = false,
    /// static field/block 처럼 `this` 표현식이 사라지는 위치에서 super receiver로 사용할 class 이름.
    current_super_static_receiver: ?Span = null,
    /// 지금 낮추는 클래스의 이름 바인딩 노드. 클래스 이름은 여러 낮추기 함수에 span 으로만
    /// 전달되므로, 그 span 으로 클래스를 가리킬 때(`makeCurrentClassRef`) 심볼을 여기서 얻는다
    /// (#4760). 클래스 진입 때 저장·복원한다.
    current_class_name_node: NodeIndex = .none,
    /// Class lowering keeps the outer declaration and immutable class self
    /// binding distinct. Generated reads select the self binding only where
    /// its exact SymbolId is visible.
    current_class_self_symbol_id: ?u32 = null,
    /// #3680: private method 가 standalone function (`_name_fn`) 으로 추출돼 class body
    /// 밖에서 정의되는 동안 true. 추출된 함수는 `super` 키워드가 SyntaxError 이므로
    /// `super.x` / `super.method()` / `super.y = v` 등 super property 접근을
    /// `__superGet(Parent.prototype, "x", this)` 형태로 강제 lowering 해야 한다.
    /// nested class body 진입 시 (visitClass) false 로 reset (inner class lexical
    /// context 는 super 키워드가 valid).
    current_super_in_extracted_fn: bool = false,

    /// 본문이 **다른 함수 안으로 옮겨지는 중**인지. async/generator 다운레벨은 body 를
    /// `__async(function*(){…})` / `__generator(this, function(_state){…})` 의 안쪽
    /// 함수로 옮기는데, 그러면 `arguments` 가 **그 안쪽 함수의 것**을 가리킨다.
    /// (`this` 는 `.call(this)`/첫 인자로 따로 전달되고, `super` 는
    /// `current_super_in_extracted_fn` 이 담당 — 세 바인딩이 같은 연산에서 깨진다.)
    /// 이 플래그가 켜져 있으면 `arguments` 를 `_arguments` 로 바꾸고, 바깥 wrapper 가
    /// `var _arguments = arguments` 를 선언한다. 낮추기가 중첩돼도(es5 의 async
    /// generator → 안쪽 function* 가 다시 __generator 로) **가장 바깥에서 한 번**
    /// 치환되므로 안쪽 층은 평범한 식별자만 본다.
    in_extracted_fn_body: bool = false,
    /// 방문 중인 루프 본문이 뒤에서 생성 `_loop` 함수로 이동할 수 있는 깊이.
    /// 본문 안에서 만든 바인딩은 이동 후 스코프가 확정되기 전까지 등록하지 않는다.
    pending_loop_extraction_depth: u32 = 0,
    /// 지금 상태 기계가 시작될 때의 `pending_loop_extraction_depth`. 이보다 깊으면 이 상태 기계
    /// 안의 루프 본문이 함수로 빠지는 중이라, 임시 변수의 주인은 상태 기계가 아니라 그 함수다.
    state_machine_loop_extraction_base: u32 = 0,
    /// The class whose heritage expression is being visited, and the scope that
    /// evaluates it.
    class_heritage_evaluation: ?struct { class_scope: ScopeId, evaluation_scope: ScopeId } = null,

    /// 지금 visit 중인 변수 선언이 `const` 인가 (#4723). `const X = class {…}` 의 익명 클래스를
    /// 낮출 때 이름 추론(`X.name === "X"`)을 지키려고 선언 이름을 클래스에 붙이는 데 쓴다.
    in_const_declaration: bool = false,
    /// V7: object literal 안에서 visit 중인지 (nested 가능). visitMethodDefinition 이
    /// 이 flag 를 보고 method body 의 super context 를 reset 한다 — object literal method
    /// 의 super 는 home object [[Prototype]] 기준이라 outer class super 와 무관.
    /// property VALUE 위치는 enclosing class 의 super 를 그대로 사용해야 하므로
    /// object_expression dispatch 가 아닌 method_definition 진입 시에만 reset.
    in_object_literal_depth: u32 = 0,
    /// 객체 리터럴 메서드의 `super` 기준(home object)을 담는다 (#4729).
    /// producer object NodeIndex와 출력 이름 Span을 함께 보존하며, Span은 참조를 묶는 key로 쓰지 않는다.
    /// null 이 아니면 `needsSuperLowering` 도 참이다. 클래스 진입 시 비운다.
    current_super_home_object: ?ObjectSuperHomeIdentity = null,
    /// 방문 중인 객체 리터럴들이 home 임시 변수를 배정한 메서드 목록 (#4729).
    /// 키는 method_definition 의 extra 인덱스 — 메서드 방문 함수가 `Node` 만 받기 때문.
    object_super_homes: std.ArrayList(ObjectSuperHome) = .empty,
    /// object-super home producer가 만든 실제 참조 노드. producer object NodeIndex로 묶고
    /// final AST에서 이름 문자열이나 Span으로 다시 찾지 않는다.
    object_super_home_references: std.ArrayList(ObjectSuperHomeReference) = .empty,
    /// `_obj`, `_obj2`, … — arrow 파라미터로 쓰는 home 이름 카운터 (#4729).
    object_home_counter: u32 = 0,
    /// `_stack`/`_error`/`_hasError` 이름 접미사 카운터 — using 낮추기마다 고유 (#4730).
    using_counter: u32 = 0,
    /// `for (using x of …)` 헤더 임시 변수 `_using` 번호 — 함수 안에서 고유하게 (#4760).
    using_head_counter: u32 = 0,
    /// for-of 풀이의 step 변수 이름(`_step`, `_step2`, …) 카운터 — 모듈 전체에서 고유 (#4746).
    forof_step_counter: u32 = 0,
    /// 상태 기계 for-in 풀이의 `_keys`/`_idx` 이름 접미사 카운터 — 모듈 전체에서 고유 (#4746).
    forin_counter: u32 = 0,
    /// V8 정밀 fix: `class D extends getBase()` 같은 non-identifier extends 의 super
    /// lowering 시 `getBase().prototype.foo.call(this)` 형태로 inline 하면 super-prop
    /// access 마다 extends 표현식 (getBase()) 이 재평가됨 (spec 위반 — class declaration
    /// 시점에 1회만 평가되어야). 또한 hoisted `var _<n> = getBase()` 도 bundler
    /// tree-shaker reachability graph 와 충돌. 해결: current_super_class 를 class 자체의
    /// 이름으로 set 하고 이 flag 를 true 로 set → buildSuperBaseRef 가 instance 의 경우
    /// `Object.getPrototypeOf(D.prototype)`, static 의 경우 `Object.getPrototypeOf(D)`
    /// 형태로 emit. D 의 prototype chain 은 class declaration 시 고정되므로 1회 평가 보장
    /// + bundler 도 D identifier 의 reference 추적이 자연스러움.
    current_super_via_proto_chain: bool = false,
    /// Producer-owned identity for the generated prototype-chain alias. The
    /// name span remains only for emitting the identifier text.
    current_super_proto_chain_symbol_id: ?SymbolId = null,
    /// 클래스 멤버의 계산된 키(`[super.k]`)가 볼 **바깥** super 문맥 (#4735). 키는 클래스 정의
    /// 시점에 바깥 함수에서 평가되므로 `super` 도 바깥 home 을 가리킨다. 그런데 키는 클래스가
    /// 자기 super 문맥을 세운 뒤에 방문되므로, 클래스 진입 때 키 노드(와 그 안쪽 식)에 바깥
    /// 문맥을 기록해 두고 `visitNode` 가 그 노드를 방문하는 동안만 되돌린다.
    class_key_super_contexts: std.AutoHashMapUnmanaged(u32, SuperContext) = .empty,

    /// `--drop-labels` 대상이지만 지우지 않고 `if (false)` 로 감싸 둔 문장.
    unreachable_statement: NodeIndex = .none,

    /// ES2015 generator: labeled break/continue를 위한 label 스택.
    /// labeled_statement 진입 시 push, 퇴장 시 pop.
    generator_label_stack: std.ArrayList(GeneratorLabelEntry) = .empty,
    /// 지금 visit 중인 위치에서 **보이는** 라벨 스택 (#4722). `null` 은 경계 — 함수 진입이나
    /// `_loop` 클로저로 추출될 루프 본문. 추출된 루프의 호출부 검사가 바깥 라벨 신호를
    /// 되살릴 때, 라벨이 경계 없이 보이면 `continue L;` 로 바로 점프하고 경계 너머면
    /// `return "continue|L"` 로 한 단계 위 클로저에 전달한다.
    label_scope: std.ArrayList(?[]const u8) = .empty,

    /// ES2015 generator: for loop의 update label (labeled continue 대상).
    /// collectForOperations에서 update nop 추가 직전에 설정.
    generator_loop_continue_label: ?u32 = null,

    /// ES2015 generator state-machine temps hoisted into the wrapper.
    generator_temp_var_spans: std.ArrayList(token_mod.Span) = .empty,
    /// Producer identities aligned with generator_temp_var_spans.
    generator_temp_producer_identities: std.ArrayListUnmanaged(GeneratorTempProducerIdentity) = .empty,
    /// Exact generated `_state` reference nodes awaiting their callback binding.
    /// Each state machine records its starting offset, so nested lowering cannot
    /// consume an enclosing machine's references.
    generator_state_refs: std.ArrayList(NodeIndex) = .empty,
    /// Resolved `_state` spelling shared by one state machine's refs and callback
    /// parameter. Nested state machines save and restore the enclosing handle.
    generator_state_name_span: ?token_mod.Span = null,
    /// Exact source owner scope that will contain the generated state callback.
    /// Nested state-machine frames save and restore this alongside its name span.
    generator_state_output_scope: ScopeId = .none,
    /// Exact for-await generated references whose scopes move into an ES5
    /// generator callback. Capture identity and read/write intent at creation.
    generator_state_semantic_refs: std.ArrayListUnmanaged(struct {
        node: NodeIndex,
        symbol_id: u32,
        scope: ScopeId,
        flags: ReferenceFlags,
    }) = .empty,
    /// A method lowered through a synthetic function retains its original owner.
    synthetic_function_source_owner: NodeIndex = .none,
    synthetic_function_node: NodeIndex = .none,
    /// Exact synthetic generator `_loop` owners whose callback parent cannot
    /// be finalized until the generator loop body/parameter migration.
    deferred_generator_loop_owners: std.AutoHashMapUnmanaged(u32, DeferredGeneratorLoopOwner) = .empty,
    /// Exact parser owner of an extracted loop or async generator body.
    /// The inner generator consumes this entry when lowering its state machine.
    generator_source_owners: std.AutoHashMapUnmanaged(u32, @import("../semantic/generator_environment_transfer.zig").Source) = .empty,
    /// Exact source-to-generated parameter identities for extracted generator
    /// loops, keyed by their generated function ScopeId until state binding.
    deferred_generator_loop_migrations: std.AutoHashMapUnmanaged(u32, DeferredGeneratorLoopMigration) = .empty,
    /// Runtime helper references emitted inside those generator loops. Their
    /// lexical owner is only known after the generated function is attached.
    deferred_generator_helper_refs: std.AutoHashMapUnmanaged(u32, NodeIndex) = .empty,
    /// ES2015 class private fields: "#name" → "_name" 매핑.
    /// class body 방문 중 설정되어, this.#x → _x.get(this), this.#x = v → _x.set(this, v) 변환에 사용.
    current_private_fields: []const PrivateFieldMapping = &.{},

    /// ES2022 class private methods: "#name" → WeakSet + standalone function 매핑.
    /// class body 방문 중 설정되어, this.#method() → _method_fn.call(this) 변환에 사용.
    current_private_methods: []const PrivateMethodMapping = &.{},

    /// The private names of the classes around the current one, outermost first.
    enclosing_private_scopes: std.ArrayListUnmanaged(PrivateScope) = .empty,

    /// The name and self binding of those classes, for reads of an outer static private name.
    enclosing_class_names: std.ArrayListUnmanaged(ClassName) = .empty,

    /// 현재 함수 스코프에서 arrow body가 this를 사용하여 var _this = this 삽입이 필요한지.
    needs_this_var: bool = false,

    /// 현재 함수 스코프에서 arrow body가 arguments를 사용하여 var _arguments = arguments 삽입이 필요한지.
    needs_arguments_var: bool = false,

    /// ES2015 class constructor에서 super() 호출 후 this → _this 별칭이 필요한지.
    /// __callSuper가 Reflect.construct를 사용하면 새 객체를 반환하므로,
    /// super() 이후의 this 참조를 _this로 교체해야 한다.
    super_call_this_alias: bool = false,
    /// Source position in a derived constructor from which `super()` has certainly returned, 0
    /// for the value of a field. Only read together with `super_call_this_alias`.
    this_ready_after: ?u32 = null,
    /// The one `super()` of the constructor that needs no check, see `onlySuperCall`.
    only_super_call: NodeIndex = .none,
    /// Exact assignment nodes and creator frame/scope/target roles emitted
    /// for source `super()` calls. Initializer placement consumes these typed
    /// handles instead of rediscovering `_this` or helper spellings.
    generated_super_call_assignments: std.AutoHashMapUnmanaged(u32, GeneratedSuperCall) = .empty,

    /// for-in/for-of/for-await-of 헤더의 left(variable_declaration)를 방문 중인지.
    /// true면 let/const → var 다운레벨 시 `= void 0` init 주입을 생략.
    /// 헤더에선 루프가 매 반복 바인딩에 쓰므로 TDZ 흉내가 불필요하고,
    /// `var k = void 0` 를 hoist해 `k = void 0; for(var k in ...)` 로 뽑아내면
    /// strict mode에서 `var k` 선언 전 접근으로 ReferenceError (#1386).
    in_for_in_of_header: bool = false,

    /// 플러그인별 runtime state. 각 plugin은 자기 sub-struct만 접근.
    /// 상세 규칙은 `plugin_state.zig` 참조.
    plugins: PluginState = .{},

    /// 런타임 헬퍼 사용 추적.
    /// 각 변환이 헬퍼를 사용하면 해당 비트를 설정한다.
    /// 번들러 emitter가 이 비트맵을 읽어 필요한 헬퍼만 출력에 주입한다.
    runtime_helpers: RuntimeHelpers = .{},
    /// A real pinned class-descriptor callsite requires this standalone helper.
    class_define_property_used: bool = false,
    class_methods_used: bool = false,
    native_setter_used: bool = false,
    spread_props_used: bool = false,
    spread_values_used: bool = false,
    spread_intrinsics_isolated: bool = false,
    suspension_invoke_used: bool = false,

    /// ES2025 inline modifier 다운레벨(#4210) 중, 못 내려 출력에 보존된 modifier
    /// 그룹을 만났는가. transform 후 transpile/prepass 가 이 값으로 loud 진단을
    /// 띄운다 (source-scan 보다 정확 — 실제 fold bail 을 반영).
    used_unsupported_modifier: bool = false,

    /// Exponentiation could not be lowered safely because a dynamic root scope
    /// also declares Math; the original operator is preserved and a target warning
    /// is emitted by transpile/bundler callers.
    used_unsupported_exponentiation: bool = false,

    /// A lexical-capturing arrow or its method container was kept intact inside
    /// a dynamic `with` scope because aliases/home-object syntax could be unsafe.
    used_unsupported_arrow_dynamic_scope: bool = false,
    /// A computed accessor retained in its actual with environment.
    used_unsupported_object_accessor_with: bool = false,
    used_unsupported_object_accessor_eval: bool = false,

    /// A lexical-capturing arrow was kept intact because a non-literal direct
    /// eval argument can observe any generated capture alias.
    used_unsupported_arrow_dynamic_eval: bool = false,
    /// strict 코드의 직접 eval 이 낮춘 함수에서 바깥 함수의 `arguments` 를 읽을 수 없게 됐는지.
    used_unsupported_lowered_eval_arguments: bool = false,
    used_unsupported_lowered_eval_new_target: bool = false,
    /// 매개변수 오류를 거부로 바꾸려고 async 함수 자리에 놓은 함수들. 값은 원래 화살표였는지.
    async_parameter_wrappers: std.AutoHashMapUnmanaged(u32, bool) = .empty,
    used_unsupported_static_initializer_dynamic_scope: bool = false,
    unsupported_generator_native_lexical: ?@import("generator_native_lexical.zig").Finding = null,
    /// Real source private span in an intentionally retained dynamic capture.
    unsupported_arrow_private_scope_span: ?Span = null,
    unsupported_loop_dynamic_scope_span: ?Span = null,
    unsupported_class_heritage_eval_span: ?Span = null,

    /// 런타임 헬퍼를 ES5 문법으로 출력 (arrow, rest params 제거).
    /// unsupported.arrow일 때 자동 설정.
    runtime_es5_compat: bool = false,

    /// ES2015 tagged template: 호이스팅할 _templateObject 캐싱 함수 목록.
    /// 모듈 root 방문 완료 시 program body 맨 앞에 삽입.
    tagged_template_fns: std.ArrayList(NodeIndex) = .empty,

    /// ES2015 tagged template: _templateObject 카운터 (1부터: _templateObject2, _templateObject3, ...).
    tagged_template_counter: u32 = 0,

    /// ES2015 block scoping: _loop 함수명 카운터 (_loop, _loop2, ...)
    loop_counter: u32 = 0,
    /// _awaitIterator, _awaitStep, _awaitValue
    await_loop_counters: [3]u32 = @splat(0),
    control_flow_ret_counter: u32 = 0,

    /// 블록 스코핑 등이 보관하는 이름 중 `string_table` 에 있던
    /// 것의 복사본 저장소(`stableName`). `string_table` 은 `addString` 때 재할당되어 옮겨지므로
    /// 그 안을 가리키는 조각을 들고 있으면 해제된 메모리를 읽게 된다.
    name_arena: ?std.heap.ArenaAllocator = null,

    /// block rename suffix 카운터.
    block_rename_counter: u32 = 0,

    /// JSX lowering: 사용된 import 추적 (automatic 모드에서 import문 생성용)
    jsx_import_info: jsx_lowering_mod.JsxImportInfo = .{},

    /// 소스의 줄 오프셋 테이블 (Scanner에서 전달). jsxDEV source info 계산용.
    line_offsets: []const u32 = &.{},

    /// 후행 노드 버퍼 (함수 뒤에 프로퍼티 할당문 삽입용).
    /// pending_nodes가 자식 앞에 삽입되는 것과 대칭: trailing_nodes는 자식 뒤에 삽입.
    /// visitExtraList가 각 자식 방문 후 이 버퍼를 드레인하여 리스트에 삽입한다.
    trailing_nodes: std.ArrayList(NodeIndex) = .empty,

    /// TS const enum: 선언 시 멤버 값을 미리 평가하여 보관.
    /// 후속 visitMemberExpression에서 `E.A` 형태 참조를 literal로 인라인.
    const_enums: std.ArrayList(ConstEnumDecl) = .empty,
    /// 런타임 enum 의 상수 멤버 값 — 병합된 뒤 선언·계산식 뒤 자동 증가 멤버용 (#5601).
    enum_values: std.ArrayList(ConstEnumDecl) = .empty,
    enum_outer_storage_bindings: std.AutoHashMapUnmanaged(u32, NodeIndex) = .empty,
    enum_outer_source_ids: std.AutoHashMapUnmanaged(u32, NodeIndex) = .empty,
    enum_outer_exported_ids: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// namespace 안에서 수집한 const enum 의 경로(`N.E`, `O.I.E`) — namespace 밖에서
    /// `N.E.A` 로 읽는 멤버를 인라인한다. 선언은 지워지므로 인라인하지 않으면 정의가 없다 (#5600).
    namespaced_const_enums: std.ArrayList(NamespacedConstEnum) = .empty,
    /// 방문 중인 namespace 이름 스택(바깥 → 안쪽)과 최상위 namespace 바인딩의 SymbolId.
    namespace_path: std.ArrayList([]const u8) = .empty,
    namespace_root_symbol_id: ?u32 = null,
    /// Decorated classes being visited whose bodies read their own name.
    decorated_class_aliases: std.ArrayList(@import("decorated_class_alias.zig").Alias) = .empty,

    /// `const re = /.../;` 형태로 선언된 regex literal 추적.
    /// key=symbol_id, value=pattern 텍스트 (`/`/flags 제외 owned slice).
    /// `String.replace(re, "$<name>...")` 같은 호출에서 named group 매핑 lookup 에 사용 (#1473).
    /// const 바인딩만 추적 (let/var 는 재할당 가능).
    regex_var_map: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,

    pub const GeneratorLabelEntry = state_mod.GeneratorLabelEntry;
    pub const NewTargetCtx = state_mod.NewTargetCtx;
    pub const ConstEnumValue = state_mod.ConstEnumValue;
    pub const ConstEnumMember = state_mod.ConstEnumMember;
    pub const ConstEnumDecl = state_mod.ConstEnumDecl;
    pub const NamespacedConstEnum = state_mod.NamespacedConstEnum;
    pub const PrivateFieldMapping = state_mod.PrivateFieldMapping;
    pub const PrivateMethodMapping = state_mod.PrivateMethodMapping;
    pub const AstOwnership = state_mod.AstOwnership;

    // RefreshRegistration / RefreshSignature 타입 정의는 plugin_state.zig로 이사.
    // 외부 모듈 (refresh.zig 등)에서 `Transformer.RefreshRegistration`로 접근 가능하도록 alias 제공.
    pub const RefreshRegistration = plugin_state.RefreshRegistration;
    pub const RefreshSignature = plugin_state.RefreshSignature;
    /// Exact producer handle for one object literal's lowered `super` home.
    /// The spelling span remains output data, never a registry key.
    pub const ObjectSuperHomeIdentity = struct { producer_node: NodeIndex, span: Span };
    pub const ObjectSuperHome = struct { method_extra: u32, identity: ObjectSuperHomeIdentity };
    pub const ObjectSuperHomeReference = struct { producer_node: NodeIndex, node: NodeIndex };

    pub fn currentPendingTempRefKey(self: *Transformer, name_span: Span) PendingTempRefKey {
        const producer_scope = self.generator_state_machine_scope;
        return PendingTempRefKey.fromSpan(name_span, producer_scope);
    }

    /// super 참조가 Parent.prototype.* / Parent.* 호출 형태로 lowering 되어야 하는지 판정.
    /// - `unsupported.class`: ES2015 미만 타겟이라 class 자체가 lowering 됨
    /// - `current_super_is_static`: target 이 class 를 지원해도 static field init/static block 은
    ///   IIFE/`Class.foo = …` 로 들어내져 super 가 더 이상 lexical 로 의미를 가지지 않음
    /// - `current_super_in_extracted_fn`: ES2022 private method 가 standalone fn 으로
    ///   추출돼 class body 밖에서 정의되는 동안 (#3680) — super 키워드 자체가 invalid
    ///
    /// V2/V5 fix: 기존 `current_super_class != null` 후행 가드 제거. non-derived class 의
    /// extracted method/static field init 도 super lowering 이 필요하며 (super 는 spec 상
    /// home object [[Prototype]] = Object.prototype 또는 Function.prototype 으로 valid),
    /// 이 경우 buildSuperBaseRef 가 fallback 으로 적절한 base 를 생성한다. derived class 가
    /// 아닌데 위 3 flag 도 모두 false 면 (즉 평범한 native class method) 어차피 false 반환 ⇒
    /// 가드 제거가 일반 native class method 의 raw super 를 건드릴 위험 없음.
    pub inline fn needsSuperLowering(self: *const Transformer) bool {
        return @import("retained_field_arrow.zig").activeSuper(self) or self.isClassLowered() or self.current_super_is_static or self.current_super_in_extracted_fn or
            self.current_super_home_object != null;
    }

    pub inline fn isClassLowered(self: *const Transformer) bool {
        return self.options.unsupported.class or self.active_lowered_class != null;
    }

    pub inline fn effectivePrivateLoweringPlan(self: *const Transformer) @import("compat.zig").UnsupportedFeatures.PrivateLoweringPlan {
        if (self.active_lowered_class != null) return .{ .methods = true, .fields = true };
        return self.options.unsupported.privateLoweringPlan();
    }

    pub const PrivateScope = struct { fields: []const PrivateFieldMapping, methods: []const PrivateMethodMapping };
    pub const ClassName = struct { node: NodeIndex, self_symbol: ?u32 };

    /// Swap in the name of a class that is about to be lowered, and remember the
    /// one around it until `leaveClassName`.
    pub fn enterClassName(self: *Transformer, name: ClassName) Error!void {
        try self.enclosing_class_names.append(self.allocator, .{
            .node = self.current_class_name_node,
            .self_symbol = self.current_class_self_symbol_id,
        });
        self.current_class_name_node = name.node;
        self.current_class_self_symbol_id = name.self_symbol;
    }

    pub fn leaveClassName(self: *Transformer) void {
        const outer = self.enclosing_class_names.pop().?;
        self.current_class_name_node = outer.node;
        self.current_class_self_symbol_id = outer.self_symbol;
    }

    /// A class body also sees the private names of the classes around it, unless
    /// it declares the same name.
    pub fn enterPrivateScope(self: *Transformer, scope: PrivateScope) Error!void {
        try self.enclosing_private_scopes.append(self.allocator, .{
            .fields = self.current_private_fields,
            .methods = self.current_private_methods,
        });
        self.current_private_fields = scope.fields;
        self.current_private_methods = scope.methods;
    }

    pub fn leavePrivateScope(self: *Transformer) void {
        const outer = self.enclosing_private_scopes.pop().?;
        self.current_private_fields = outer.fields;
        self.current_private_methods = outer.methods;
    }

    /// 0 is the current class; larger numbers go outward.
    pub fn privateScope(self: *const Transformer, outward: usize) ?PrivateScope {
        if (outward == 0) return .{ .fields = self.current_private_fields, .methods = self.current_private_methods };
        const enclosing = self.enclosing_private_scopes.items;
        return if (outward <= enclosing.len) enclosing[enclosing.len - outward] else null;
    }

    /// The innermost class that declares `name`.
    pub fn privateScopeDeclaring(self: *const Transformer, name: []const u8) ?PrivateScope {
        const same = @import("es_helpers.zig").privateNamesEqual;
        var outward: usize = 0;
        while (self.privateScope(outward)) |scope| : (outward += 1) {
            for (scope.fields) |field| if (same(field.original_name, name)) return scope;
            for (scope.methods) |method| if (same(method.original_name, name)) return scope;
        }
        return null;
    }

    /// 현재 scope 의 private field 가 `WeakMap.get/set` lowering 대상인지 판정.
    /// 공통 private lowering 계획이 활성이고 현재 class 에 추출한
    /// private field/method mapping 이 있을 때 true.
    pub inline fn hasActivePrivateFieldLowering(self: *const Transformer) bool {
        return self.effectivePrivateLoweringPlan().fields and
            (self.current_private_fields.len > 0 or self.current_private_methods.len > 0);
    }

    // Construction/teardown — transformer/lifecycle.zig로 위임
    const lifecycle_mod = @import("transformer/lifecycle.zig");
    pub const init = lifecycle_mod.init;
    pub const initBorrow = lifecycle_mod.initBorrow;
    pub const initFromOwnedAst = lifecycle_mod.initFromOwnedAst;
    pub const deinit = lifecycle_mod.deinit;
    pub const deinitExceptAst = lifecycle_mod.deinitExceptAst;
    pub const initSymbolIds = lifecycle_mod.initSymbolIds;
    pub const initSymbolIdsOwned = lifecycle_mod.initSymbolIdsOwned;
    pub const markRuntimeHelperRef = lifecycle_mod.markRuntimeHelperRef;
    pub const ownedHelperRefNodes = lifecycle_mod.ownedHelperRefNodes;
    pub const ownedExplicitGlobalRefNodes = lifecycle_mod.ownedExplicitGlobalRefNodes;

    // ================================================================
    // 공개 API
    // ================================================================

    /// 변환을 실행한다. 원본 AST의 마지막 노드(program)부터 시작.
    ///
    /// 반환값: 새 AST에서의 루트 NodeIndex.
    /// 변환된 AST는 self.ast에 저장된다.
    const driver_mod = @import("transformer/driver.zig");
    pub const transform = driver_mod.transform;
    pub const prependParameterInitializersToBody = driver_mod.prependParameterInitializers;

    // ================================================================
    // 핵심 visitor — switch 기반 (D042)
    // ================================================================

    /// 노드 하나를 방문하여 새 AST에 복사/변환/스킵한다.
    ///
    /// 반환값:
    ///   - 변환된 노드의 새 인덱스
    ///   - .none이면 이 노드를 삭제(스킵)한다는 뜻
    /// 에러 타입. ArrayList의 append/ensureCapacity가 반환하는 에러.
    /// 재귀 함수에서 Zig가 에러 셋을 추론할 수 없으므로 명시적으로 선언.
    pub const Error = @import("failure.zig").Error;

    /// `super` 낮추기가 읽는 문맥 필드 묶음 (#4735). 클래스 진입이 이 필드들을 바꾸므로,
    /// 계산된 키를 바깥 문맥으로 방문할 때 통째로 저장·복원한다. static 문맥의 receiver 는
    /// 바깥 클래스 이름이라 그 이름 바인딩(`current_class_*`)도, static 블록 안 `this` 치환
    /// 깊이(`this_depth`)도 함께 담는다.
    pub const SuperContext = struct {
        class: ?Span,
        class_old_idx: NodeIndex,
        method_is_static: bool,
        is_static: bool,
        static_receiver: ?Span,
        in_extracted_fn: bool,
        home_object: ?ObjectSuperHomeIdentity,
        via_proto_chain: bool,
        proto_chain_symbol_id: ?SymbolId,
        this_alias: bool,
        class_super_parameter: ?ClassSuperParameter,
        class_name_node: NodeIndex,
        class_self_symbol_id: ?u32,
        this_depth: u32,
        lowered_class: ?LoweredClassOwner = null,

        /// 아무 super 문맥도 없는 상태(최상위). 이 안의 클래스 키에는 `super` 가 올 수 없다.
        pub fn isEmpty(ctx: SuperContext) bool {
            return ctx.class == null and !ctx.method_is_static and !ctx.is_static and ctx.static_receiver == null and
                !ctx.in_extracted_fn and ctx.home_object == null and !ctx.via_proto_chain and
                ctx.proto_chain_symbol_id == null and !ctx.this_alias and
                ctx.class_super_parameter == null;
        }
    };

    pub fn saveSuperContext(self: *const Transformer) SuperContext {
        return .{
            .class = self.current_super_class,
            .class_old_idx = self.current_super_class_old_idx,
            .method_is_static = self.current_method_is_static,
            .is_static = self.current_super_is_static,
            .static_receiver = self.current_super_static_receiver,
            .in_extracted_fn = self.current_super_in_extracted_fn,
            .home_object = self.current_super_home_object,
            .via_proto_chain = self.current_super_via_proto_chain,
            .proto_chain_symbol_id = self.current_super_proto_chain_symbol_id,
            .this_alias = self.super_call_this_alias,
            .class_super_parameter = self.active_class_super_parameter,
            .class_name_node = self.current_class_name_node,
            .class_self_symbol_id = self.current_class_self_symbol_id,
            .this_depth = self.this_depth,
            .lowered_class = self.active_lowered_class,
        };
    }

    pub fn restoreSuperContext(self: *Transformer, ctx: SuperContext) void {
        self.current_super_class = ctx.class;
        self.current_super_class_old_idx = ctx.class_old_idx;
        self.current_method_is_static = ctx.method_is_static;
        self.current_super_is_static = ctx.is_static;
        self.current_super_static_receiver = ctx.static_receiver;
        self.current_super_in_extracted_fn = ctx.in_extracted_fn;
        self.current_super_home_object = ctx.home_object;
        self.current_super_via_proto_chain = ctx.via_proto_chain;
        self.current_super_proto_chain_symbol_id = ctx.proto_chain_symbol_id;
        self.super_call_this_alias = ctx.this_alias;
        self.active_class_super_parameter = ctx.class_super_parameter;
        self.current_class_name_node = ctx.class_name_node;
        self.current_class_self_symbol_id = ctx.class_self_symbol_id;
        self.this_depth = ctx.this_depth;
        self.active_lowered_class = ctx.lowered_class;
    }

    pub fn visitNode(self: *Transformer, idx: NodeIndex) Error!NodeIndex {
        if (idx.isNone()) return .none;
        errdefer @import("failure.zig").locate(self, idx);
        // A function that cannot return the error left it here.
        if (self.failure != null) return error.LoweringFailed;
        if (self.finished_nodes.count() != 0 and self.finished_nodes.contains(@backingInt(idx))) return idx;
        if (self.class_key_super_contexts.count() != 0) {
            if (self.class_key_super_contexts.get(@backingInt(idx))) |outer| {
                const inner = self.saveSuperContext();
                self.restoreSuperContext(outer);
                defer self.restoreSuperContext(inner);
                return self.visitNodeWithSuperContext(idx);
            }
        }
        return self.visitNodeWithSuperContext(idx);
    }

    fn visitNodeWithSuperContext(self: *Transformer, idx: NodeIndex) Error!NodeIndex {
        if (self.unsupported_generator_native_lexical != null) return idx;
        const input_raw = @backingInt(idx);
        if (self.generated_class_copy_depth > 0 and input_raw < self.parser_node_count and
            !self.scope_owner_removed.contains(input_raw))
        {
            if (self.outputOwnedScope(idx)) |source_scope| {
                const source_scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
                if (source_scope.toIndex() >= source_scopes.len)
                    return giveUp(self, "copied worklet class owner has an invalid source scope", .{});
                const source_info = source_scopes[source_scope.toIndex()];
                const copied_owner = try self.ast.addNode(self.ast.getNode(idx));
                const copied_scope = try self.addGeneratedScope(self.current_scope, copied_owner, source_info.kind);
                if (self.semantic_editor) |*editor| {
                    editor.scopes.items[copied_scope.toIndex()].is_strict = source_info.is_strict;
                    editor.scopes.items[copied_scope.toIndex()].subtree_has_direct_eval = source_info.subtree_has_direct_eval;
                    editor.scopes.items[copied_scope.toIndex()].subtree_has_with = source_info.subtree_has_with;
                }
                return self.visitNode(copied_owner);
            }
        }
        const saved_scope = self.current_scope;
        const raw_idx = input_raw;
        const enters_generated_class_copy = self.generated_class_without_source_anchor.contains(raw_idx);
        if (enters_generated_class_copy) self.generated_class_copy_depth += 1;
        defer if (enters_generated_class_copy) {
            std.debug.assert(self.generated_class_copy_depth > 0);
            self.generated_class_copy_depth -= 1;
        };
        const tag = self.ast.getNode(idx).tag;
        const owner_scope = if (ownsNoScope(tag) or self.scope_owner_removed.contains(raw_idx)) null else self.outputOwnedScope(idx);
        if (std.debug.runtime_safety and ownsNoScope(tag)) std.debug.assert(self.outputOwnedScope(idx) == null);
        if (owner_scope) |scope_id| self.current_scope = scope_id;
        defer self.current_scope = saved_scope;
        const new_idx = try self.visitNodeInner(idx);
        if (tag == .program) {
            try @import("class_initializer_publication.zig").publish(self, new_idx);
            try @import("native_constructor_timing.zig").projectCoordinates(self, new_idx);
            try @import("native_arguments.zig").publish(self, new_idx);
        }
        if (owner_scope != null) try self.remapCopiedScopeOwner(idx, new_idx);
        if (tag == .program)
            try @import("worklet_class_clone.zig").publish(self, new_idx);
        // A later visit may copy a generated capture declaration while
        // building an outer async/generator state machine. Pass 2 must see
        // the same parameter-capture role on the final statement identity.
        if (!new_idx.isNone() and self.parameter_capture_statements.contains(@backingInt(idx)))
            try self.parameter_capture_statements.put(self.allocator, @backingInt(new_idx), {});
        if (self.wrapper_class_self_nodes.count() != 0 and new_idx != idx and !new_idx.isNone()) if (self.wrapper_class_self_nodes.get(idx)) |source| {
            const birth = self.wrapper_class_self_bindings.getPtr(source).?;
            if (birth.wrapper == idx) birth.wrapper = new_idx;
            if (birth.declaration == idx) birth.declaration = new_idx;
            try self.wrapper_class_self_nodes.put(self.allocator, new_idx, source);
        };
        // symbol_id 전파: 원본 node_idx → 새 node_idx
        try self.propagateSymbolId(idx, new_idx);
        // The naming call evaluates in the enclosing scope, not in the
        // function/class whose value has just been lowered.
        self.current_scope = saved_scope;
        const final_result = try @import("parameter_environment.zig").preserveInferredName(self, idx, new_idx);
        @import("virtual_helper_provider_certificate.zig").recordVisit(self, idx, final_result) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return giveUp(self, "provider visit lost its exact source/result domain", .{}),
        };
        try @import("native_noop_graph.zig").record(self, idx, final_result);
        try @import("sideeffect_entry_graph.zig").recordVisit(self, idx, final_result);
        return final_result;
    }

    /// Most nodes are of a kind that has no scope, and each question about an owner looks into
    /// three maps. A kind that is not listed here is only slower.
    fn ownsNoScope(tag: Node.Tag) bool {
        return switch (tag) {
            .identifier_reference,
            .binding_identifier,
            .private_identifier,
            .assignment_target_identifier,
            .this_expression,
            .boolean_literal,
            .null_literal,
            .numeric_literal,
            .string_literal,
            .bigint_literal,
            .regexp_literal,
            .template_literal,
            .template_element,
            .array_expression,
            .object_expression,
            .object_property,
            .unary_expression,
            .update_expression,
            .binary_expression,
            .logical_expression,
            .static_member_expression,
            .computed_member_expression,
            .call_expression,
            .new_expression,
            .conditional_expression,
            .assignment_expression,
            .sequence_expression,
            .spread_element,
            .parenthesized_expression,
            .expression_statement,
            .if_statement,
            .return_statement,
            .throw_statement,
            .break_statement,
            .continue_statement,
            .variable_declaration,
            .variable_declarator,
            => true,
            else => false,
        };
    }

    const node_dispatch_mod = @import("transformer/node_dispatch.zig");
    pub const needsDestructuringAssignmentLowering = node_dispatch_mod.needsDestructuringAssignmentLowering;
    const visitNodeInner = node_dispatch_mod.visitNodeInner;

    // ================================================================
    // Node/symbol/extra helpers — transformer/node_helpers.zig로 위임
    // ================================================================
    const node_helpers = @import("transformer/node_helpers.zig");
    pub const copyNodeDirect = node_helpers.copyNodeDirect;
    pub const keepsNode = node_helpers.keepsNode;
    pub const tryRenameIdentifierLike = node_helpers.tryRenameIdentifierLike;
    pub const getClassNameSpan = node_helpers.getClassNameSpan;
    pub const propagateSymbolId = node_helpers.propagateSymbolId;
    pub const copySymbolId = node_helpers.copySymbolId;
    pub const makeIdentifierRefWithSymbol = node_helpers.makeIdentifierRefWithSymbol;
    pub const makeCurrentClassSuperRef = node_helpers.makeCurrentClassSuperRef;
    pub const makeUserRefNamed = node_helpers.makeUserRefNamed;
    pub const makeUserRefNamedAtScope = node_helpers.makeUserRefNamedAtScope;
    pub const makeUserBinding = node_helpers.makeUserBinding;
    pub const makeIdentifierRefWithSymbolAt = node_helpers.makeIdentifierRefWithSymbolAt;
    pub const patternPutValue = @import("lexical_tdz.zig").patternPutValue;
    pub const moduleBindingInitialized = @import("module_lexical_initialization.zig").initializedValue;
    pub const patternInitializer = @import("lexical_tdz.zig").headerInitializerForBinding;
    pub const recordIterationDeclaration = @import("lexical_tdz.zig").recordIterationDeclaration;
    pub const iterationDeclarationNeedsInitialization = @import("lexical_tdz.zig").iterationDeclarationNeedsInitialization;
    pub const iterationSourceNeedsInitialization = @import("lexical_tdz.zig").iterationSourceNeedsInitialization;
    pub const iterationInitialization = @import("lexical_tdz.zig").iterationInitialization;
    pub const makeRootScopeRef = node_helpers.makeRootScopeRef;
    pub const makeLexicalScopeRef = node_helpers.makeLexicalScopeRef;
    pub const makeLexicalScopeRefAtScope = node_helpers.makeLexicalScopeRefAtScope;
    pub const lexicalSymbolIdAtScope = node_helpers.lexicalSymbolIdAtScope;
    pub fn markExplicitGlobalReference(self: *Transformer, node: NodeIndex) !void {
        if (self.synthetic_idents == null and !self.record_explicit_global_references) return;
        try self.explicit_global_reference_nodes.put(self.allocator, @backingInt(node), {});
    }
    pub const makeCurrentClassRef = node_helpers.makeCurrentClassRef;
    pub const makeCurrentClassRefAtScope = node_helpers.makeCurrentClassRefAtScope;
    pub const renamedNameOf = node_helpers.renamedNameOf;
    pub const tableRenameOf = node_helpers.tableRenameOf;
    pub const buildBlockRenameMap = node_helpers.buildBlockRenameMap;
    pub const attachRootScopeSymbolByName = node_helpers.attachRootScopeSymbolByName;
    pub const visitUnaryNode = node_helpers.visitUnaryNode;
    pub const visitBinaryNode = node_helpers.visitBinaryNode;
    pub const visitUnaryExtra = node_helpers.visitUnaryExtra;
    pub const visitMemberExpression = node_helpers.visitMemberExpression;
    pub const visitTernaryNode = node_helpers.visitTernaryNode;
    pub const getSymbolIdAt = node_helpers.getSymbolIdAt;
    pub const declareSyntheticVar = @import("transformer/semantic_edit.zig").declareSyntheticVar;
    pub const SyntheticBinding = @import("transformer/semantic_edit.zig").SyntheticBinding;
    pub const createSyntheticTempBinding = @import("transformer/semantic_edit.zig").createSyntheticTempBinding;
    pub const createSyntheticTempBindingWithIdentity = @import("transformer/semantic_edit.zig").createSyntheticTempBindingWithIdentity;
    pub const bindClassSelfStorage = @import("transformer/semantic_edit.zig").bindClassSelfStorage;
    pub const cloneGeneratedClassSelfReference = @import("transformer/semantic_edit.zig").cloneGeneratedClassSelfReference;
    pub const programScope = @import("transformer/semantic_edit.zig").programScope;
    pub const markOpaqueDefineScopeChain = @import("transformer/semantic_edit.zig").markOpaqueDefineScopeChain;
    pub const markInjectedDirectEvalScopeChain = @import("transformer/semantic_edit.zig").markInjectedDirectEvalScopeChain;
    pub const addInjectedFunctionScope = @import("transformer/semantic_edit.zig").addInjectedFunctionScope;
    pub const nearestVarScope = @import("transformer/semantic_edit.zig").nearestVarScope;
    pub const syntheticTempOutputScopeIsDeferred = @import("transformer/semantic_edit.zig").syntheticTempOutputScopeIsDeferred;
    pub const tempOutputScopeIsDeferredIgnoringStateMachine = @import("transformer/semantic_edit.zig").tempOutputScopeIsDeferredIgnoringStateMachine;
    pub const objectSuperTempOutputScopeIsDeferred = @import("transformer/semantic_edit.zig").objectSuperTempOutputScopeIsDeferred;
    pub const loweredParameterEnvironmentOutputScope = @import("transformer/semantic_edit.zig").loweredParameterEnvironmentOutputScope;
    pub const lookupSyntheticTempSymbol = @import("transformer/semantic_edit.zig").lookupSyntheticTempSymbol;
    pub const reserveSyntheticTempSymbolForProducerInScope = @import("transformer/semantic_edit.zig").reserveSyntheticTempSymbolForProducerInScope;
    pub const forgetSyntheticTempSymbolLookup = @import("transformer/semantic_edit.zig").forgetSyntheticTempSymbolLookup;
    pub const addGeneratedFunctionScope = @import("transformer/semantic_edit.zig").addGeneratedFunctionScope;
    pub const addGeneratedCatchScope = @import("transformer/semantic_edit.zig").addGeneratedCatchScope;
    pub const reserveGeneratedFunctionScope = @import("transformer/semantic_edit.zig").reserveGeneratedFunctionScope;
    pub const semanticEditor = @import("transformer/semantic_edit.zig").editorFor;
    pub const reserveGeneratedNameScope = @import("transformer/semantic_edit.zig").reserveGeneratedNameScope;
    pub const bindReservedFunctionOwner = @import("transformer/semantic_edit.zig").bindReservedFunctionOwner;
    pub const reparentGeneratedScope = @import("transformer/semantic_edit.zig").reparentGeneratedScope;
    pub const outputScopeParent = @import("transformer/semantic_edit.zig").outputScopeParent;
    pub const reparentMovedStaticInitializerScopes = @import("transformer/semantic_edit.zig").reparentMovedStaticInitializerScopes;
    pub const outputOwnedScope = @import("transformer/semantic_edit.zig").outputOwnedScope;
    pub const functionListInsertionScope = @import("transformer/semantic_edit.zig").functionListInsertionScope;
    pub const remapCopiedScopeOwner = @import("transformer/semantic_edit.zig").remapCopiedScopeOwner;
    pub const removeInPlaceScopeOwner = @import("transformer/semantic_edit.zig").removeInPlaceScopeOwner;
    pub const originalFunctionScope = @import("transformer/semantic_edit.zig").originalFunctionScope;
    pub const stateMachineOwnerScope = @import("transformer/semantic_edit.zig").stateMachineOwnerScope;
    pub const bindGeneratedState = @import("transformer/semantic_edit.zig").bindGeneratedState;
    pub const migrateGeneratorLoopBody = @import("transformer/semantic_edit.zig").migrateGeneratorLoopBody;
    pub const registerGeneratedFunctionScopes = @import("transformer/semantic_edit.zig").registerGeneratedFunctionScopes;
    pub const bindOutputScopesAndReferences = @import("transformer/semantic_edit.zig").bindOutputScopesAndReferences;
    pub const completeGeneratedStateSymbols = @import("transformer/semantic_edit.zig").completeGeneratedStateSymbols;
    pub const bindGeneratedFunctionTemps = @import("transformer/semantic_edit.zig").bindGeneratedFunctionTemps;
    pub const moveGeneratedFunctionBodyBindings = @import("transformer/semantic_edit.zig").moveGeneratedFunctionBodyBindings;
    pub const trackGeneratorStateReference = @import("transformer/semantic_edit.zig").trackGeneratorStateReference;
    pub const addGeneratedScope = @import("transformer/semantic_edit.zig").addGeneratedScope;
    pub const relocateRuntimeHelperRef = @import("transformer/semantic_edit.zig").relocateRuntimeHelperRef;
    pub const trackRuntimeHelperRefWithId = @import("transformer/semantic_edit.zig").trackRuntimeHelperRefWithId;
    pub const declareSyntheticInScope = @import("transformer/semantic_edit.zig").declareSyntheticInScope;
    pub const prepareLexicalTDZStorage = @import("transformer/semantic_edit.zig").prepareLexicalTDZStorage;
    pub const bindSyntheticVarRedeclaration = @import("transformer/semantic_edit.zig").bindSyntheticVarRedeclaration;
    pub const declareSyntheticTempInScope = @import("transformer/semantic_edit.zig").declareSyntheticTempInScope;
    pub const reserveSyntheticTempSymbolInScope = @import("transformer/semantic_edit.zig").reserveSyntheticTempSymbolInScope;
    pub const reserveSyntheticTempIdentityForReference = @import("transformer/semantic_edit.zig").reserveSyntheticTempIdentityForReference;
    pub const trackCapturedTempReference = @import("transformer/semantic_edit.zig").trackCapturedTempReference;
    pub const trackDeferredTempProducerReference = @import("transformer/semantic_edit.zig").trackDeferredTempProducerReference;
    pub const pendingTempProducerIdForReference = @import("transformer/semantic_edit.zig").pendingTempProducerIdForReference;
    pub const registerHoistedTempProducerBinding = @import("transformer/semantic_edit.zig").registerHoistedTempProducerBinding;
    pub const hoistedTempProducerIdForBinding = @import("transformer/semantic_edit.zig").hoistedTempProducerIdForBinding;
    pub const tempProducerIdForSymbolId = @import("transformer/semantic_edit.zig").tempProducerIdForSymbolId;
    pub const recordTempProducerSymbolId = @import("transformer/semantic_edit.zig").recordTempProducerSymbolId;
    pub const bindPendingTempProducerReferencesInScope = @import("transformer/semantic_edit.zig").bindPendingTempProducerReferencesInScope;
    pub const SyntheticTempReferenceIdentity = @import("transformer/semantic_edit.zig").SyntheticTempReferenceIdentity;
    pub const recordPendingExactSymbolRef = @import("transformer/semantic_edit.zig").recordPendingExactSymbolRef;
    pub const registerGeneratedWrapperTemp = @import("transformer/semantic_edit.zig").registerGeneratedWrapperTemp;
    pub const trackLexicalCaptureRef = @import("transformer/semantic_edit.zig").trackLexicalCaptureRef;
    pub const trackLexicalCaptureRefWithFlags = @import("transformer/semantic_edit.zig").trackLexicalCaptureRefWithFlags;
    pub const bindLexicalCapture = @import("transformer/semantic_edit.zig").bindLexicalCapture;
    pub const bindLexicalCaptureWithSyntheticKind = @import("transformer/semantic_edit.zig").bindLexicalCaptureWithSyntheticKind;
    pub const bindLexicalCaptureToExistingSymbol = @import("transformer/semantic_edit.zig").bindLexicalCaptureToExistingSymbol;
    pub const hasLexicalCapture = @import("transformer/semantic_edit.zig").hasLexicalCapture;
    pub const hasLexicalCaptureSince = @import("transformer/semantic_edit.zig").hasLexicalCaptureSince;
    pub const shouldCaptureArguments = @import("transformer/semantic_edit.zig").shouldCaptureArguments;
    pub const makeNativeArgumentsRef = @import("transformer/semantic_edit.zig").makeNativeArgumentsRef;
    pub const makeLoweredArityArgumentsRef = @import("transformer/semantic_edit.zig").makeLoweredArityArgumentsRef;
    pub const makeCapturedArgumentsInit = @import("transformer/semantic_edit.zig").makeCapturedArgumentsInit;
    pub const makeSyntheticRefForSymbol = @import("transformer/semantic_edit.zig").makeSyntheticRefForSymbol;
    pub const addSyntheticRefInScope = @import("transformer/semantic_edit.zig").addSyntheticRefInScope;
    pub const removeSemanticReference = @import("transformer/semantic_edit.zig").removeSemanticReference;
    pub const trackRuntimeHelperRef = @import("transformer/semantic_edit.zig").trackRuntimeHelperRef;
    pub const ensureStandaloneRuntimeHelperPreambleSymbol = @import("transformer/semantic_edit.zig").ensureStandaloneRuntimeHelperPreambleSymbol;
    pub const trackRuntimeHelperImportRef = @import("transformer/semantic_edit.zig").trackRuntimeHelperImportRef;
    pub const trackJsxRuntimeImportRef = @import("transformer/semantic_edit.zig").trackJsxRuntimeImportRef;
    pub const bindRuntimeHelperImport = @import("transformer/semantic_edit.zig").bindRuntimeHelperImport;
    pub const declareRuntimeHelperImportId = @import("transformer/semantic_edit.zig").declareRuntimeHelperImportId;
    pub const bindRuntimeHelperImportById = @import("transformer/semantic_edit.zig").bindRuntimeHelperImportById;
    pub const trackHoistedTempRef = @import("transformer/semantic_edit.zig").trackHoistedTempRef;
    pub const trackHoistedTempRefInScope = @import("transformer/semantic_edit.zig").trackHoistedTempRefInScope;
    pub const trackHoistedTempRefByProducerIdInScope = @import("transformer/semantic_edit.zig").trackHoistedTempRefByProducerIdInScope;
    pub const trackGeneratedCallbackTempReference = @import("transformer/semantic_edit.zig").trackGeneratedCallbackTempReference;
    pub const registerGeneratedCallbackTempBinding = @import("transformer/semantic_edit.zig").registerGeneratedCallbackTempBinding;
    pub const trackSyntheticTempReference = @import("transformer/semantic_edit.zig").trackSyntheticTempReference;
    pub const trackSyntheticTempReferenceInScope = @import("transformer/semantic_edit.zig").trackSyntheticTempReferenceInScope;
    pub const trackKnownSyntheticTempReferenceInScope = @import("transformer/semantic_edit.zig").trackKnownSyntheticTempReferenceInScope;
    pub const trackKnownSyntheticTempReferenceByIdInScope = @import("transformer/semantic_edit.zig").trackKnownSyntheticTempReferenceByIdInScope;
    pub const trackPendingTempProducerReferenceInScope = @import("transformer/semantic_edit.zig").trackPendingTempProducerReferenceInScope;
    pub const replaceUserReference = @import("transformer/semantic_edit.zig").replaceUserReference;
    pub const trackUserReadFromBinding = @import("transformer/semantic_edit.zig").trackUserReadFromBinding;
    pub const trackExactOutputRead = @import("transformer/semantic_edit.zig").trackExactOutputRead;
    pub const trackExactOutputReference = @import("transformer/semantic_edit.zig").trackExactOutputReference;
    pub const trackExactOutputReferenceInScope = @import("transformer/semantic_edit.zig").trackExactOutputReferenceInScope;
    pub const trackDeferredGeneratorForInBodyReference = @import("transformer/semantic_edit.zig").trackDeferredGeneratorForInBodyReference;
    pub const retargetDeferredGeneratorForInBodyReferences = @import("transformer/semantic_edit.zig").retargetDeferredGeneratorForInBodyReferences;
    pub const bindDeferredGeneratorForInBodyReferences = @import("transformer/semantic_edit.zig").bindDeferredGeneratorForInBodyReferences;
    pub const moveBindingToOutputScope = @import("transformer/semantic_edit.zig").moveBindingToOutputScope;
    pub const moveSymbolToOutputScope = @import("transformer/semantic_edit.zig").moveSymbolToOutputScope;
    pub const setGeneratedSymbolId = @import("transformer/semantic_edit.zig").setGeneratedSymbolId;
    pub const rebindOutputBinding = @import("transformer/semantic_edit.zig").rebindOutputBinding;
    pub const splitOutputBindingAsVar = @import("transformer/semantic_edit.zig").splitOutputBindingAsVar;
    pub const relocateOutputSymbolAs = @import("transformer/semantic_edit.zig").relocateOutputSymbolAs;
    pub const ensureAnnexBVariableStorage = @import("transformer/semantic_edit.zig").ensureAnnexBVariableStorage;
    pub const rebindOutputReference = @import("transformer/semantic_edit.zig").rebindOutputReference;
    pub const sourceWriteUseScope = @import("transformer/semantic_edit.zig").sourceWriteUseScope;
    pub const relocateNodeScopeProvenance = @import("transformer/semantic_edit.zig").relocateNodeScopeProvenance;
    pub const recordCopiedRead = @import("transformer/semantic_edit.zig").recordCopiedRead;
    pub const reparentGeneratedBodyScopes = @import("transformer/semantic_edit.zig").reparentGeneratedBodyScopes;
    pub const ensureSymbolDeclaration = @import("transformer/semantic_edit.zig").ensureSymbolDeclaration;
    pub const materializeDefaultExportFacade = @import("transformer/semantic_edit.zig").materializeDefaultExportFacade;
    pub const reanchorRenamedSourceBinding = @import("transformer/semantic_edit.zig").reanchorRenamedSourceBinding;
    pub const ensureSymbolDeclarationAtNode = @import("transformer/semantic_edit.zig").ensureSymbolDeclarationAtNode;
    pub const bindHoistedTemp = @import("transformer/semantic_edit.zig").bindHoistedTemp;
    pub const bindHoistedTempWithProducerSymbol = @import("transformer/semantic_edit.zig").bindHoistedTempWithProducerSymbol;
    pub const bindHoistedTempWithProducerIdentity = @import("transformer/semantic_edit.zig").bindHoistedTempWithProducerIdentity;
    pub const bindSyntheticTempInScope = @import("transformer/semantic_edit.zig").bindSyntheticTempInScope;
    pub const bindSyntheticTempWithProducerIdentityInScope = @import("transformer/semantic_edit.zig").bindSyntheticTempWithProducerIdentityInScope;
    pub const trackNullishIdentifierCopies = @import("transformer/semantic_edit.zig").trackNullishIdentifierCopies;
    pub const replaceUserReferenceWithCopy = @import("transformer/semantic_edit.zig").replaceUserReferenceWithCopy;
    pub const duplicateUserReference = @import("transformer/semantic_edit.zig").duplicateUserReference;
    pub const splitCompoundAssignmentIdentifierReference = @import("transformer/semantic_edit.zig").splitCompoundAssignmentIdentifierReference;
    pub const splitLogicalAssignmentIdentifierReferences = @import("transformer/semantic_edit.zig").splitLogicalAssignmentIdentifierReferences;
    pub const trackUserArgumentFromBinding = @import("transformer/semantic_edit.zig").trackUserArgumentFromBinding;
    pub const trackUserWriteFromBinding = @import("transformer/semantic_edit.zig").trackUserWriteFromBinding;
    pub const declareSyntheticCatch = @import("transformer/semantic_edit.zig").declareSyntheticCatch;
    pub const addSyntheticRef = @import("transformer/semantic_edit.zig").addSyntheticRef;
    pub const finishSemanticEdit = @import("transformer/semantic_edit.zig").finishSemanticEdit;
    pub const finishSemanticEditWithProgramAllocator = @import("transformer/semantic_edit.zig").finishSemanticEditWithProgramAllocator;
    pub const readNodeIdx = node_helpers.readNodeIdx;
    pub const readU32 = node_helpers.readU32;
    pub const addExtraNode = node_helpers.addExtraNode;

    pub const visitTaggedTemplate = tagged_template_mod.visitTaggedTemplate;

    // ================================================================
    // Control-flow visitors — transformer/control_flow.zig로 위임
    // ================================================================
    const control_flow_mod = @import("transformer/control_flow.zig");
    pub const visitIfStatement = control_flow_mod.visitIfStatement;
    pub const visitBinaryStatementBody = control_flow_mod.visitBinaryStatementBody;
    pub const visitWithStatement = control_flow_mod.visitWithStatement;
    pub const visitForInOfTernary = control_flow_mod.visitForInOfTernary;
    pub const tryLowerForInOfWriteTarget = control_flow_mod.tryLowerForInOfWriteTarget;
    pub const maybeLowerForInOfDestructuring = control_flow_mod.maybeLowerForInOfDestructuring;
    pub const visitForStatement = control_flow_mod.visitForStatement;
    pub const visitSwitchStatement = control_flow_mod.visitSwitchStatement;
    pub const visitSwitchCase = control_flow_mod.visitSwitchCase;

    // ================================================================
    // List traversal / block-scope helpers — transformer/lists.zig로 위임
    // ================================================================
    const lists_mod = @import("transformer/lists.zig");
    pub const visitListNode = lists_mod.visitListNode;
    pub const visitExtraList = lists_mod.visitExtraList;
    pub const stableName = lists_mod.stableName;
    pub const decodedName = lists_mod.decodedName;
    pub const buildUniqueName = lists_mod.buildUniqueName;
    pub const buildUniqueNameAvoidingDynamicEval = lists_mod.buildUniqueNameAvoidingDynamicEval;
    pub const buildVarDecl = lists_mod.buildVarDecl;
    pub const hoistTempVars = lists_mod.hoistTempVars;
    pub const hoistTempVarsInOriginalFunction = lists_mod.hoistTempVarsInOriginalFunction;
    pub const hoistArrowBodyTemps = lists_mod.hoistArrowBodyTemps;
    pub const hoistParameterTempsAndRestore = lists_mod.hoistParameterTempsAndRestore;
    pub const hoistOwnParameterTempsAndRestore = lists_mod.hoistOwnParameterTempsAndRestore;
    pub const hoistTempVarsSkippingSpans = lists_mod.hoistTempVarsSkippingSpans;
    pub const hoistStateMachineTempsAndRestore = lists_mod.hoistStateMachineTempsAndRestore;
    pub const hoistTempVarsRecording = lists_mod.hoistTempVarsRecording;

    // ================================================================
    // Flow syntax 변환 — transformer/flow.zig로 위임
    // ================================================================
    pub const visitFlowComponentWrapper = flow_mod.visitFlowComponentWrapper;

    // ================================================================
    // TS expression 변환 — 타입 부분 제거, 값만 보존
    // ================================================================

    const type_expression_mod = @import("transformer/type_expression.zig");
    pub const visitTsExpression = type_expression_mod.visitTsExpression;

    // ================================================================
    // Extra 기반 노드 변환
    // ================================================================

    // ================================================================
    // --drop 헬퍼
    // ================================================================

    pub const shouldDropNode = drop_mod.shouldDropNode;
    pub const isConsoleCall = drop_mod.isConsoleCall;

    // ================================================================
    // define 글로벌 치환
    // ================================================================

    const function_visit_mod = @import("transformer/functions.zig");
    pub const visitBodyWorkletAware = function_visit_mod.visitBodyWorkletAware;
    pub const visitWithRefreshSuppressed = function_visit_mod.visitWithRefreshSuppressed;

    pub const tryDefineReplace = define_mod.tryDefineReplace;

    // ================================================================
    // TS / Flow enum 변환 — transformer/enum.zig로 위임
    // ================================================================
    const enum_mod = @import("transformer/enum.zig");
    pub const visitFlowEnumDeclaration = enum_mod.visitFlowEnumDeclaration;
    pub const visitEnumDeclaration = enum_mod.visitEnumDeclaration;
    pub const tryInlineConstEnumMember = enum_mod.tryInlineConstEnumMember;

    // ================================================================
    // TS namespace 변환
    // ================================================================
    pub const visitImportEqualsDeclaration = namespace_mod.visitImportEqualsDeclaration;
    pub const visitExportAssignment = namespace_mod.visitExportAssignment;
    pub const visitNamespaceDeclaration = namespace_mod.visitNamespaceDeclaration;
    pub const namespaceExportAccess = namespace_mod.namespaceExportAccess;

    // ================================================================
    // JSX 노드 변환
    // ================================================================

    const jsx_visit_mod = @import("transformer/jsx.zig");
    pub const visitJSXElement = jsx_visit_mod.visitJSXElement;
    pub const visitJSXOpeningElement = jsx_visit_mod.visitJSXOpeningElement;

    // ================================================================
    // Extra 기반 노드 변환
    // ================================================================

    // ================================================================
    // Declaration/function visitors — transformer/declarations.zig로 위임
    // ================================================================
    const declarations_mod = @import("transformer/declarations.zig");
    pub const visitVariableDeclaration = declarations_mod.visitVariableDeclaration;
    pub const visitVariableDeclarator = declarations_mod.visitVariableDeclarator;
    pub const visitFunction = declarations_mod.visitFunction;
    pub const lowerNewTarget = declarations_mod.lowerNewTarget;
    pub const ParamPropertyResult = declarations_mod.ParamPropertyResult;
    pub const visitParamsCollectProperties = declarations_mod.visitParamsCollectProperties;
    pub const buildParameterPropertyStatements = declarations_mod.buildParameterPropertyStatements;
    pub const insertParameterPropertyAssignmentsAfterSuper = declarations_mod.insertParameterPropertyAssignmentsAfterSuper;
    pub const insertParameterPropertyAssignments = declarations_mod.insertParameterPropertyAssignments;
    pub const insertStatementsAfterSuper = declarations_mod.insertStatementsAfterSuper;
    pub const insertLoweredSuperInitializers = @import("transformer/declarations.zig").insertLoweredSuperInitializers;
    pub const prependStatementsToBody = declarations_mod.prependStatementsToBody;
    pub const appendStatementsToBody = declarations_mod.appendStatementsToBody;

    pub const visitArrowFunction = function_visit_mod.visitArrowFunction;

    // ================================================================
    // Class + Decorator — transformer/class_decorator.zig로 위임
    // ================================================================
    const class_deco = @import("transformer/class_decorator.zig");

    /// Stage 3 decorator lowering이 필요한 class면 실행해 결과 NodeIndex 반환, 아니면 null.
    /// `unsupported.class` 분기보다 먼저 호출해 ES5 target에서 decorator silent drop을 방지한다.
    pub fn tryTransformStage3(self: *Transformer, source_idx: NodeIndex, node: Node) Error!?NodeIndex {
        if (self.options.experimental_decorators) return null;
        const e = node.data.extra;
        const class_deco_len = self.readU32(e, ast_mod.ClassExtra.deco_len);
        const has_member_decos = self.hasAnyMemberDecorators(e);
        if (class_deco_len == 0 and !has_member_decos) return null;
        return try self.transformStage3Decorators(source_idx, node);
    }

    pub const visitClass = class_deco.visitClass;
    pub const visitClassWithAssignSemantics = class_deco.visitClassWithAssignSemantics;
    pub const hoistLegacyDecoratorComputedMethodKeys = class_deco.hoistLegacyDecoratorComputedMethodKeys;
    pub const lowerClassWithPrehoistedKeys = class_deco.lowerClassWithPrehoistedKeys;
    pub const buildStaticFieldAssignment = class_deco.buildStaticFieldAssignment;
    pub const classifyClassMember = class_deco.classifyClassMember;
    pub const classifyPropertyDefinition = class_deco.classifyPropertyDefinition;
    pub const classifyMethodDefinition = class_deco.classifyMethodDefinition;
    pub const applyFieldAssignments = class_deco.applyFieldAssignments;
    pub const bindSuperSpreadArgs = class_deco.bindSuperSpreadArgs;
    pub const ClassMemberContext = class_deco.ClassMemberContext;
    pub const FieldAssignment = class_deco.FieldAssignment;
    pub const MemberDecoratorInfo = class_deco.MemberDecoratorInfo;
    pub const visitDecoratorExpression = class_deco.visitDecoratorExpression;
    pub const collectMemberDecorators = class_deco.collectMemberDecorators;
    pub const collectParamDecorators = class_deco.collectParamDecorators;
    pub const appendParamDecorators = class_deco.appendParamDecorators;
    pub const buildDecorateParamCall = class_deco.buildDecorateParamCall;
    pub const insertFieldAssignmentsIntoConstructor = class_deco.insertFieldAssignmentsIntoConstructor;
    pub const isSuperCallStatement = class_deco.isSuperCallStatement;
    pub const buildConstructorWithFieldAssignments = class_deco.buildConstructorWithFieldAssignments;
    pub const buildThisAssignment = class_deco.buildThisAssignment;
    pub const transformExperimentalDecorators = class_deco.transformExperimentalDecorators;
    pub const buildDecorateClassMemberCall = class_deco.buildDecorateClassMemberCall;
    pub const buildDecorateClassCall = class_deco.buildDecorateClassCall;
    pub const serializeTypeAnnotation = class_deco.serializeTypeAnnotation;
    pub const buildMetadataCall = class_deco.buildMetadataCall;
    pub const buildParamTypesArray = class_deco.buildParamTypesArray;
    pub const appendMemberMetadata = class_deco.appendMemberMetadata;
    pub const appendClassMetadata = class_deco.appendClassMetadata;
    // Stage 3 (TC39) decorator
    pub const hasAnyMemberDecorators = class_deco.hasAnyMemberDecorators;
    pub const transformStage3Decorators = class_deco.transformStage3Decorators;
    pub const memberKeyToStringLiteral = class_deco.memberKeyToStringLiteral;
    pub const collectStage3Decorators = class_deco.collectStage3Decorators;
    pub const buildEsDecorateCall = class_deco.buildEsDecorateCall;
    pub const buildClassEsDecorateCall = class_deco.buildClassEsDecorateCall;
    pub const buildContextObject = class_deco.buildContextObject;
    pub const buildMetadataDecl = class_deco.buildMetadataDecl;
    pub const buildClassReassign = class_deco.buildClassReassign;
    pub const buildRunInitializersCall = class_deco.buildRunInitializersCall;
    pub const buildRunInitializersCall2 = class_deco.buildRunInitializersCall2;
    pub const buildStage3LetDeclarations = class_deco.buildStage3LetDeclarations;
    pub const makeLet = class_deco.makeLet;
    pub const makeObjProp = class_deco.makeObjProp;
    pub const buildAccessObject = class_deco.buildAccessObject;
    pub const buildFieldInitNames = class_deco.buildFieldInitNames;
    pub const buildMetadataDefineProperty = class_deco.buildMetadataDefineProperty;
    pub const buildGetterMethod = class_deco.buildGetterMethod;
    pub const buildSetterMethod = class_deco.buildSetterMethod;
    pub const buildSetterMethodWithHandles = class_deco.buildSetterMethodWithHandles;
    pub const extractCleanVarName = class_deco.extractCleanVarName;
    pub const appendEsDecorateStmt = class_deco.appendEsDecorateStmt;
    pub const wrapInStringLiteral = class_deco.wrapInStringLiteral;
    pub const extractTypeFromSource = class_deco.extractTypeFromSource;

    const call_visit_mod = @import("transformer/calls.zig");
    pub const visitCallExpression = call_visit_mod.visitCallExpression;

    // ================================================================
    // Regex replacement 변환 — transformer/regex.zig로 위임
    // ================================================================
    const regex_mod = @import("transformer/regex.zig");
    pub const tryRewriteReplaceNamedRefs = regex_mod.tryRewriteReplaceNamedRefs;
    pub const collectConstRegexDeclarators = regex_mod.collectConstRegexDeclarators;

    pub const visitNewExpression = call_visit_mod.visitNewExpression;

    // ================================================================
    // Class/object member visitors — transformer/members.zig로 위임
    // ================================================================
    const members_mod = @import("transformer/members.zig");
    pub const visitMethodDefinition = members_mod.visitMethodDefinition;
    pub const visitPropertyDefinition = members_mod.visitPropertyDefinition;
    pub const visitAccessorProperty = members_mod.visitAccessorProperty;
    pub const visitObjectProperty = members_mod.visitObjectProperty;
    pub const visitAssignmentTargetPropertyIdentifier = members_mod.visitAssignmentTargetPropertyIdentifier;
    pub const visitFormalParameter = members_mod.visitFormalParameter;
    pub const visitParameterNode = members_mod.visitParameterNode;
    pub const visitParameterList = members_mod.visitParameterList;

    // ================================================================
    // Import/export 변환 — transformer/import_export.zig로 위임
    // ================================================================
    const import_export_mod = @import("transformer/import_export.zig");
    pub const visitExportDefaultDeclaration = import_export_mod.visitExportDefaultDeclaration;
    pub const visitImportDeclaration = import_export_mod.visitImportDeclaration;
    pub const shouldElideImportSpecifier = import_export_mod.shouldElideImportSpecifier;
    pub const visitExportAllDeclaration = import_export_mod.visitExportAllDeclaration;
    pub const visitExportNamedDeclaration = import_export_mod.visitExportNamedDeclaration;

    // ================================================================
    // Comptime 헬퍼 — TS 타입 전용 노드 판별 (D042)
    // ================================================================

    pub const isTypeOnlyNode = type_only_mod.isTypeOnlyNode;

    // ================================================================
    // React Fast Refresh — transformer/refresh.zig로 위임
    // ================================================================
    const refresh = @import("transformer/refresh.zig");
    pub const isComponentName = refresh.isComponentName;
    pub const getFunctionName = refresh.getFunctionName;
    pub const refreshEnabled = refresh.refreshEnabled;
    pub const maybeRegisterRefreshComponent = refresh.maybeRegisterRefreshComponent;
    pub const maybeRegisterRefreshComponentByBinding = refresh.maybeRegisterRefreshComponentByBinding;
    pub const makeRefreshHandle = refresh.makeRefreshHandle;
    pub const appendRefreshRegistrations = refresh.appendRefreshRegistrations;
    pub const buildRefreshAssignment = refresh.buildRefreshAssignment;
    pub const buildRefreshVarDeclaration = refresh.buildRefreshVarDeclaration;
    pub const buildRefreshRegCall = refresh.buildRefreshRegCall;
    pub const buildRefreshSigDeclaration = refresh.buildRefreshSigDeclaration;
    pub const buildRefreshSigCall = refresh.buildRefreshSigCall;
    pub const isHookCall = refresh.isHookCall;
    pub const scanHookSignature = refresh.scanHookSignature;
    pub const findHookCallsInNode = refresh.findHookCallsInNode;
    pub const findHookCallsInNodeDepth = refresh.findHookCallsInNodeDepth;
    pub const makeSigHandle = refresh.makeSigHandle;
    pub const maybeRegisterRefreshSignature = refresh.maybeRegisterRefreshSignature;
    pub const insertSigCallAtBodyStart = refresh.insertSigCallAtBodyStart;

    // ================================================================
    // Auto-workletization helpers — transformer/auto_worklet.zig로 위임
    // ================================================================
    const auto_worklet = @import("transformer/auto_worklet.zig");
    pub const matchAutoWorkletCallee = auto_worklet.matchAutoWorkletCallee;
    pub const visitCallArgsWithAutoWorklet = auto_worklet.visitCallArgsWithAutoWorklet;

    // ================================================================
    // Plugin dispatch helper
    // ================================================================

    const plugin_dispatch_mod = @import("transformer/plugins.zig");
    pub const VisitorHookKind = plugin_dispatch_mod.VisitorHookKind;
    pub const dispatchVisitor = plugin_dispatch_mod.dispatchVisitor;
    pub const dispatchFunctionPlugins = plugin_dispatch_mod.dispatchFunctionPlugins;
};
