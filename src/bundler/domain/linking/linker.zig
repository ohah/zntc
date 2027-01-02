//! ZNTC Bundler — Linker
//!
//! 크로스 모듈 심볼 바인딩: 각 import를 대응하는 export에 연결한다.
//! re-export 체인을 따라가서 canonical export를 찾는다.
//!
//! 설계:
//!   - D059: Rolldown식 스코프 호이스팅
//!   - 메타데이터 방식: AST 수정 없이 codegen에서 치환
//!
//! 참고:
//!   - references/rolldown/crates/rolldown/src/stages/link_stage/bind_imports_and_exports.rs
//!   - references/esbuild/internal/linker/linker.go

const std = @import("std");
const spin = @import("../../../util/spin_lock.zig");
const types = @import("../types.zig");
const ModuleIndex = types.ModuleIndex;
const BundlerDiagnostic = types.BundlerDiagnostic;
const Module = @import("../graph/module.zig").Module;
// A TLA producer can materialize the analyzer's default facade under a
// collision-free binding name. Accept only that actual source-owned identity;
// a spelling or a scope-map row alone never selects its SymbolId.
fn materializedDefaultFacadeName(module: *const Module, binding: ExportBinding, raw: u32) ?[]const u8 {
    if (binding.kind != .local or binding.default_export_node != null or binding.has_default_export_facade or
        !std.mem.eql(u8, binding.exported_name, "default")) return null;
    const semantic = module.semantic orelse return null;
    const ast = &(module.ast orelse return null);
    if (raw >= semantic.symbols.items.len or module.exportBindingSemanticIndex(binding) != raw) return null;
    const symbol = semantic.symbols.items[raw];
    if (symbol.synthetic_kind != .default_export or !symbol.decl_flags.is_default_export or !symbol.decl_flags.is_exported or
        symbol.scope_id.isNone() or symbol.origin_scope.isNone() or symbol.scope_id.toIndex() != 0 or symbol.origin_scope.toIndex() != 0 or
        semantic.scope_maps.len == 0 or symbol.synthetic_name.len == 0 or
        !std.mem.eql(u8, binding.local_name, symbol.synthetic_name) or
        semantic.scope_maps[0].get(symbol.synthetic_name) != @as(?usize, raw)) return null;
    const local = binding.local_symbol_node orelse return null;
    if (@backingInt(local) >= semantic.symbol_ids.len or semantic.symbol_ids[@backingInt(local)] != raw or
        @backingInt(local) >= ast.nodes.items.len) return null;
    const leaf = ast.getNode(local);
    if ((leaf.tag != .identifier_reference and leaf.tag != .binding_identifier) or
        !std.mem.eql(u8, ast.getText(leaf.data.string_ref), symbol.synthetic_name)) return null;
    var anchors: usize = 0;
    for (semantic.references) |row| {
        if (@backingInt(row.symbol_id) != raw or !row.flags.declare) continue;
        const node = row.declaration_node_index;
        if (node.isNone() or @backingInt(node) >= ast.nodes.items.len or @backingInt(node) >= semantic.symbol_ids.len or
            semantic.symbol_ids[@backingInt(node)] != raw or row.scope_id != symbol.scope_id) return null;
        const declaration = ast.getNode(node);
        if (declaration.tag != .binding_identifier or !std.mem.eql(u8, ast.getText(declaration.data.string_ref), symbol.synthetic_name)) return null;
        anchors += 1;
    }
    return if (anchors == 1) symbol.synthetic_name else null;
}

const EsmInteropRuntimeHelperSymbolIds = @import("../graph/module.zig").EsmInteropRuntimeHelperSymbolIds;
const WrapperNameError = @import("../graph/module.zig").WrapperNameError;
const ModuleSemanticData = @import("../graph/module.zig").ModuleSemanticData;
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const Scanner = @import("../../../lexer/scanner.zig").Scanner;
const ast_mod = @import("../../../parser/ast.zig");
const ast_walk = @import("../../../parser/ast_walk.zig");
const NodeIndex = ast_mod.NodeIndex;
pub const ImportBinding = @import("../symbol/binding_scanner.zig").ImportBinding;
const ExportBinding = @import("../symbol/binding_scanner.zig").ExportBinding;
const Span = @import("../../../lexer/token.zig").Span;
const Ast = @import("../../../parser/ast.zig").Ast;
const semantic_symbol = @import("../../../semantic/symbol.zig");
const SemanticScope = @import("../../../semantic/scope.zig").Scope;
const SemanticScopeId = @import("../../../semantic/scope.zig").ScopeId;
const bundler_symbol = @import("../symbol/symbol.zig");
const rt = @import("../emission/runtime/runtime_helpers.zig");
const unified_mangler = @import("../../../codegen/unified_mangler.zig");
const profile = @import("../../../profile.zig");
const CompiledModule = @import("../cache/compiled_module.zig").CompiledModule;
const rt_names = @import("../../../runtime_helper_names.zig");
const preamble_writer = @import("preamble_writer.zig");
const namespace_access = @import("namespace_access.zig");
const namespace_path = @import("../symbol/namespace_path.zig");
const shared_namespace = @import("shared_namespace.zig");
const external_reexport = @import("external_reexport.zig");
const module_workers = @import("../graph/module_workers.zig");
pub const PreambleWriter = preamble_writer.PreambleWriter;
pub const cjsImportNeedsToEsmInterop = preamble_writer.cjsImportNeedsToEsmInterop;
pub const LinkingMetadata = @import("metadata_types.zig").LinkingMetadata;
pub const PreservedRenames = bundler_symbol.PreservedRenames;
pub const MangleReportCollector = @import("mangle_report.zig").MangleReportCollector;
pub const MfStaticRemotes = @import("../federation/federation.zig").MfStaticRemotes;

/// namespace 접근 패턴에서 생성되는 변수 prefix.
/// metadata.zig, codegen.zig, emitter.zig에서 공유.
pub const NS_VAR_PREFIX = "__ns_";
const REQUIRE_SHIM_LOCAL_NAME = "createRequire";

/// CJS named import의 expression rename 형태: `require_xxx().prop`.
/// metadata.zig가 이 sentinel 형식으로 rename을 만들고 codegen이 substring 으로
/// 식별하므로 양쪽이 동일한 marker를 참조해야 한다.
pub const EXPR_RENAME_MARKER = "().";

/// (#4510) 비-식별자 멤버명(`import { 'foo-bar' as x }`)의 expression rename 형태:
/// `require_xxx()["foo-bar"]`. 점 접근이 문법 오류라 computed 접근으로 emit 되며,
/// 이 경우 `EXPR_RENAME_MARKER`("().") 가 나타나지 않으므로 별도 marker 가 필요하다.
pub const EXPR_RENAME_MARKER_COMPUTED = "()[";

/// (#4510) CJS 모듈의 **namespace 객체**(`import * as ns from './x.cjs'`)를 cross-chunk 로
/// 주고받을 때 쓰는 export 키. CJS 는 정적 export 가 없어 멤버별 키로는 ns 객체 전체를
/// 표현할 수 없다. binding_scanner 가 namespace 바인딩에 쓰는 `*` 와 같은 값이다.
/// (`import { '*' as x }` 의 멤버명은 따옴표를 포함한 `"'*'"` 라 이 키와 겹치지 않지만,
/// 키 충돌은 값 오염으로 이어지므로 chunk.zig 가 방어적으로 한 번 더 제외한다.)
pub const CJS_NS_EXPORT_NAME = "*";

/// `__ns_N.prop` 형태의 namespace-access rename 인지 판정.
pub inline fn isNamespaceRename(rename: []const u8) bool {
    return std.mem.startsWith(u8, rename, NS_VAR_PREFIX);
}

/// import 선언을 body에서 다시 emit하지 않아도 되는 expression rename인지 판정.
/// CJS named import는 `require_xxx().prop` 직접 참조로 치환되며, 별도 local
/// binding을 만들지 않는다. dev/HMR payload에서 원본 import가 CJS require로
/// 재출력되면 같은 binding을 중복 생성하므로 여기서 skip 대상으로 본다.
pub inline fn isImportExpressionRename(rename: []const u8) bool {
    return isNamespaceRename(rename) or
        std.mem.indexOf(u8, rename, EXPR_RENAME_MARKER) != null or
        std.mem.indexOf(u8, rename, EXPR_RENAME_MARKER_COMPUTED) != null;
}

/// Metro inlineRequires가 eager/non-inline로 유지하는 RN core specifier.
/// 이 specifier들의 named CJS import는 `require_xxx().name` expression으로
/// 치환하지 않고 outer binding var를 만든다. 링커의 collision 수집과 metadata
/// preamble 생성이 같은 기준을 써야 한다.
const METRO_NON_INLINED_REQUIRE_SPECIFIERS = std.StaticStringMap(void).initComptime(.{
    .{ "React", {} },
    .{ "react", {} },
    .{ "react/jsx-dev-runtime", {} },
    .{ "react/jsx-runtime", {} },
    .{ "react-compiler-runtime", {} },
    .{ "react-native", {} },
});

pub inline fn isMetroNonInlinedRequireSpecifier(specifier: []const u8) bool {
    return METRO_NON_INLINED_REQUIRE_SPECIFIERS.has(specifier);
}

/// A chunk keeps its top-level symbol masks through local-name emission.
/// One stable arena owns the directory and the masks. ModuleMangleInput
/// borrows them, so moving the collected input must not move the allocator.
const ModuleScopeMasks = struct {
    arena: std.heap.ArenaAllocator,
    items: []std.DynamicBitSet,

    fn init(allocator: std.mem.Allocator, count: usize) !*ModuleScopeMasks {
        const masks = try allocator.create(ModuleScopeMasks);
        errdefer allocator.destroy(masks);
        masks.arena = std.heap.ArenaAllocator.init(allocator);
        errdefer masks.arena.deinit();
        masks.items = try masks.arena.allocator().alloc(std.DynamicBitSet, count);
        return masks;
    }

    fn deinit(self: *ModuleScopeMasks) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// The collected input owns its masks until the linker takes them.
pub const UnifiedCollect = struct {
    top_level_candidates: []@import("../../../codegen/unified_mangler.zig").TopLevelCandidate,
    modules: []@import("../../../codegen/unified_mangler.zig").ModuleMangleInput,
    scopes: ?*ModuleScopeMasks,
    /// Phase A 의 base54 부여 시 회피해야 할 이름 (#2971): entry export name,
    /// import binding local name 등.
    /// string 자체는 module source 가 소유 — slice 만 owned.
    reserved_names: [][]const u8,
    /// `modules[i].cross_module_imports` 의 backing slice 들. modules 가 borrowed
    /// 라 별도 list 로 보관해 deinit 시 free.
    import_refs: std.ArrayList(unified_mangler.ImportRef),
    class_name_slices: [][]const @import("../../../codegen/scope_names.zig").ClassName,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *UnifiedCollect) void {
        self.allocator.free(self.top_level_candidates);
        self.allocator.free(self.modules);
        self.allocator.free(self.reserved_names);
        self.import_refs.deinit(self.allocator);
        for (self.class_name_slices) |s| self.allocator.free(s);
        self.allocator.free(self.class_name_slices);
        if (self.scopes) |masks| masks.deinit();
    }

    fn takeScopes(self: *UnifiedCollect) *ModuleScopeMasks {
        const masks = self.scopes.?;
        self.scopes = null;
        return masks;
    }
};

pub const SymbolRef = @import("../analysis/analysis_links.zig").SymbolRef;

/// 해석된 import 바인딩. linker가 codegen에 전달.
pub const ResolvedBinding = struct {
    /// importer 모듈에서 사용하는 로컬 이름
    local_name: []const u8,
    /// 로컬 바인딩의 소스 위치 (rename 키)
    local_span: Span,
    /// 최종적으로 가리키는 export (re-export 체인 해결 후). synthetic 은 canonical.synthetic_member.
    canonical: SymbolRef,
};

const ExportReceipt = @import("../symbol/canonical_export.zig").Receipt;
const ExportKey = @import("../symbol/symbol.zig").ExportKey;

/// Generated factory parameter and its host global name for one UMD/AMD/IIFE
/// external. `global_name` is used by the wrapper caller; `parameter_name` is
/// the local binding consumed by rewritten imports.
pub const ExternalParamNames = struct {
    global_name: []const u8,
    parameter_name: []const u8,
};

const HMR_RUNTIME_INTERNAL_ROWS = @import("../graph/module.zig").HMR_RUNTIME_INTERNAL_ROWS;

pub const Linker = struct {
    pub const analysisLinks = @import("shake_access.zig").bind;

    pub fn moduleWorkerIo(self: *const Linker) ?std.Io {
        if (self.graph.moduleCount() < 64 or self.graph.runtime.parallelism(self.graph.max_threads) < 2) return null;
        return self.module_io;
    }

    pub const ConsumerImportRole = enum { binding, namespace_member_expression };
    pub const ConsumerImportProducer = enum { pm_require_member, pm_require_default, split_require_member };
    pub const ConsumerImportTarget = struct { text: []const u8, role: ConsumerImportRole, producer: ?ConsumerImportProducer = null };

    /// Borrowed from the current build. All module tasks join before the calling pass returns.
    module_io: ?std.Io = null,

    allocator: std.mem.Allocator,
    /// Canonical receipt storage belongs to the initial Linker allocation
    /// domain, independently of optional query-memo fault/recovery policy.
    canonical_export_allocator: std.mem.Allocator,
    /// Module storage 접근 포인터 (#1779 PR #2). 기존 `[]const Module` slice
    /// 필드를 대체. populate* 계열이 `moduleAtMut` 로 mutate 하므로 non-const.
    /// SegmentedList 교체 (#1779 PR #3) 시 Linker 는 건드리지 않아도 된다.
    graph: *ModuleGraph,
    /// Build-scope import fanout, separate from the semantic graph's local
    /// Reference rows. Only mangler priority consumes local + imported weight.
    semantic_import_fanout: std.HashMapUnmanaged(bundler_symbol.SymbolID, u32, bundler_symbol.SymbolID.Context, 80) = .empty,
    /// 출력 포맷.
    format: types.Format,

    /// 모듈별 export 맵: (module_index, exported_name) → ExportEntry. 키는 name 을 borrow.
    export_map: @import("export_map.zig").ExportMap = .empty,
    /// The exports of each file that `export_map` was made from.
    mapped_exports: std.ArrayListUnmanaged([]const ExportBinding) = .empty,
    /// Receipts carry complete binding and provider snapshots. Keep them in
    /// dense rows so empty address buckets never reserve a snapshot.
    canonical_export_receipts: std.AutoArrayHashMapUnmanaged(usize, ExportReceipt) = .empty,

    /// import→export 바인딩 결과: (module_index, local_span_key) → ResolvedBinding
    resolved_bindings: ResolvedBindings = .empty,
    /// The variable that holds all exports of an external module in ES module output, for modules that
    /// a bundled file passes on. No other binding of the bundle has this name.
    external_namespaces: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Imports from bundled files whose value comes from an external module.
    external_imports: std.AutoHashMapUnmanaged(BindingKey, external_reexport.Origin) = .empty,

    diagnostics: std.ArrayList(BundlerDiagnostic),
    /// #1791 사용자 노출용 치명 진단 (예: IIFE 포맷에서 unresolved import).
    /// 기존 `diagnostics` 는 내부/테스트 전용 — bundler 가 BundleResult 로 wire 하지
    /// 않는다. 이 필드로 들어온 항목만 사용자에게 `build error` 로 노출된다.
    /// message 는 allocator 소유 (allocPrint) — linker.deinit 에서 일괄 해제.
    fatal_diagnostics: std.ArrayList(BundlerDiagnostic) = .empty,
    /// #1791 emitter 가 `emitModuleThread` 로 병렬 emit 중 `LinkingMetadata.pending_diagnostics`
    /// 를 linker 의 `fatal_diagnostics` 버퍼로 flush. 병렬 append 보호.
    diagnostics_mutex: spin.SpinLock = .{},

    /// rename_table value (최종 이름 string) 의 backing 저장소. linker가 소유 —
    /// deinit에서 일괄 해제. AliasTable.canonical_name은 caller-owned (별도 모델).
    canonical_strings: std.ArrayList([]const u8) = .empty,
    /// 충돌 검사용 set. 리네임 후보가 기존 canonical로 사용 중인지 O(1) 확인.
    /// 키는 canonical_strings가 소유 — 이 맵은 borrowed.
    canonical_names_used: std.StringHashMapUnmanaged(void) = .empty,

    /// RFC #3940 — build-scope `SymbolID → 최종 이름` 테이블. canonical write 단일 sink
    /// (`assignSymbolCanonical`) 가 기록한다. 값 string 은 borrow (canonical_strings 소유, 같은
    /// slice). `clearCanonicalNames` 시 함께 clear, `deinit` 에서 map 해제. emit/facade/dedup
    /// read 의 단일 출처 (L.5c 에서 `Symbol.canonical_name` field 제거 후 유일 rename store).
    rename_table: bundler_symbol.RenameTable = .{},

    /// 자동 수집된 예약 글로벌 이름. 모든 모듈의 unresolved references를 합친 것.
    /// scope hoisting 시 모듈 top-level 변수가 이 이름을 shadowing하면 리네임.
    reserved_globals: std.StringHashMapUnmanaged(void) = .empty,

    /// Variables an ES module file declares to export members of CommonJS modules. No symbol
    /// stands for them, so their names are chosen here and kept from everything that has one.
    cjs_member_locals: std.ArrayList(CjsMemberLocal) = .empty,
    /// The members of CommonJS modules that have one variable in the current output file.
    shared_cjs_imports: @import("shared_cjs_imports.zig").SharedCjsImports = .{},

    /// External factory parameters are generated wrapper bindings, not AST
    /// symbols. Keep one planned local name per emitted external and reserve it
    /// so source bindings cannot shadow the parameter.
    external_param_names: std.StringHashMapUnmanaged(ExternalParamNames) = .empty,
    external_param_strings: std.ArrayList([]u8) = .empty,

    /// CJS factory is currently emitted from raw runtime text. The single-bundle
    /// identity name comes from the normal rename pass; this cached spelling is
    /// retained when the graph has no semantic owner and for stable split aliases.
    cjs_factory_runtime_name: ?[]const u8 = null,
    cjs_factory_runtime_symbol_id: ?bundler_symbol.SymbolID = null,
    /// Shared output identity/name for the raw binary asset runtime helper.
    to_binary_runtime_name: ?[]const u8 = null,
    to_binary_runtime_symbol_id: ?bundler_symbol.SymbolID = null,
    /// ESM factory has the same raw-preamble boundary as the CJS factory.
    esm_factory_runtime_name: ?[]const u8 = null,
    esm_factory_runtime_symbol_id: ?bundler_symbol.SymbolID = null,
    /// Graph-wide names for the raw ESM interop preamble bindings.
    esm_interop_runtime_names: ?rt_names.EsmInteropRuntimeNames = null,
    esm_interop_runtime_names_owned: bool = false,
    /// `graphMayNeedEsmInteropRuntime` is queried during serial emit setup,
    /// then from every module metadata build. Keep the post-shake decision so
    /// a no-interop graph does not get rescanned once per emitted module.
    graph_esm_interop_runtime_needed: ?bool = null,
    esm_interop_runtime_symbol_ids: [rt_names.ESM_INTEROP_RUNTIME_HELPERS.len]?bundler_symbol.SymbolID = @splat(null),
    /// Parse-backed owner for lexical locals in raw ESM interop templates.
    esm_interop_runtime_internal_owner: ?ModuleIndex = null,
    /// Graph-wide exact names for top-level locals in raw HMR templates.
    hmr_runtime_internal_names: ?rt_names.HmrRuntimeInternalNames = null,
    hmr_runtime_internal_names_owned: bool = false,
    hmr_runtime_internal_owner: ?ModuleIndex = null,

    /// 외부에서 전달된 예약 전역 식별자 (--global-identifier).
    /// RN의 polyfillGlobal()로 등록되는 이름(Performance, EventCounts 등)을
    /// 모듈 변수로 사용하지 않도록 리네이밍.
    global_identifiers: []const []const u8 = &.{},

    /// RFC #3940 / 이슈 #4101 — cross-chunk 심볼 **전역 일관 네이밍**.
    /// `module_index → (export_name → 전역 이름)`. cross-chunk 로 노출/소비되는 심볼은
    /// provider/consumer 가 *같은* 이름을 써야 하는데, per-chunk `rename_table` 은 청크별로
    /// clear 되어 소비자가 provider 의 deconflict 이름을 못 본다(소비자 본문 collapse, #B).
    /// 이 맵은 cross-chunk 심볼만 **occupied 와 무관하게** 전역 deconflict 해(순환 끊기),
    /// per-chunk pass 가 reserved 로 받고 metadata/emit 이 참조할 단일 출처다.
    /// 값(전역 이름)은 이 맵이 소유(owned dupe) — borrowed-ptr UAF(#3933) 회피.
    /// **Inc-1: 채우기만(비활성 read)** — 동작 변경 0, 후속 increment 가 wire.
    cross_chunk_global_names: std.AutoHashMapUnmanaged(u32, std.StringHashMapUnmanaged([]const u8)) = .empty,

    /// The entry exposes every local export before routes have been parsed. Its
    /// property keys belong to source bindings, independently of lexical renames.
    lazy_entry_keys: std.AutoHashMapUnmanaged(bundler_symbol.SymbolID, []const u8) = .empty,

    /// (#4572) **per-chunk transient**. non-wrap ESM 동명 provider 는 전역명이 없어(#4559 owner
    /// 한정) 소비자 import 블록(chunks.zig)이 `import { tag as tag$3 }` 로 소비자-로컬 deconflict
    /// 하는데, provider public 명(`export { tag }`)은 유지된다(external API 계약). import 블록은
    /// body codegen(effective_target) 보다 **먼저** 방출되므로, 그때 정한 소비자-로컬명을 여기
    /// (`canonical module → export명 → 소비자 로컬명`)에 적어 두면 buildMetadataForAst 의
    /// effective_target 이 읽어 body 참조를 같은 이름(`tag$3`)으로 맞춘다. 값은 이 맵 소유(dupe).
    /// 청크마다 `clearConsumerImportLocal` 로 리셋(다른 소비자는 다른 deconflict).
    consumer_import_local: std.AutoHashMapUnmanaged(u32, std.StringHashMapUnmanaged(ConsumerImportTarget)) = .empty,
    /// Per consuming chunk. A forwarding function can invoke an ESM init,
    /// but only the provider's own function identifies its lexical cells.
    split_factory_reads: std.AutoHashMapUnmanaged(bundler_symbol.SymbolID, []const u8) = .empty,

    /// computeRenames 동안만 사는 메모이즈: `module_index → 그 모듈의 nested scope(scope 0 제외)
    /// 바인딩 이름 union set`. `hasNestedBinding` 이 후보(`name$N`)마다 모듈의 모든 scope_maps 를
    /// 재스캔하던 것(rename당 O(scopes), cold lRen 의 ~83%)을 O(1) 멤버십으로 바꾼다. 키는 borrow
    /// (scope_maps 소유, semantic 수명 = graph > Linker). 빌드는 단일스레드 computeRenames 에서만,
    /// 조회는 const(레이스 없음). 캐시 미존재(per-chunk/빌드 전) 는 소스 이름만 스캔한다.
    nested_binding_cache: std.AutoHashMapUnmanaged(u32, std.StringHashMapUnmanaged(void)) = .empty,

    /// What the exports of a file stand for, for files that somebody imports as a namespace.
    namespace_members: @import("namespace_names.zig").Members = .{},
    /// How the CommonJS files are imported. See `collectCjsImporters`.
    cjs_importers: std.AutoHashMapUnmanaged(ModuleIndex, CjsImporters) = .empty,

    /// computeRenames 동안만 사는 메모이즈: 그래프 전체의 소스 이름. 런타임 헬퍼는 어떤 스코프의
    /// 이름과도 겹치면 안 되는데, 헬퍼 이름을 정할 때마다 모든 스코프를 다시 모으면
    /// O(헬퍼 수 × 그래프) 가 된다. 이 구간에서 소스 이름은 바뀌지 않는다.
    graph_source_names: ?GraphSourceNames = null,

    /// `rename_table` 이 지난 빌드의 완결된 결과로 채워졌다. 헬퍼 이름도 이미 들어 있으니
    /// 다시 고르지 않고 그 이름을 쓴다.
    names_restored: bool = false,

    /// (#4533) `resolveWrapperConsumerShadows` 가 **nested(scope 1+)** 소비자 바인딩을 개명한
    /// **모듈 index 집합**. non-minify 에서 `buildMetadataForAst` 의 nested-scope rename_table
    /// 스캔은 이 rename 만 반영하므로, 이 집합에 없는 모듈(절대다수)은 그 O(nested 바인딩) 스캔을
    /// 통째로 건너뛴다. scope 0 개명은 module-scope self-rename 루프가 담당하므로 여기 무관.
    nonminify_nested_shadow_modules: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Modules whose imports end somewhere else than in the build before.
    redirected: std.AutoHashMapUnmanaged(u32, void) = .empty,

    /// (#4120) `module_index → ChunkIndex` borrowed 슬라이스. `computeCrossChunkLinks` 직후
    /// bundler 가 `chunk_graph.module_to_chunk` 를 빌려 세팅 — emit 동안만 유효(소유권 X, free 금지).
    /// metadata 가 "consumer 모듈과 canonical CJS 모듈이 다른 청크인가"를 O(1) 판정해 cross-chunk
    /// CJS-interop preamble 을 억제(provider 청크가 진짜 바인딩 export → 일반 import)하는 데 쓴다.
    /// borrowed 라 finalize/단일번들 경로(splitting 아님)는 비워둔다(null) → 항상 same-chunk 취급.
    module_to_chunk: ?[]const types.ChunkIndex = null,

    /// dev mode: HMR용 모듈 참조를 __zntc_modules["id"].fn()으로 생성.
    /// init_xxx() 대신 동적 lookup을 사용하여 new Function()에서도 접근 가능.
    dev_mode: bool = false,
    /// code splitting emit 경로 여부. dev_mode 의 단일번들 HMR lowering
    /// (`__zntc_modules[dev_id]`)은 청크 경계를 넘지 못하므로(issue #4038),
    /// splitting 시엔 dev lowering 을 끄고 프로덕션 init(`init_X()`)을 쓴다.
    code_splitting: bool = false,

    /// Metro inlineRequires 호환 경로. RN에서는 함수 내부에서만 읽히는 import의
    /// module init을 top-level preamble에서 미루고, 참조 지점에서 lazy init한다.
    inline_requires: bool = false,

    /// 정적 import 평가 순서 보장. RN inlineRequires가 값 접근은 lazy로 유지해도
    /// static import 대상 모듈의 factory는 importer 본문 전에 한 번 실행해야 한다.
    strict_execution_order: bool = false,

    /// `EmitOptions.entry_error_guard` propagate. preamble 의 module init 호출을
    /// `__zntc_guarded(fn)` 으로 wrap 하여 outermost 에서 `ErrorUtils.reportFatalError`
    /// 로 swallow. helper 자체는 emitter prologue 에 주입.
    entry_error_guard: bool = false,

    /// #1621: minify 시 preamble/metadata 에서 __toESM/__toCommonJS 등을
    /// $tE/$tC 등 축약 이름으로 emit. bundler 가 `self.options.minify_whitespace`
    /// 를 linker 생성 직후 설정한다. dev_mode 에서는 `__zntc_g.__xxx` 경로를
    /// 사용하므로 이 플래그는 무시된다.
    minify_whitespace: bool = false,
    /// --keep-names emits its `__name` helper as raw preamble text; reserve
    /// that spelling so a source binding of the same name is renamed.
    keep_names: bool = false,
    /// RN/Hermes: defineProperty 에 configurable:true 필요. G1-step2 의 ns arrow
    /// `__export` helper 변형 선택에 사용 (minify_whitespace 와 동일하게 생성 직후 set).
    configurable_exports: bool = false,

    /// --shim-missing-exports: missing export에 대해 `var xxx = void 0;` shim 생성.
    shim_missing_exports: bool = false,

    /// #1791 Phase D: value 참조가 0 인 import binding 을 preamble 생성에서 elide할지.
    /// tsconfig `verbatimModuleSyntax=true` 일 때는 transformer 와 동일하게 유지해
    /// 사용자 의도 (원본 import 보존) 를 존중한다. bundler 가 init 후 설정.
    verbatim_module_syntax: bool = false,

    /// emitter 가 TreeShaker 와 함께 호출됐는지. true 면 metadata builder 가 모듈의
    /// `is_included` 비트를 신뢰해 tree-shake 된 target 의 preamble emit 을 건너뛴다.
    /// false (linker 단독 빌드 / unit test) 면 기존 동작 유지.
    tree_shaker_active: bool = false,

    /// 분석 결과의 읽기 전용 뷰. metadata
    /// builder 의 namespace force_inline 결정이 `isExportUsed(mod, name)` 으로
    /// transitively used 여부 확인. unused namespace re-export 는 X_ns inline
    /// literal 생성 skip — namespace-heavy 라이브러리의 dead X_ns 제거.
    /// bundler 가 tree_shake.analyze() 후 set, deinit 전에 null 로 clear.
    reachability: ?@import("../analysis/reachability.zig").Reachability = null,

    /// #1824 IIFE `--globals SPEC=GLOBAL` 매핑 (rollup `output.globals` 호환).
    /// `format == .iife` 일 때만 의미 있음. 매핑된 external specifier 는 UMD/AMD 와
    /// 동일한 factory-param preamble 경로로 처리되고, 매핑 안 된 external 은
    /// 기존 IIFE unresolved 에러 경로를 탄다. bundler 가 init 후 설정 — borrowed.
    iife_globals: []const types.GlobalEntry = &.{},

    /// PR-1 (#3459): MF host `mf.remotes` KV. 정적 `import X from
    /// "remote/x"` 의 unresolved external 을 metadata.zig 가 per-spec
    /// seam 글로벌(`__mf_remote_<san>`)로 매핑해 IIFE 에러를 회피.
    /// bundler 가 init 후 설정 — borrowed(opts.mf 소유). 비-MF 빌드는
    /// 빈 슬라이스 → 동작·출력 불변(무회귀).
    mf_remotes: []const types.MfBundleConfig.KV = &.{},

    /// --mangle-report 수집기 (#1760). `null` 이면 instrumentation skip.
    /// Bundler 가 생성 및 소유. Linker 는 참조만 보유.
    mangle_report: ?*MangleReportCollector = null,

    /// PR-2 (#3459): 정적 remote import specifier 수집기. metadata.zig
    /// 가 remote seam 합성 시 append → bundler 가 emitHostInit 에 전달.
    /// Bundler 소유, Linker 는 `?*` 참조(const-self 라도 pointee 변경 —
    /// mangle_report 선례). null=비-MF/비수집(동작 불변).
    mf_static_remotes: ?*MfStaticRemotes = null,

    /// #1760 Step 3c: `computeMangling` 이 mangleAll 결과 전체를 보관.
    /// `metadata.buildMetadataForAst` 이 현 모듈의 Phase B rename 을 여기서 조회.
    /// Phase A 와 Phase B 구분은 `unified_module_scopes` 의 bitset. 순서는 `unified_result` 의 `files` 다.
    unified_result: ?@import("../../../codegen/unified_mangler.zig").UnifiedMangleResult = null,
    /// 각 모듈의 module scope symbol bitset. `unified_result.renames` 의 entry 가
    /// Phase A (top-level) 인지 Phase B (nested) 인지 이 bitset 으로 판정.
    unified_module_scopes: ?*ModuleScopeMasks = null,

    /// resolveExportChain 메모이제이션 캐시.
    /// Phase 1(fixpoint) + Phase 2(BFS) 간 중복 resolve를 제거.
    /// re-export chain이 있을 때만 만든다 (단순 그래프에서는 오버헤드).
    chains: ?*ExportChains = null,
    /// By module, whether it can pass on a namespace. Empty: not known. See `findNamespaceExporters`.
    namespace_exporters: []const bool = &.{},
    /// By module, whether an import of it can be a namespace.
    namespace_importers: []const bool = &.{},
    /// Set by `freeze` to the sizes of all maps and lists that no lock protects.
    frozen_sizes: ?u64 = null,
    /// Set by `freeze` in debug builds to a hash of the syntax trees of all modules.
    frozen_trees: u64 = 0,

    /// namespace import export 수집 캐시 (metadata.register_ns_rewrites hot path).
    /// 키: target_mod_idx. 같은 타겟을 여러 모듈이 namespace import 할 때
    /// `collectExportsRecursive` DFS 를 한 번만 수행하도록 linker 전역 공유.
    /// 값 slice 와 `owned=true` 인 local 문자열 모두 linker 소유 — deinit 에서 일괄 해제.
    /// Invariant: metadata 단계에서 append-only (put 만, remove/replace 없음).
    /// 슬라이스는 독립 할당이라 다른 키의 put 으로도 무효화되지 않음 —
    /// lock 해제 후에도 안전하게 읽기 가능.
    ns_export_cache: std.AutoHashMapUnmanaged(u32, shared_namespace.CachedNamespace) = .empty,
    /// buildInlineObjectStr 결과 캐시. 값 문자열 linker 소유.
    /// 키: `(emitter 청크 << 32) | target_mod_idx` (#4502). 같은 target 이라도 리터럴을
    /// **담는 청크가 다르면 getter 본문 이름이 달라진다** — 선언이 그 청크 안이면
    /// chunk-local rename, 밖이면 cross-chunk 전역 공개명. target 단독 키로 캐싱하면
    /// 먼저 만든 청크의 문자열이 다른 청크로 새어 나가 ReferenceError.
    /// 청크 컨텍스트가 없으면(단일 번들 / preserve_modules) sentinel 청크로 단일 슬롯.
    ns_inline_cache: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    /// target module 별 공유 namespace object var. namespace 를 값으로 쓰는 여러 importer 가
    /// 같은 객체 선언을 중복 emit 하지 않도록 bundle/chunk preamble 에서 한 번만 쓴다.
    ns_shared_inline_cache: std.AutoHashMapUnmanaged(u32, SharedNsInline) = .empty,
    codegen_output_registry: @import("../emission/codegen_output_domain.zig").Registry = .{},
    ns_shared_inline_order: std.ArrayListUnmanaged(u32) = .empty,
    ns_shared_var_names: std.StringHashMapUnmanaged(void) = .empty,
    /// Lazy cross-chunk public names for generated namespace objects. Values borrow the
    /// corresponding `cross_chunk_global_names` entry; the module key is the exact namespace
    /// object owner because `export * as ns` has no source semantic local SymbolId.
    ns_shared_global_names: std.AutoHashMapUnmanaged(@import("../emission/codegen_output_domain.zig").Ref, []const u8) = .empty,
    /// (#3966) shared namespace var 이름의 결정적 충돌 해소. 같은 sanitized
    /// base (예: 서로 다른 디렉터리의 `core.js`) 를 갖는 모듈들 중 module_index
    /// (renumber 후 path-sorted, 결정적) 순서의 rank. rank>0 인 모듈만 저장
    /// (충돌 희소) — 부재 시 rank 0. 병렬 emit 의 first-come-first-served
    /// 이름 claim 이 `core_ns`/`core_ns_2` 를 run 마다 뒤바꾸던 비결정 제거.
    ns_base_rank: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    ns_base_rank_built: bool = false,
    /// (#4545 hole 3) `import * as ns` 로 실제 namespace-import 되는 **target 모듈** 집합.
    /// 이 모듈만 소비자 body 에 `{base}_ns` var 이 참조되므로, emitFingerprint 의 shared-ns
    /// rank 접기(sharedNsRankHash)를 이 집합으로 게이트해 동명-base 지만 ns-target 아닌 모듈
    /// (흔한 `index.ts` 무리)의 spurious 재emit 을 막는다. lazy 1회 build(ensureNsTargetSet).
    ns_target_set: std.AutoHashMapUnmanaged(u32, void) = .empty,
    ns_target_set_built: bool = false,
    /// Which chunk reads the namespace object of which module by its variable, because it
    /// declares or imports it. A module elsewhere has to write an object of its own.
    /// `computeCrossChunkLinks` fills it, before anything is emitted in parallel.
    ns_object_readers: std.AutoArrayHashMapUnmanaged(NamespaceReader, void) = .empty,
    /// The readers that declare the object themselves, although the module is in another chunk.
    /// Everybody can see the exports of an entry and of a chunk that `import()` opens, so the
    /// object cannot be one of them.
    ns_object_copies: std.AutoHashMapUnmanaged(NamespaceReader, void) = .empty,
    /// The files whose namespace gets names of CommonJS files while the program runs.
    commonjs_names: std.AutoHashMapUnmanaged(ModuleIndex, void) = .empty,
    /// Whether any file exports the namespace of a CommonJS file.
    exports_commonjs_namespace: bool = false,
    /// While the chunks are linked: the names that no new namespace object can have. Collecting
    /// them goes through the whole program, and an app can have an object for every file.
    ns_occupied_names: ?*@import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations = null,
    /// The chunk of every module, borrowed from the chunk graph. `module_to_chunk` is empty for
    /// preserved modules.
    ns_chunks: []const types.ChunkIndex = &.{},
    use_shared_ns_preamble: bool = false,
    /// chunked(splitting) emit 경로 여부. 이 경로는 shared ns preamble 을 per-module metadata
    /// **이전**에 emit 하므로, 그 전에 `ns_object_readers` 에 오른 객체만 나눠 쓴다.
    ns_preamble_chunked: bool = false,
    // Serialize the first collection for a namespace without keeping the
    // cache lock across graph traversal, allocation or sorting.
    ns_export_loaders: [32]std.Io.Mutex = @splat(.init),
    /// Protects publication and lookup in the shared namespace maps.
    ns_cache_mutex: spin.SpinLock = .{},
    /// See `forkForChunks`.
    is_fork: bool = false,

    const ExportChains = @import("export_chains.zig").ExportChains(SymbolRef);

    const GraphSourceNames = struct {
        /// A helper named `__esm` becomes `__esm$1` at worst, and nearly all helpers start with
        /// `_` or `$`. For them the many other names of a graph are not worth collecting.
        every_name: bool = false,
        /// With the names that chunks have for each other, for helpers that no chunk exports.
        has_chunk_names: bool = false,
        all: std.StringHashMapUnmanaged(void) = .empty,
        /// 둘 이상의 곳에서 쓰인 이름. 헬퍼 자신의 선언을 빼고도 남는 이름인지 가린다.
        repeated: std.StringHashMapUnmanaged(void) = .empty,

        fn startsLikeHelper(name: []const u8) bool {
            return name.len != 0 and (name[0] == '_' or name[0] == '$');
        }

        fn add(self: *GraphSourceNames, allocator: std.mem.Allocator, name: []const u8) !void {
            if (!self.every_name and !startsLikeHelper(name)) return;
            const entry = try self.all.getOrPut(allocator, name);
            if (entry.found_existing) try self.repeated.put(allocator, name, {});
        }

        fn deinit(self: *GraphSourceNames, allocator: std.mem.Allocator) void {
            self.all.deinit(allocator);
            self.repeated.deinit(allocator);
        }
    };

    pub const SharedNsInline = struct {
        output_ref: ?@import("../emission/codegen_output_domain.zig").Ref = null,
        var_name: []const u8,
    };

    const ExportEntry = @import("export_map.zig").ExportMap.Entry;

    /// Exact ordinary provider selected by the export resolver. The semantic
    /// identity proves this is a binding rather than an interop/member value.
    pub const CanonicalImportTarget = struct {
        canonical: SymbolRef,
        provider_symbol: bundler_symbol.SymbolRef,
        provider: @import("../chunk/cross_chunk_export.zig").Provider,
    };

    // Only final exports consume a snapshot of the canonical import provider and
    // the external export record. Namespace readers use the resolved expression
    // and binding identity instead, including when they sort a large barrel.
    pub const NsExportPair = ExportPair(true);
    pub const NamespaceMember = ExportPair(false);
    const ExternalExport = struct { record: *const @import("../types.zig").ImportRecord, namespace: bool, name: []const u8, file: ModuleIndex, several: ?ModuleIndex = null };

    fn ExportPair(comptime final: bool) type {
        return struct {
            exported: []const u8,
            local: []const u8,
            /// Canonical local declaration identity used by namespace tree-shaking. This may be
            /// invalid for graphless/CJS/namespace-expression exports; those stay conservative.
            binding_symbol: bundler_symbol.SymbolRef = bundler_symbol.SymbolRef.invalid,
            canonical_import: if (final) ?CanonicalImportTarget else void = if (final) null else {},
            /// buildInlineObjectStr에서 할당된 문자열인 경우 true.
            /// exports ArrayList 해제 시 owned=true인 local만 free.
            owned: bool = false,
            /// `import * as ns from './barrel'` 값 사용 시 namespace getter가 실제
            /// export source 모듈을 lazy init하기 위한 모듈 인덱스.
            init_mod: ?u32 = null,
            /// re_export_namespace (`export * as Foo from './src'`) / `import * as X; export {X}`
            /// 패턴에서 source 모듈 인덱스. registerNamespaceRewrites 가 이 정보로
            /// hoisted ns_var (예: `Foo_ns`) 를 한 번 declare 하고 inner_map 매핑을
            /// 변수명으로 둔다 (per-access inline literal 중복 emit 방지, #1928).
            ns_target_mod: ?u32 = null,
            /// (#4120) re-export 의 canonical 이 CJS 모듈인 경우 그 (module, export) ref. default/named
            /// 모두 런타임 interop 멤버라 진짜 로컬 바인딩이 없다(default=`_default` 미정의, named=
            /// `require_X().m` 표현식). `buildFinalExports`(entry/dynamic)가 이 ref 로 `var <syn> =
            /// <interop>;` materialize + 식별자 export 한다. 다른 caller(shared ns / fan-out)는 무시
            /// (기존 `local` 사용) — 순수 additive.
            cjs_interop: ?SymbolRef = null,
            /// `export { x } from` or `export * as x from` an external package.
            external: if (final) ?ExternalExport else void = if (final) null else {},
        };
    }

    /// re-export 체인 순환 방지 깊이 제한.
    const max_chain_depth = 100;

    const BindingKey = struct {
        module_index: u32,
        span_key: u64,

        const Context = struct {
            pub fn hash(_: Context, key: BindingKey) u64 {
                return std.hash.int(key.span_key ^ (@as(u64, key.module_index) *% 0x9e3779b97f4a7c15));
            }
            pub fn eql(_: Context, a: BindingKey, b: BindingKey) bool {
                return a.span_key == b.span_key and a.module_index == b.module_index;
            }
        };
    };

    /// The initial pass visits each importer once. Keep its short span list
    /// together and store the larger resolved values in a separate column.
    /// Wide importers and additions on a later pass use the hash table, so a
    /// relink never has to move another importer's range.
    const ResolvedBindings = struct {
        const max_small = 8; // at most 64 bytes of span keys per linear search
        const Range = struct { start: u32 = 0, len: u32 = 0 };
        const Row = struct { span_key: u64, value: ResolvedBinding };
        const Slot = struct { value_ptr: *ResolvedBinding, found_existing: bool };
        const empty: ResolvedBindings = .{};

        ranges: std.ArrayList(Range) = .empty,
        rows: std.MultiArrayList(Row) = .empty,
        other: std.HashMapUnmanaged(BindingKey, ResolvedBinding, BindingKey.Context, 80) = .empty,

        fn deinit(self: *ResolvedBindings, allocator: std.mem.Allocator) void {
            self.ranges.deinit(allocator);
            self.rows.deinit(allocator);
            self.other.deinit(allocator);
        }

        pub fn clearRetainingCapacity(self: *ResolvedBindings) void {
            self.ranges.clearRetainingCapacity();
            self.rows.clearRetainingCapacity();
            self.other.clearRetainingCapacity();
        }

        pub fn count(self: *const ResolvedBindings) usize {
            return self.rows.len + self.other.count();
        }

        fn prepare(self: *ResolvedBindings, allocator: std.mem.Allocator, modules: usize, upper_bound: usize) !void {
            std.debug.assert(self.rows.len == 0);
            self.ranges.clearRetainingCapacity();
            if (upper_bound > std.math.maxInt(u32) or upper_bound > std.math.maxInt(usize) / @sizeOf(Row)) return;
            if (self.rows.capacity < upper_bound) try self.rows.setCapacity(allocator, upper_bound);
            try self.ranges.resize(allocator, modules);
            @memset(self.ranges.items, .{});
        }

        fn smallPtr(self: *const ResolvedBindings, key: BindingKey) ?*ResolvedBinding {
            if (key.module_index >= self.ranges.items.len) return null;
            const range = self.ranges.items[key.module_index];
            const rows = self.rows.slice();
            for (rows.items(.span_key)[range.start..][0..range.len], range.start..) |span, index| {
                if (span == key.span_key) return &rows.items(.value)[index];
            }
            return null;
        }

        pub fn getPtr(self: *const ResolvedBindings, key: BindingKey) ?*ResolvedBinding {
            return self.smallPtr(key) orelse self.other.getPtr(key);
        }

        fn getOrPut(self: *ResolvedBindings, allocator: std.mem.Allocator, key: BindingKey, append: bool) !Slot {
            if (self.smallPtr(key)) |value| return .{ .value_ptr = value, .found_existing = true };
            if (append and key.module_index < self.ranges.items.len) {
                const range = &self.ranges.items[key.module_index];
                const index = self.rows.addOneAssumeCapacity();
                if (range.len == 0) range.start = @intCast(index);
                std.debug.assert(index == range.start + range.len and range.len < max_small);
                range.len += 1;
                const rows = self.rows.slice();
                rows.items(.span_key)[index] = key.span_key;
                return .{ .value_ptr = &rows.items(.value)[index], .found_existing = false };
            }
            const slot = try self.other.getOrPut(allocator, key);
            return .{ .value_ptr = slot.value_ptr, .found_existing = slot.found_existing };
        }
    };

    pub fn init(allocator: std.mem.Allocator, graph: *ModuleGraph, format: types.Format) Linker {
        return initWithGlobalIdentifiers(allocator, graph, format, &.{});
    }

    pub fn initWithGlobalIdentifiers(allocator: std.mem.Allocator, graph: *ModuleGraph, format: types.Format, global_identifiers: []const []const u8) Linker {
        return .{
            .allocator = allocator,
            .canonical_export_allocator = allocator,
            .graph = graph,
            .format = format,
            .export_map = .empty,
            .resolved_bindings = .empty,
            .diagnostics = .empty,
            .canonical_names_used = .empty,
            .reserved_globals = .empty,
            .global_identifiers = global_identifiers,
        };
    }

    /// per-emit format-dependent state set. 같은 Linker 가 다른 format 으로 reemit 될 때
    /// 매 emit 직전 호출. emit 루프 진입점에서 매 OutputConfig 마다 재호출 가능.
    pub const SetEmitFormatOpts = struct {
        iife_globals: []const types.GlobalEntry = &.{},
        mf_remotes: []const types.MfBundleConfig.KV = &.{},
        mf_static_remotes: ?*MfStaticRemotes = null,
        inline_requires: bool = false,
        entry_error_guard: bool = false,
    };

    pub fn setEmitFormat(self: *Linker, format: types.Format, opts: SetEmitFormatOpts) void {
        self.format = format;
        self.iife_globals = opts.iife_globals;
        self.mf_remotes = opts.mf_remotes;
        self.mf_static_remotes = opts.mf_static_remotes;
        self.inline_requires = opts.inline_requires;
        self.entry_error_guard = opts.entry_error_guard;
    }

    /// emit 경로별 transient state 초기화. splitting 경로가 set 한 ns_preamble_chunked /
    /// use_shared_ns_preamble 를 다음 emit 진입 전 reset. 단일 → 단일 reemit 시 stale 영향 차단.
    pub fn resetEmitTransients(self: *Linker) void {
        self.use_shared_ns_preamble = false;
        self.ns_preamble_chunked = false;
    }

    pub fn deinit(self: *Linker) void {
        if (self.unified_result) |*ur| ur.deinit();
        if (self.unified_module_scopes) |masks| masks.deinit();

        // 키 name 은 borrow(export_bindings 소유) → 개별 free 불필요.
        self.export_map.deinit(self.allocator);
        self.mapped_exports.deinit(self.allocator);
        self.semantic_import_fanout.deinit(self.allocator);
        self.canonical_export_receipts.deinit(self.canonical_export_allocator);
        self.resolved_bindings.deinit(self.allocator);
        self.external_imports.deinit(self.allocator);
        var external_names = self.external_namespaces.valueIterator();
        while (external_names.next()) |name| self.allocator.free(name.*);
        self.external_namespaces.deinit(self.allocator);
        for (self.canonical_strings.items) |s| self.allocator.free(s);
        self.canonical_strings.deinit(self.allocator);
        self.canonical_names_used.deinit(self.allocator);
        self.rename_table.deinit(self.allocator);
        self.reserved_globals.deinit(self.allocator);
        self.clearCjsMemberLocals();
        self.cjs_member_locals.deinit(self.allocator);
        self.shared_cjs_imports.deinit(self.allocator);
        self.external_param_names.deinit(self.allocator);
        for (self.external_param_strings.items) |s| self.allocator.free(s);
        self.external_param_strings.deinit(self.allocator);
        if (self.cjs_factory_runtime_name) |name| self.allocator.free(name);
        if (self.to_binary_runtime_name) |name| self.allocator.free(name);
        if (self.esm_factory_runtime_name) |name| self.allocator.free(name);
        if (self.esm_interop_runtime_names_owned) {
            if (self.esm_interop_runtime_names) |names| {
                for (names.names) |name| self.allocator.free(name);
            }
        }
        if (self.hmr_runtime_internal_names_owned) {
            if (self.hmr_runtime_internal_names) |names| {
                inline for (@typeInfo(rt_names.HmrRuntimeInternalNames).@"struct".field_names) |name| {
                    self.allocator.free(@field(names, name));
                }
            }
        }
        // nested-binding 캐시: inner set 해제(computeRenames 에러 경로 안전망; 정상 경로는 defer 가 이미 clear).
        self.clearNestedBindingCache();
        self.nested_binding_cache.deinit(self.allocator);
        self.namespace_members.deinit(self.allocator);
        self.cjs_importers.deinit(self.allocator);
        self.nonminify_nested_shadow_modules.deinit(self.allocator);
        self.redirected.deinit(self.allocator);
        // cross-chunk 전역 이름(#4101): owned value 해제 + inner/outer 맵 deinit.
        self.clearCrossChunkGlobalNames();
        self.cross_chunk_global_names.deinit(self.allocator);
        self.lazy_entry_keys.deinit(self.allocator);
        // (#4572) per-chunk consumer-local import 이름 맵.
        self.clearConsumerImportLocal();
        self.consumer_import_local.deinit(self.allocator);
        self.split_factory_reads.deinit(self.allocator);
        if (self.chains) |chains| chains.destroy();
        // ns_export_cache: 슬라이스 + owned local 해제
        self.freeNsExportCacheEntries();
        self.ns_export_cache.deinit(self.allocator);
        // ns_inline_cache: 문자열 해제
        var nic_it = self.ns_inline_cache.valueIterator();
        while (nic_it.next()) |v| self.allocator.free(v.*);
        self.ns_inline_cache.deinit(self.allocator);
        // The names in it borrow the registered codegen emission-name receipt.
        self.ns_shared_inline_cache.deinit(self.allocator);
        self.codegen_output_registry.deinit(self.allocator);
        self.ns_shared_inline_order.deinit(self.allocator);
        self.ns_shared_var_names.deinit(self.allocator);
        var ns_global_values = self.ns_shared_global_names.valueIterator();
        while (ns_global_values.next()) |name| self.allocator.free(name.*);
        self.ns_shared_global_names.deinit(self.allocator);
        self.ns_base_rank.deinit(self.allocator);
        self.ns_target_set.deinit(self.allocator);
        self.ns_object_readers.deinit(self.allocator);
        self.ns_object_copies.deinit(self.allocator);
        self.commonjs_names.deinit(self.allocator);
        // #1791 fatal diag message 해제 (allocPrint owned)
        for (self.fatal_diagnostics.items) |d| self.allocator.free(d.message);
        self.fatal_diagnostics.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
    }

    /// A linker for one of several threads that write chunks at the same time. It has the links of `self`,
    /// and chooses the names in a chunk on its own. `self` must not change until every fork is gone.
    /// What belongs to all chunks can only be read: a fork that would have to add to it fails instead.
    pub fn forkForChunks(self: *const Linker) Linker {
        var fork = self.*;
        fork.is_fork = true;
        fork.module_io = null;
        // The cache of export chains is shared, so lookups must not add to it.
        fork.frozen_sizes = 0;
        fork.diagnostics = .empty;
        fork.fatal_diagnostics = .empty;
        fork.diagnostics_mutex = .{};
        fork.canonical_strings = .empty;
        fork.canonical_names_used = .empty;
        fork.rename_table = .{};
        fork.reserved_globals = .empty;
        fork.cjs_member_locals = .empty;
        fork.shared_cjs_imports = .{};
        fork.external_param_names = .empty;
        fork.external_param_strings = .empty;
        fork.consumer_import_local = .empty;
        fork.split_factory_reads = .empty;
        fork.nested_binding_cache = .empty;
        fork.namespace_members = .{};
        fork.graph_source_names = null;
        fork.names_restored = false;
        fork.nonminify_nested_shadow_modules = .empty;
        fork.unified_result = null;
        fork.unified_module_scopes = null;
        fork.ns_export_cache = .empty;
        fork.ns_inline_cache = .empty;
        fork.ns_export_loaders = @splat(.init);
        fork.ns_cache_mutex = .{};
        return fork;
    }

    /// Frees what `forkForChunks` has made separate, and nothing of the linker it came from.
    pub fn deinitFork(self: *Linker) void {
        std.debug.assert(self.is_fork);
        self.clearMangling();
        self.clearCanonicalNames();
        self.canonical_strings.deinit(self.allocator);
        self.canonical_names_used.deinit(self.allocator);
        self.rename_table.deinit(self.allocator);
        self.ns_export_cache.deinit(self.allocator);
        var objects = self.ns_inline_cache.valueIterator();
        while (objects.next()) |text| self.allocator.free(text.*);
        self.ns_inline_cache.deinit(self.allocator);
        self.reserved_globals.deinit(self.allocator);
        self.clearCjsMemberLocals();
        self.cjs_member_locals.deinit(self.allocator);
        self.shared_cjs_imports.deinit(self.allocator);
        self.clearExternalParamNames();
        self.external_param_names.deinit(self.allocator);
        self.external_param_strings.deinit(self.allocator);
        self.clearConsumerImportLocal();
        self.consumer_import_local.deinit(self.allocator);
        self.split_factory_reads.deinit(self.allocator);
        self.clearNestedBindingCache();
        self.nested_binding_cache.deinit(self.allocator);
        self.namespace_members.deinit(self.allocator);
        self.nonminify_nested_shadow_modules.deinit(self.allocator);
        for (self.fatal_diagnostics.items) |diagnostic| self.allocator.free(diagnostic.message);
        self.fatal_diagnostics.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
        self.* = undefined;
    }

    /// Drops the names of the last chunk before anything of the next one is written. Its imports are
    /// written first, and must not find names that depend on which chunk came before.
    pub fn forgetChunkNames(self: *Linker) !void {
        self.clearCanonicalNames();
        self.clearMangling();
        self.clearCjsMemberLocals();
        self.reserved_globals.clearRetainingCapacity();
        self.shared_cjs_imports.readers.clearRetainingCapacity();
        self.shared_cjs_imports.declared.clearRetainingCapacity();
        // The helpers in front of the modules read these. The others restore their names themselves.
        try self.restoreCjsRuntimeInternalNames();
    }

    /// 내부 단축 helper. `self.graph.getModule(ModuleIndex.fromUsize(idx))` 의 반복 방지.
    pub inline fn getModule(self: *const Linker, idx: u32) ?*const Module {
        return self.graph.getModule(ModuleIndex.fromUsize(idx));
    }

    /// mutate 필요한 경로용.
    pub inline fn moduleAtMut(self: *const Linker, idx: u32) ?*Module {
        return self.graph.moduleAtMut(ModuleIndex.fromUsize(idx));
    }

    /// importer 의 import_record 가 가리키는 resolved source 모듈. 인덱스
    /// 범위 밖이거나 미해결이면 null.
    fn importedModule(self: *const Linker, importer: *const Module, record_idx: u32) ?*const Module {
        if (record_idx >= importer.import_records.len) return null;
        const src_idx = importer.import_records[record_idx].resolved;
        if (src_idx.isNone()) return null;
        return self.graph.getModule(src_idx);
    }

    fn isCjsDefaultBinding(self: *const Linker, importer: *const Module, ib: ImportBinding) bool {
        if (ib.kind != .default) return false;
        const src = self.importedModule(importer, ib.import_record_index) orelse return false;
        return src.wrap_kind == .cjs;
    }

    /// `import _ from './w'; _.foo()` 에서 source 가 `export default <named-local>`
    /// (예: `var lib={}; lib.foo=…; export default lib`, lodash-es lodash.default.js)
    /// 인 ESM default binding. CJS default 와 동일하게 scope-aware member 분석으로
    /// `namespace_used_properties` 를 채워, wrapper-barrel mutation 의 prop 단위
    /// 정밀 lazy 가 소비자 사용 prop 집합을 알 수 있게 한다.
    ///
    /// `is_wrapper_barrel` (=`export {default} from` re-export 형) 이 아니라
    /// `default_export_named_local` 를 본다 — 실제 mutation 패턴은 default 가
    /// 로컬 객체이고 `.local` export 라 `is_wrapper_barrel`/`isLazyBarrelCandidate`
    /// 가 false 이기 때문 (실측 확정).
    fn isEsmWrapperDefaultBinding(self: *const Linker, importer: *const Module, ib: ImportBinding) bool {
        if (ib.kind != .default) return false;
        const src = self.importedModule(importer, ib.import_record_index) orelse return false;
        return src.wrap_kind != .cjs and src.default_export_named_local;
    }

    /// A conservative set for the fallback namespace access index.
    fn isNamespaceAnalysisCandidate(self: *const Linker, importer: *const Module, ib: ImportBinding) bool {
        if (ib.kind == .namespace) return true;
        if ((ib.kind == .named or ib.kind == .default) and ib.namespace_used_properties == null) return true;
        if (self.isCjsDefaultBinding(importer, ib)) return true;
        if (self.isEsmWrapperDefaultBinding(importer, ib)) return true;
        return false;
    }

    /// Which calls `ns.f()` hand the namespace to a function that can read it. That depends on other files, so
    /// it is asked again in each link.
    fn findNamespaceReceivers(self: *Linker) void {
        self.findNamespaceExporters() catch {};
        defer self.forgetNamespaceExporters();
        module_workers.forEach(self.moduleWorkerIo(), self.graph.runtime.parallelism(self.graph.max_threads), self.graph.moduleCount(), @as(*const Linker, self), findReceiversOf);
    }

    /// Only the importing file has the answers, and no other one reads them here.
    fn findReceiversOf(self: *const Linker, index: usize) void {
        const reads = @import("../graph/export_reads_this.zig");
        const importer = self.getModule(@intCast(index)) orelse return;
        for (importer.import_bindings) |*ib| {
            if (ib.namespace_called.len == 0) continue;
            const source = self.importedModule(importer, ib.import_record_index) orelse continue;
            const target = if (ib.kind == .namespace) source.index else self.exportedNamespace(source.index, ib.imported_name) orelse continue;
            for (ib.namespace_called, ib.namespace_receivers) |name, *receives| receives.* = reads.ofExport(self.graph, target, name) == .yes;
        }
    }

    /// The module whose namespace the export `name` of `module` is: `export * as ns` or
    /// `import * as ns; export { ns }`, also behind other files.
    pub fn exportedNamespace(self: *const Linker, module: ModuleIndex, name: []const u8) ?ModuleIndex {
        const nsReExportTarget = @import("../chunk/chunk.zig").nsReExportTarget;
        if (self.passesNoNamespace(module)) return null;
        const canonical = self.resolveExportChain(module, name, 0) orelse return nsReExportTarget(self.graph, module, name);
        if (self.passesNoNamespace(canonical.module_index)) return null;
        return nsReExportTarget(self.graph, canonical.module_index, canonical.export_name);
    }

    /// Whether no export of `module` can be a namespace. Without the table nothing is ruled out.
    pub fn passesNoNamespace(self: *const Linker, module: ModuleIndex) bool {
        const index = module.toUsize();
        return index < self.namespace_exporters.len and !self.namespace_exporters[index];
    }

    /// Whether no import of `module` can be a namespace, neither `import * as ns` nor one that
    /// another file passes on.
    pub fn importsNoNamespace(self: *const Linker, module: ModuleIndex) bool {
        const index = module.toUsize();
        return index < self.namespace_importers.len and !self.namespace_importers[index];
    }

    /// Prepares many calls of `exportedNamespace`, which most files can answer without a look at the
    /// name. The links of the files must not change until `forgetNamespaceExporters`.
    pub fn findNamespaceExporters(self: *Linker) std.mem.Allocator.Error!void {
        const Scan = struct {
            graph: *const ModuleGraph,
            exporters: []bool,
            importers: []bool,

            fn exports(scan: *const @This(), index: usize) void {
                const module = scan.graph.getModule(.fromUsize(index));
                scan.exporters[index] = module == null or mayExportNamespace(module.?);
            }

            fn imports(scan: *const @This(), index: usize) void {
                scan.importers[index] = false;
                const module = scan.graph.getModule(.fromUsize(index)) orelse return;
                for (module.import_bindings) |*binding| {
                    if (binding.import_record_index >= module.import_records.len) continue;
                    const source = module.import_records[binding.import_record_index].resolved;
                    if (source.isNone()) continue;
                    if (binding.kind != .namespace and source.toUsize() < scan.exporters.len and !scan.exporters[source.toUsize()]) continue;
                    scan.importers[index] = true;
                    return;
                }
            }
        };
        self.forgetNamespaceExporters();
        const count = self.graph.moduleCount();
        const exporters = try self.allocator.alloc(bool, count);
        errdefer self.allocator.free(exporters);
        const importers = try self.allocator.alloc(bool, count);
        const scan: Scan = .{ .graph = self.graph, .exporters = exporters, .importers = importers };
        const parallelism = self.graph.runtime.parallelism(self.graph.max_threads);
        module_workers.forEach(self.moduleWorkerIo(), parallelism, count, &scan, Scan.exports);
        module_workers.forEach(self.moduleWorkerIo(), parallelism, count, &scan, Scan.imports);
        self.namespace_exporters = exporters;
        self.namespace_importers = importers;
    }

    pub fn forgetNamespaceExporters(self: *Linker) void {
        self.allocator.free(self.namespace_exporters);
        self.allocator.free(self.namespace_importers);
        self.namespace_exporters = &.{};
        self.namespace_importers = &.{};
    }

    /// Whether the export `name` of `module` is a namespace of a plain file of which all names are known.
    pub fn readableNamespace(self: *const Linker, module: ModuleIndex, name: []const u8) bool {
        const target = self.exportedNamespace(module, name) orelse return false;
        const file = self.graph.getModule(target) orelse return false;
        return file.wrap_kind == .none and @import("../chunk/chunk.zig").hasKnownExports(self.graph, target, 0);
    }

    /// Whether a member of an inner namespace (namespace_path.zig) is a variable of a plain file.
    pub fn readableMember(self: *const Linker, module: ModuleIndex, name: []const u8) bool {
        const path = namespace_path.split(name) orelse return false;
        const object = self.exportedNamespace(module, path.object) orelse return false;
        if (self.isAmbiguousStarExport(object, path.member)) return false;
        const canonical = self.resolveExportChain(object, path.member, 0) orelse return false;
        const file = self.graph.getModule(canonical.module_index) orelse return false;
        return file.wrap_kind == .none and canonical.synthetic_member == null and file.findExportBinding(canonical.export_name) != null;
    }

    fn readsInnerNamespaces(module: *const Module) bool {
        for (module.import_bindings) |binding| for (binding.namespace_used_properties orelse continue) |name|
            if (namespace_path.split(name) != null) return true;
        return false;
    }

    /// 링킹 실행: export 맵 구축 → import 바인딩 해결.
    pub fn link(self: *Linker) !void {
        self.semantic_import_fanout.clearRetainingCapacity();
        self.commonjs_names.deinit(self.allocator);
        self.commonjs_names = .empty;
        self.commonjs_names = try @import("star_sources.zig").passing(self.allocator, self.graph);
        self.exports_commonjs_namespace = @import("star_sources.zig").exportsCommonJsNamespace(self.graph, self.moduleWorkerIo());
        try self.buildExportMap();

        // re-export chain이 있으면 resolveExportChain 캐시 활성화.
        // 단순 그래프(re-export 없음)에서는 캐시 오버헤드가 이득보다 크므로 비활성.
        if (self.chains == null) {
            var scan_scope = profile.begin(.link_chain_cache_scan);
            defer scan_scope.end();
            var it = self.graph.modulesIterator();
            var has_re_exports = false;
            var imports: usize = 0;
            while (it.next()) |m| {
                imports += m.import_bindings.len;
                if (!has_re_exports) for (m.export_bindings) |*eb| {
                    if (eb.kind.isAnyReExport()) has_re_exports = true;
                };
            }
            // Of the names that the files import, about every third is a different one.
            if (has_re_exports) self.chains = try ExportChains.create(self.allocator, imports / 2);
        }

        try self.resolveImports();
        try self.nameExternalNamespaces();
    }

    fn nameExternalNamespaces(self: *Linker) !void {
        var modules = self.graph.modulesIterator();
        while (modules.next()) |m| {
            for (m.export_bindings) |binding| if (binding.import_record_index) |index| try self.nameExternalNamespace(m, index);
            // CommonJS output reads an imported name from the variable at every use.
            if (self.format == .cjs and m.wrap_kind != .esm) for (m.import_bindings) |binding| {
                if (binding.kind != .namespace and !binding.importsDefault()) try self.nameExternalNamespace(m, binding.import_record_index);
            };
        }
    }

    fn nameExternalNamespace(self: *Linker, m: *const Module, record_index: u32) !void {
        if (record_index >= m.import_records.len or !m.import_records[record_index].is_external) return;
        const external = m.import_records[record_index].externalName();
        if (self.external_namespaces.contains(external)) return;
        const base = try types.specifierToParamName(self.allocator, external);
        defer self.allocator.free(base);
        var number: u32 = 0;
        var buf: [8]u8 = undefined;
        while (true) : (number += 1) {
            const name = if (self.manglerActive())
                // Runtime helpers have the names with a dollar at the start.
                try std.fmt.allocPrint(self.allocator, "{s}$", .{@import("../../../codegen/mangler.zig").base54(@intCast(self.external_namespaces.count() + number), &buf)})
            else if (number == 0)
                try std.fmt.allocPrint(self.allocator, "import_{s}", .{base})
            else
                try std.fmt.allocPrint(self.allocator, "import_{s}${d}", .{ base, number });
            errdefer self.allocator.free(name);
            if (!self.nameExistsAnywhere(name)) return self.external_namespaces.put(self.allocator, external, name);
            self.allocator.free(name);
        }
    }

    /// The variable for all exports of an external module that a bundled file passes on.
    pub fn externalNamespace(self: *const Linker, external_name: []const u8) ?[]const u8 {
        if (self.format == .esm or self.format == .cjs) return self.external_namespaces.get(external_name);
        return if (self.externalParamNamesFor(external_name)) |names| names.parameter_name else null;
    }

    pub fn nameExistsAnywhere(self: *const Linker, name: []const u8) bool {
        var names = self.external_namespaces.valueIterator();
        while (names.next()) |other| if (std.mem.eql(u8, other.*, name)) return true;
        var modules = self.graph.modulesIterator();
        while (modules.next()) |m| if (m.semantic) |semantic| {
            if (semantic.unresolved_references.contains(name)) return true;
            for (semantic.scope_maps) |scope| if (scope.contains(name)) return true;
        };
        return false;
    }

    /// Top-level owner enumeration keeps exact lexical identity separate from
    /// the older preferred-spelling rule used by generated output owners.
    const TopLevelOwnerIdentity = struct {
        symbol_id: bundler_symbol.SymbolID,
        preserve_preferred_spelling: bool = false,
    };

    /// 이름 충돌 감지 + 리네임에 사용하는 소유자 정보.
    const NameOwner = struct {
        module_index: u32,
        exec_index: u32,
        /// calculateRenames sort tie-break. exec_index 동률 시 path 사전순 (cross-chunk
        /// marker 는 ""), worker race 비결정성 방지.
        path: []const u8,
        /// Exact semantic/output identity for this spelling.
        symbol_id: ?bundler_symbol.SymbolID = null,
        /// Existing output owners keep their preferred spelling ahead of ordinary
        /// module-scope declarations. Exact identity by itself does not imply that
        /// priority.
        preserve_preferred_spelling: bool = false,
        /// A variable of a block that ES5 output hoists. It gives way to all others: where
        /// its module has a variable of the same name outside of the block, the transformer
        /// keeps the `name` of its function. A renamed top-level function loses it.
        is_hoisted_block: bool = false,
    };

    /// name_to_owners HashMap의 타입 별칭.
    pub const NameToOwnersMap = std.StringHashMapUnmanaged(std.ArrayList(NameOwner));

    /// name_to_owners에 (name, owner) 항목을 추가한다.
    fn addNameOwner(
        self: *const Linker,
        name_to_owners: *NameToOwnersMap,
        name: []const u8,
        owner: NameOwner,
    ) !void {
        const entry = try name_to_owners.getOrPut(self.allocator, name);
        if (!entry.found_existing) {
            entry.value_ptr.* = .empty;
        }
        try entry.value_ptr.append(self.allocator, owner);
    }

    /// import binding 이 번들 top-level 변수를 생성하는지 — `forEachTopLevelOwnerName` 의
    /// 충돌 후보 판정. 과거 inline 루프(local_name 으로 매칭한 *첫* binding 으로 판정)와 동일
    /// 로직을 추출해 linear-scan 경로와 index-lookup 경로가 공유한다(드리프트 차단).
    fn importBindingGeneratesTopLevelVar(self: *const Linker, m: *const Module, ib: ImportBinding) bool {
        if (ib.local_role == .materialized_const) return false; // actual AST const owns this SID
        if (self.importBindingIsExternalParam(m, ib)) return false;
        if (ib.kind == .namespace) return true;
        if (ib.import_record_index >= m.import_records.len) return false;
        if (self.externalImport(m, ib) != null) return true;
        const rec = m.import_records[ib.import_record_index];
        if (rec.resolved.isNone()) return !rec.is_lazy_resolved and !rec.ts_elided;
        const target_idx = @backingInt(rec.resolved);
        if (target_idx >= self.graph.moduleCount()) return m.wrap_kind == .esm;
        const target_module = self.getModule(target_idx).?;
        const helper_modules = @import("../../../runtime_helper_modules.zig");
        if (helper_modules.isVirtualId(target_module.path)) return false;
        // A barrel can pass on the name of a CommonJS file, which becomes `var x = require_y().x` here.
        if (self.getResolvedBinding(m.index.toU32(), ib.local_span)) |binding| {
            const owner = binding.canonical.module_index;
            if (owner != rec.resolved) if (self.graph.getModule(owner)) |provider| if (provider.wrap_kind == .cjs) return true;
        }
        const target_wrap = target_module.wrap_kind;
        if (m.wrap_kind == .esm) {
            // CJS named import 는 `require_xxx().prop` 직접 참조로 치환하므로 별도 top-level
            // var 미생성. helper binding (JSX runtime 등) 은 call site 가 식별자라 var 할당 필요.
            if (target_wrap == .cjs and ib.kind == .named and !ib.is_helper and
                !isMetroNonInlinedRequireSpecifier(rec.specifier))
            {
                return false;
            }
            // __esm: scope-hoisted 타겟의 import 는 skip 되어 var 미생성.
            return target_wrap != .none;
        } else {
            // non-esm: CJS 타겟만 require() preamble 에서 var 생성.
            return target_wrap == .cjs;
        }
    }

    /// UMD/AMD/IIFE factory 파라미터와 같은 이름의 default/namespace external import 는
    /// 파라미터 그 자체다. metadata 가 `var React = React;` self-assign 을 생략하므로
    /// top-level 이름을 점유하지 않는다. owner 로 등록하면 파라미터 예약 이름과 충돌한
    /// 것으로 보여 `var React$1 = React;` 별칭이 생긴다(#5448).
    fn importBindingIsExternalParam(self: *const Linker, m: *const Module, source_binding: ImportBinding) bool {
        if (source_binding.import_record_index >= m.import_records.len) return false;
        const direct = self.externalImport(m, source_binding);
        const ib = if (direct) |import| import.binding else source_binding;
        if (ib.kind != .namespace and !ib.importsDefault()) return false;
        const rec = if (direct) |import| import.record else m.import_records[ib.import_record_index];
        if (!rec.is_external) return false;
        const names = self.externalParamNamesFor(rec.externalName()) orelse return false;
        return std.mem.eql(u8, names.parameter_name, ib.local_name);
    }

    /// 모듈의 top-level owner 이름을 **단일 출처**로 열거한다 (perf/hmr-link-rename-reuse).
    ///
    /// `collectModuleNames`(deconflict 입력 수집) 와 `buildRenameSnapshot` 의 fingerprint
    /// 빌더(G2 이름집합 해시) 가 *정확히 같은 필터* 를 봐야 한다 — 한쪽만 어떤 이름을
    /// 등록하면 가드가 거짓 통과/실패한다(드리프트=정확성 버그). 그래서 필터 로직을
    /// 여기 한 곳에 두고 양쪽이 호출한다.
    ///
    /// 등록 대상마다 이름을 전달하고, analyzer facade identity가 있는 경우에는 그
    /// exact SymbolID도 함께 넘긴다. collision pass와 rename snapshot이 같은 입력을 쓴다.
    /// ES5 output cannot keep block scoping: block-level `let`/`const`/`class` at the
    /// top of a module lower to `var`, and strict block functions are hoisted by
    /// Annex B, all into the shared bundle scope. An `__esm` wrapper declares its
    /// nested `var`s outside of its function, too; only block functions stay inside.
    /// Enumerate those bindings with their exact semantic symbol, so that they get
    /// names like top-level declarations (#5454). The name of a function expression has a
    /// scope of its own, too, but no node owns that one and nothing leaves it. Shared by
    /// collectModuleNames, the rename snapshot fingerprint, the mangler and the metadata
    /// of the printer.
    pub fn forEachHoistedBlockOwner(
        self: *const Linker,
        m: *const Module,
        comptime Ctx: type,
        ctx: Ctx,
        comptime cb: fn (Ctx, []const u8, u32) anyerror!void,
    ) !void {
        if (!self.graph.transform_options_base.unsupported.block_scoping) return;
        if (m.wrap_kind == .cjs) return;
        const sem = m.semantic orelse return;
        var with_owner: std.DynamicBitSetUnmanaged = .{};
        defer with_owner.deinit(self.allocator);
        for (sem.scopes, 0..) |scope, scope_index| {
            if (scope_index == 0 or scope_index >= sem.scope_maps.len) continue;
            if (sem.scope_maps[scope_index].count() == 0) continue;
            if (scope.kind != .block and scope.kind != .switch_block) continue;
            if (scope.blocksMangling()) continue;
            var parent = scope.parent;
            var hops: usize = 0;
            var hoists_to_module = false;
            while (!parent.isNone() and hops < sem.scopes.len) : (hops += 1) {
                const parent_scope = sem.scopes[parent.toIndex()];
                if (parent_scope.kind.isVarScope()) {
                    hoists_to_module = parent.toIndex() == 0;
                    break;
                }
                parent = parent_scope.parent;
            }
            if (!hoists_to_module) continue;
            var it = sem.scope_maps[scope_index].iterator();
            while (it.next()) |entry| {
                const symbol_index = entry.value_ptr.*;
                // The map row is only a candidate index. Confirm the SID's
                // declared spelling and lexical owner before filtering, so a
                // poisoned row cannot disappear behind either a non-hoistable
                // decoy kind or a same-name module binding.
                try self.validateScopeMapOwnerIdentity(m, &sem, entry.key_ptr.*, scope_index, symbol_index);
                const symbol = sem.symbols.items[symbol_index];
                switch (symbol.kind) {
                    .variable_let, .variable_const, .class_decl => {},
                    .function_decl, .generator_decl, .async_function_decl, .async_generator_decl => {
                        if (m.wrap_kind == .esm) continue;
                        if (with_owner.capacity() == 0) {
                            try with_owner.resize(self.allocator, sem.scopes.len, false);
                            var owners = sem.scope_owner_map.valueIterator();
                            while (owners.next()) |owned| if (owned.* < sem.scopes.len) with_owner.set(owned.*);
                        }
                        if (!with_owner.isSet(scope_index)) continue;
                    },
                    else => continue,
                }
                // Annex B may have given the module scope the same binding.
                if (sem.scope_maps[0].get(entry.key_ptr.*) == symbol_index) continue;
                try cb(ctx, entry.key_ptr.*, @intCast(symbol_index));
            }
        }
    }

    fn forEachTopLevelOwnerName(
        self: *const Linker,
        m: *const Module,
        comptime Ctx: type,
        ctx: Ctx,
        comptime cb: fn (Ctx, []const u8, TopLevelOwnerIdentity) anyerror!void,
    ) !void {
        const sem = m.semantic orelse return;
        if (sem.scope_maps.len == 0) return;
        const module_scope = sem.scope_maps[0];

        const DefaultLocalOwner = struct {
            name: []const u8,
            symbol_id: bundler_symbol.SymbolID,
        };
        var default_local_owner: ?DefaultLocalOwner = null;
        var default_local_owner_map_rows: usize = 0;
        for (m.export_bindings) |eb| {
            if (eb.kind != .local or !std.mem.eql(u8, eb.exported_name, "default") or
                eb.has_default_export_facade or eb.hasSyntheticDefault(sem.symbols.items)) continue;
            const local = m.exportBindingLocalName(eb);
            const symbol_id = (try self.exactLocalExportOwnerForName(m, &sem, local)) orelse
                return error.MissingDefaultExportCompatibilityOwnerSymbolId;
            if (default_local_owner) |previous| {
                if (!Scanner.identifierNamesEqual(previous.name, local) or
                    !bundler_symbol.SymbolID.eql(previous.symbol_id, symbol_id))
                    return error.AmbiguousDefaultExportCompatibilityOwner;
            } else {
                default_local_owner = .{ .name = local, .symbol_id = symbol_id };
            }
        }

        // 대형 fan-out(배럴/mega-entry): 아래 루프가 import 심볼마다 `import_bindings` 전체를
        // local_name 으로 스캔하면 O(symbols×bindings)=O(N²). bindings 가 많을 때만 local_name→
        // 첫 binding 인덱스를 1회 구축해 O(1) 조회로 전환. 작은 모듈은 맵 alloc 비용을 피하려
        // 기존 linear-scan 유지(임계값 미만은 K² 가 어차피 저렴). 직렬(메인스레드) 단계라 로컬
        // 맵으로 충분 — 동시성 무관.
        const INDEX_THRESHOLD = 64;
        // name_index 를 먼저 .empty 로 두고 그 안에 빌드 → defer 가 빌드 중 error(OOM 등)까지
        // 커버해 누수 불가. ensureTotalCapacity 실패 시에도 .empty deinit 은 안전한 no-op.
        var name_index: ?std.StringHashMapUnmanaged(u32) = null;
        defer if (name_index) |*idx| idx.deinit(self.allocator);
        if (m.import_bindings.len > INDEX_THRESHOLD) {
            name_index = .empty;
            const idx = &name_index.?;
            try idx.ensureTotalCapacity(self.allocator, @intCast(m.import_bindings.len));
            for (m.import_bindings, 0..) |ib, bi| {
                const gop = idx.getOrPutAssumeCapacity(ib.local_name);
                if (!gop.found_existing) gop.value_ptr.* = @intCast(bi); // 첫 binding 우선(루프와 동일)
            }
        }

        var scope_it = module_scope.iterator();
        while (scope_it.next()) |scope_entry| {
            const sym_name = scope_entry.key_ptr.*;
            const map_sym_idx = scope_entry.value_ptr.*;
            const default_export_owner = if (default_local_owner) |default_owner| blk: {
                if (!Scanner.identifierNamesEqual(sym_name, default_owner.name)) break :blk null;
                default_local_owner_map_rows += 1;
                break :blk default_owner;
            } else null;
            var sym_idx = map_sym_idx;
            if (sym_idx >= sem.symbols.items.len) {
                const exact_export = try self.exactLocalExportOwnerForName(m, &sem, sym_name) orelse
                    return error.InvalidTopLevelOwnerSymbolIdentity;
                sym_idx = @intCast(@backingInt(exact_export.inner));
            } else self.validateTopLevelOwnerSpelling(m, &sem, sym_name, sym_idx) catch {
                const exact_export = try self.exactLocalExportOwnerForName(m, &sem, sym_name) orelse
                    return error.InvalidTopLevelOwnerSymbolIdentity;
                sym_idx = @intCast(@backingInt(exact_export.inner));
            };
            const symbol = sem.symbols.items[sym_idx];
            // Validate every map row's target and spelling before filtering so
            // malformed entries cannot hide behind a skipped spelling. Exact
            // local-export identities are the only permitted repair witness.
            if (std.mem.eql(u8, sym_name, "default")) continue;

            // `_default` 합성 심볼은 scope_maps에도 등록되지만 owner 등록은 export_bindings
            // 경로(아래)에서 전담한다. 여기서도 등록하면 같은 모듈의 같은 이름이
            // 이중 owner가 되어 collectModuleNames 충돌 처리가 `_default$1` 접미사를
            // 생성한다 (#1598).
            const synthetic_kind = symbol.synthetic_kind;
            if (synthetic_kind == .default_export) continue;
            if (m.wrap_kind == .cjs) {
                // CJS 래퍼 내부의 사용자 로컬은 `__commonJS(function (...) { ... })`
                // 안에 남으므로 번들 최상위 이름을 점유하지 않는다. 번들러가 직접
                // 래퍼 밖에 emit하는 합성 심볼만 충돌 후보로 본다.
                switch (synthetic_kind orelse continue) {
                    .cjs_exports, .cjs_require, .esm_init => {},
                    else => continue,
                }
            }

            // import binding은 일반적으로 인라인되어 변수가 생성되지 않으므로 충돌 대상 아님.
            // 단, CJS 모듈을 import하면 preamble에서 `var X = require_xxx().X`로 변수가 생성되므로
            // 충돌 대상에 포함해야 한다.
            if (symbol.decl_flags.is_import) {
                // import binding이 top-level 변수를 생성하는 경우에만 충돌 대상에 포함:
                // - CJS preamble: var X = require_xxx().X
                // - __esm 호이스팅: var X; (래퍼 밖으로 호이스팅)
                // - namespace import 의 inline ns_var (`var z = external_ns;`) 는
                //   wrap_kind 에 무관하게 emit 되므로 collision detection 대상.
                const generates_top_level_var = blk: {
                    // index 경로: local_name → 첫 binding O(1) 조회 (대형 fan-out).
                    if (name_index) |*idx| {
                        const bi = idx.get(sym_name) orelse break :blk m.wrap_kind == .esm;
                        break :blk self.importBindingGeneratesTopLevelVar(m, m.import_bindings[bi]);
                    }
                    // linear 경로: local_name 으로 첫 매칭 binding 검색 (작은 모듈).
                    for (m.import_bindings) |ib| {
                        if (!std.mem.eql(u8, ib.local_name, sym_name)) continue;
                        break :blk self.importBindingGeneratesTopLevelVar(m, ib);
                    }
                    // import_bindings에 매칭 없음: __esm은 기본 호이스팅, 그 외는 미생성
                    break :blk m.wrap_kind == .esm;
                };
                if (!generates_top_level_var) continue;
            }

            const identity: TopLevelOwnerIdentity = blk: {
                if (default_export_owner) |default_owner| {
                    const mapped_owner = self.topLevelOwnerIdentity(m, &sem, sym_name, map_sym_idx) catch {
                        break :blk .{ .symbol_id = default_owner.symbol_id };
                    };
                    if (!bundler_symbol.SymbolID.eql(mapped_owner.symbol_id, default_owner.symbol_id))
                        return error.InvalidTopLevelOwnerSymbolIdentity;
                    break :blk .{ .symbol_id = default_owner.symbol_id };
                }
                break :blk self.topLevelOwnerIdentity(m, &sem, sym_name, map_sym_idx) catch {
                    // An exact local-export SymbolId is an independent producer
                    // witness. If the scope map was redirected to another name
                    // or scope, discard that row and keep the exported source
                    // binding as the owner for its actual spelling.
                    const exact_export = try self.exactLocalExportOwnerForName(m, &sem, sym_name) orelse
                        return error.InvalidTopLevelOwnerSymbolIdentity;
                    break :blk .{ .symbol_id = exact_export };
                };
            };
            // Escaped and cooked identifier spellings may both appear as root
            // map keys for the same binding. Validate every row above, then
            // register the exact default-export owner only once.
            if (default_export_owner != null and default_local_owner_map_rows > 1) continue;
            try cb(ctx, sym_name, identity);
        }

        // codegen이 현재 모듈에 `_default` 합성 변수를 만드는 모든 export를 수집.
        // exact producer ID를 owner로 보존해 source의 동명 _default와 연결이 뒤바뀌지 않게 한다.
        for (m.export_bindings) |eb| {
            const is_default_export = std.mem.eql(u8, eb.exported_name, "default");
            const expects_facade = is_default_export and eb.kind == .local and eb.has_default_export_facade;
            const has_facade = eb.hasSyntheticDefault(m.semanticSymbols());
            if (expects_facade and !has_facade) return error.MissingDefaultExportFacadeSymbol;
            if (has_facade) {
                const symbol_id = bundler_symbol.SymbolID.fromRef(eb.symbol) orelse
                    return error.MissingDefaultExportFacadeSymbolId;
                if (symbol_id.module != m.index) return error.InvalidDefaultExportFacadeModule;
                const symbol_index = @backingInt(symbol_id.inner);
                if (symbol_index >= sem.symbols.items.len) return error.InvalidDefaultExportFacadeSymbolId;
                const facade = sem.symbols.items[symbol_index];
                if (facade.synthetic_kind != .default_export) return error.InvalidDefaultExportFacadeSymbol;
                const facade_name = if (std.mem.eql(u8, facade.synthetic_name, "_default"))
                    "_default"
                else
                    materializedDefaultFacadeName(m, eb, @intCast(symbol_index)) orelse return error.InvalidDefaultExportFacadeSymbol;
                if (facade.scope_id.isNone() or facade.scope_id.toIndex() >= sem.scopes.len)
                    return error.MissingDefaultExportFacadeOwnerScope;
                if (facade.scope_id.toIndex() != 0)
                    return error.InvalidDefaultExportFacadeOwnerScope;
                try cb(ctx, facade_name, .{ .symbol_id = symbol_id, .preserve_preferred_spelling = true });
                continue;
            }
            if (eb.kind == .local and std.mem.eql(u8, eb.exported_name, "default")) {
                // export default function foo → foo 이름으로 등록
                const local = m.exportBindingLocalName(eb);
                if (default_local_owner_map_rows == 0) {
                    const owner = default_local_owner orelse
                        return error.MissingDefaultExportCompatibilityOwnerSymbolId;
                    if (!Scanner.identifierNamesEqual(owner.name, local)) return error.AmbiguousDefaultExportCompatibilityOwner;
                    try cb(ctx, local, .{ .symbol_id = owner.symbol_id });
                }
            }
        }
    }

    /// Resolve the identity already selected by the module-scope map without
    /// repeating its name lookup later during canonical assignment. Reject
    /// ordinary source rows whose map key, symbol spelling, or lexical scope
    /// disagree. Synthetic rows use their output spelling when no source span exists.
    fn validateTopLevelOwnerSpelling(
        self: *const Linker,
        m: *const Module,
        sem: *const ModuleSemanticData,
        name: []const u8,
        symbol_index: usize,
    ) !void {
        _ = self;
        if (symbol_index >= sem.symbols.items.len) return error.InvalidTopLevelOwnerSymbolIdentity;
        const symbol = sem.symbols.items[symbol_index];
        // Enum IIFE parameters may have a distinct emitted name (for example
        // `Self` becomes `_Self` when an enum member also uses `Self`). Scope
        // maps still use the lexical source name, so validate this one role
        // against its AST span; linker output naming continues to use its SID.
        const actual_name = if (symbol.synthetic_kind == .enum_iife_parameter) blk: {
            if (symbol.kind != .parameter or !symbol.decl_flags.is_parameter or symbol.scope_id.isNone() or
                symbol.synthetic_name.len == 0)
                return error.InvalidTopLevelOwnerSymbolIdentity;
            const ast = if (m.ast) |*value| value else return error.InvalidTopLevelOwnerSymbolIdentity;
            const span = symbol.name;
            if ((span.start & ast_mod.Ast.STRING_TABLE_BIT) != 0) {
                const start: usize = @intCast(span.start & ~ast_mod.Ast.STRING_TABLE_BIT);
                const end: usize = @intCast(span.end & ~ast_mod.Ast.STRING_TABLE_BIT);
                if ((span.end & ast_mod.Ast.STRING_TABLE_BIT) == 0 or end < start or end > ast.string_table.items.len)
                    return error.InvalidTopLevelOwnerSymbolIdentity;
            } else if ((span.end & ast_mod.Ast.STRING_TABLE_BIT) != 0 or span.end < span.start or span.end > ast.source.len) {
                return error.InvalidTopLevelOwnerSymbolIdentity;
            }
            break :blk ast.getText(span);
        } else if (symbol.synthetic_name.len > 0) symbol.synthetic_name else blk: {
            const span = symbol.name;
            if ((span.start & ast_mod.Ast.STRING_TABLE_BIT) != 0 or span.end < span.start)
                return error.InvalidTopLevelOwnerSymbolIdentity;
            const start: usize = @intCast(span.start);
            const end: usize = @intCast(span.end);
            if (end > m.source.len) return error.InvalidTopLevelOwnerSymbolIdentity;
            break :blk m.source[start..end];
        };
        if (!Scanner.identifierNamesEqual(actual_name, name))
            return error.InvalidTopLevelOwnerSymbolIdentity;
    }

    /// Validate a scope-map lookup before its index becomes a SymbolId write
    /// target. Maps are useful indexes, not independent ownership witnesses.
    fn validateScopeMapOwnerIdentity(
        self: *const Linker,
        m: *const Module,
        sem: *const ModuleSemanticData,
        name: []const u8,
        scope_index: usize,
        symbol_index: usize,
    ) !void {
        if (symbol_index >= sem.symbols.items.len) return error.InvalidTopLevelOwnerSymbolIdentity;
        const symbol = sem.symbols.items[symbol_index];
        if (symbol.scope_id.isNone() or symbol.scope_id.toIndex() != scope_index)
            return error.InvalidTopLevelOwnerSymbolIdentity;
        self.validateTopLevelOwnerSpelling(m, sem, name, symbol_index) catch
            return error.InvalidTopLevelOwnerSymbolIdentity;
    }

    fn topLevelOwnerIdentity(
        self: *const Linker,
        m: *const Module,
        sem: *const ModuleSemanticData,
        name: []const u8,
        symbol_index: usize,
    ) !TopLevelOwnerIdentity {
        try self.validateTopLevelOwnerSpelling(m, sem, name, symbol_index);
        const symbol = sem.symbols.items[symbol_index];
        const symbol_id = bundler_symbol.SymbolID.make(m.index, @as(u32, @intCast(symbol_index)));

        // Generated output symbols may not have a lexical ScopeId, or may be
        // registered in a wrapper scope while also appearing in scope zero.
        // The scope-map row still selects their exact semantic slot, so retain
        // its SID instead of resolving the output spelling again later.
        if (symbol.scope_id.isNone()) {
            if (symbol.synthetic_kind == null) return error.InvalidTopLevelOwnerSymbolIdentity;
            return .{ .symbol_id = symbol_id };
        }
        const scope_index = symbol.scope_id.toIndex();
        if (scope_index >= sem.scopes.len or scope_index >= sem.scope_maps.len)
            return error.InvalidTopLevelOwnerSymbolIdentity;
        const scope_owner = sem.scope_maps[scope_index].get(name) orelse return error.InvalidTopLevelOwnerSymbolIdentity;
        if (scope_owner != symbol_index) return error.InvalidTopLevelOwnerSymbolIdentity;
        if (scope_index != 0) {
            if (symbol.synthetic_kind == null) return error.InvalidTopLevelOwnerSymbolIdentity;
        }
        return .{ .symbol_id = symbol_id };
    }

    /// CJS `var`/function redeclarations can be the exact callback parameter
    /// binding while retaining a source-owned, non-synthetic SymbolId. They
    /// live in the wrapper scope but also have compatibility rows in scope 0,
    /// so validate that narrow graph-finalization witness separately from
    /// generated wrapper symbols.
    fn isCjsWrapperSourceRootOwner(
        self: *const Linker,
        m: *const Module,
        sem: *const ModuleSemanticData,
        name: []const u8,
        symbol_index: usize,
    ) bool {
        if (m.wrap_kind != .cjs or symbol_index >= sem.symbols.items.len or
            sem.scopes.len == 0 or sem.scope_maps.len != sem.scopes.len)
            return false;
        const expected_id = if (Scanner.identifierNamesEqual(name, "exports"))
            m.cjs_wrapper_exports_parameter_symbol
        else if (Scanner.identifierNamesEqual(name, "module"))
            m.cjs_wrapper_module_parameter_symbol
        else
            null;
        const expected = expected_id orelse return false;
        if (@as(usize, @backingInt(expected)) != symbol_index) return false;

        const wrapper_scope = sem.scopes[0].parent;
        if (wrapper_scope.isNone() or wrapper_scope.toIndex() >= sem.scopes.len or
            sem.symbols.items[symbol_index].scope_id != wrapper_scope)
            return false;
        const symbol = sem.symbols.items[symbol_index];
        if (symbol.synthetic_kind != null or
            (symbol.kind != .variable_var and !symbol.kind.isFunctionLike()))
            return false;
        self.validateTopLevelOwnerSpelling(m, sem, name, symbol_index) catch return false;
        if (sem.scope_maps[0].get(name) != symbol_index or
            cjsWrapperParameterConflictsWithRoot(m, symbol_index, name))
            return false;

        var wrapper_rows = sem.scope_maps[wrapper_scope.toIndex()].iterator();
        while (wrapper_rows.next()) |entry| {
            if (entry.value_ptr.* == symbol_index and Scanner.identifierNamesEqual(entry.key_ptr.*, name)) return true;
        }
        return false;
    }

    fn validateManglerRootMapOwner(
        self: *const Linker,
        m: *const Module,
        sem: *const ModuleSemanticData,
        name: []const u8,
        symbol_index: usize,
    ) !void {
        _ = self.topLevelOwnerIdentity(m, sem, name, symbol_index) catch |err| {
            if (self.isCjsWrapperSourceRootOwner(m, sem, name, symbol_index)) return;
            return err;
        };
    }

    /// Validate a scope-map row before metadata treats its value as a rename
    /// SymbolId. Root rows share the narrow CJS wrapper-owner exception used by
    /// the mangler; nested rows must belong to the exact map scope.
    pub fn validateMetadataScopeMapOwnerIdentity(
        self: *const Linker,
        m: *const Module,
        sem: *const ModuleSemanticData,
        name: []const u8,
        scope_index: usize,
        symbol_index: usize,
    ) !void {
        if (scope_index == 0) {
            return self.validateManglerRootMapOwner(m, sem, name, symbol_index);
        }
        return self.validateScopeMapOwnerIdentity(m, sem, name, scope_index, symbol_index);
    }

    // Private identity capture and canonical sink need direct white-box coverage.
    test "top-level owner spelling validates enum parameter source names" {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const arena_allocator = arena.allocator();

        var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
            .inputs = @import("../../tests/test_helpers.zig").inputs,
        });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var linker = Linker.init(std.testing.allocator, &graph, .esm);
        defer linker.deinit();

        const source = "\\u0053elf;";
        var ast = ast_mod.Ast.init(arena_allocator, source);
        const string_table_name = try ast.addString("Self");
        const other_string_table_name = try ast.addString("Other");
        const source_name_span: Span = .{ .start = 0, .end = @intCast(source.len - 1) };
        var symbols: std.ArrayList(semantic_symbol.Symbol) = .empty;
        try symbols.append(arena_allocator, .{
            .name = source_name_span,
            .scope_id = @fromBackingInt(@as(u32, 1)),
            .kind = .parameter,
            .decl_flags = .{ .is_parameter = true },
            .synthetic_kind = .enum_iife_parameter,
            .synthetic_name = "_Self",
            .output_name_hint = "_Self",
            .declaration_span = .{ .start = 0, .end = @intCast(source.len - 1) },
        });
        const scopes = [_]SemanticScope{
            .{ .parent = .none, .kind = .module, .is_strict = true },
            .{ .parent = @fromBackingInt(@as(u32, 0)), .kind = .function, .is_strict = true },
        };
        const root_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
        var enum_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
        try enum_scope_map.put(arena_allocator, "Self", 0);
        const scope_maps = [_]std.StringHashMapUnmanaged(usize){ root_scope_map, enum_scope_map };
        var semantic = ModuleSemanticData{
            .symbols = symbols,
            .scopes = &scopes,
            .scope_maps = &scope_maps,
            .exported_names = .empty,
            .symbol_ids = &.{},
            .unresolved_references = .empty,
        };
        var module = Module.init(@fromBackingInt(@as(u32, 0)), "entry.ts");
        module.source = source;
        module.ast = ast;

        try linker.validateScopeMapOwnerIdentity(&module, &semantic, "Self", 1, 0);
        try std.testing.expectError(
            error.InvalidTopLevelOwnerSymbolIdentity,
            linker.validateScopeMapOwnerIdentity(&module, &semantic, "Other", 1, 0),
        );
        try std.testing.expectError(
            error.InvalidTopLevelOwnerSymbolIdentity,
            linker.validateScopeMapOwnerIdentity(&module, &semantic, "Self", 0, 0),
        );

        semantic.symbols.items[0].kind = .variable_let;
        try std.testing.expectError(
            error.InvalidTopLevelOwnerSymbolIdentity,
            linker.validateScopeMapOwnerIdentity(&module, &semantic, "Self", 1, 0),
        );
        semantic.symbols.items[0].kind = .parameter;

        semantic.symbols.items[0].name = .{ .start = 0, .end = @intCast(source.len + 1) };
        try std.testing.expectError(
            error.InvalidTopLevelOwnerSymbolIdentity,
            linker.validateScopeMapOwnerIdentity(&module, &semantic, "Self", 1, 0),
        );
        semantic.symbols.items[0].name = source_name_span;

        const saved_ast = module.ast;
        module.ast = null;
        try std.testing.expectError(
            error.InvalidTopLevelOwnerSymbolIdentity,
            linker.validateScopeMapOwnerIdentity(&module, &semantic, "Self", 1, 0),
        );
        module.ast = saved_ast;

        semantic.symbols.items[0].synthetic_kind = null;
        try std.testing.expectError(
            error.InvalidTopLevelOwnerSymbolIdentity,
            linker.validateScopeMapOwnerIdentity(&module, &semantic, "Self", 1, 0),
        );
        semantic.symbols.items[0].synthetic_kind = .enum_iife_parameter;

        semantic.symbols.items[0].name = string_table_name;
        try linker.validateScopeMapOwnerIdentity(&module, &semantic, "Self", 1, 0);
        semantic.symbols.items[0].name = other_string_table_name;
        try std.testing.expectError(
            error.InvalidTopLevelOwnerSymbolIdentity,
            linker.validateScopeMapOwnerIdentity(&module, &semantic, "Self", 1, 0),
        );

        semantic.symbols.items[0].name = .{
            .start = ast_mod.Ast.STRING_TABLE_BIT | 99,
            .end = ast_mod.Ast.STRING_TABLE_BIT | 100,
        };
        try std.testing.expectError(
            error.InvalidTopLevelOwnerSymbolIdentity,
            linker.validateScopeMapOwnerIdentity(&module, &semantic, "Self", 1, 0),
        );
    }

    test "synthetic top-level owners keep exact SIDs after scope-map redirection" {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const arena_allocator = arena.allocator();

        var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
            .inputs = @import("../../tests/test_helpers.zig").inputs,
        });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var linker = Linker.init(std.testing.allocator, &graph, .esm);
        defer linker.deinit();

        var symbols: std.ArrayList(semantic_symbol.Symbol) = .empty;
        try symbols.append(arena_allocator, .{
            .name = Span.EMPTY,
            .scope_id = .none,
            .kind = .variable_var,
            .declaration_span = Span.EMPTY,
            .synthetic_kind = .standalone_generated_binding,
            .synthetic_name = "synthetic_none",
        });
        try symbols.append(arena_allocator, .{
            .name = Span.EMPTY,
            .scope_id = @fromBackingInt(@intCast(1)),
            .kind = .variable_var,
            .declaration_span = Span.EMPTY,
            .synthetic_kind = .standalone_generated_binding,
            .synthetic_name = "synthetic_wrapper",
        });
        try symbols.append(arena_allocator, .{
            .name = .{ .start = 0, .end = 14 },
            .scope_id = @fromBackingInt(@intCast(0)),
            .kind = .variable_const,
            .declaration_span = .{ .start = 0, .end = 14 },
        });
        try symbols.append(arena_allocator, .{
            .name = .{ .start = 15, .end = 32 },
            .scope_id = @fromBackingInt(@intCast(0)),
            .kind = .variable_const,
            .declaration_span = .{ .start = 15, .end = 32 },
        });

        var root_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
        try root_scope_map.put(arena_allocator, "synthetic_none", 0);
        try root_scope_map.put(arena_allocator, "synthetic_wrapper", 1);
        var wrapper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
        try wrapper_scope_map.put(arena_allocator, "synthetic_wrapper", 1);
        var scope_maps = [_]std.StringHashMapUnmanaged(usize){ root_scope_map, wrapper_scope_map };
        const scopes = [_]SemanticScope{
            .{ .parent = .none, .kind = .module, .is_strict = true },
            .{ .parent = @fromBackingInt(0), .kind = .function, .is_strict = true },
        };
        const semantic = ModuleSemanticData{
            .symbols = symbols,
            .scopes = &scopes,
            .scope_maps = &scope_maps,
            .exported_names = .empty,
            .symbol_ids = &.{},
            .unresolved_references = .empty,
        };
        var module = Module.init(@fromBackingInt(@as(u32, 0)), "entry.ts");
        module.source = "synthetic_none synthetic_wrapper";
        module.semantic = semantic;

        var name_to_owners: NameToOwnersMap = .empty;
        defer {
            var owners_it = name_to_owners.valueIterator();
            while (owners_it.next()) |owners| owners.deinit(std.testing.allocator);
            name_to_owners.deinit(std.testing.allocator);
        }
        try linker.collectModuleNames(&module, 0, &name_to_owners);

        const no_scope_owner = (name_to_owners.get("synthetic_none") orelse return error.MissingNoScopeSyntheticOwner).items[0];
        const no_scope_id = bundler_symbol.SymbolID.make(module.index, @as(u32, 0));
        try std.testing.expectEqual(no_scope_id, no_scope_owner.symbol_id orelse return error.MissingNoScopeSyntheticOwnerId);
        const wrapper_owner = (name_to_owners.get("synthetic_wrapper") orelse return error.MissingWrapperSyntheticOwner).items[0];
        const wrapper_id = bundler_symbol.SymbolID.make(module.index, @as(u32, 1));
        try std.testing.expectEqual(wrapper_id, wrapper_owner.symbol_id orelse return error.MissingWrapperSyntheticOwnerId);

        // The canonical write must use the captured owner ID even if the
        // spelling map now points at a different, same-named source binding.
        try scope_maps[0].put(arena_allocator, "synthetic_none", 2);
        try scope_maps[0].put(arena_allocator, "synthetic_wrapper", 3);
        try linker.putCanonicalNameForOwner(no_scope_owner, try std.testing.allocator.dupe(u8, "synthetic_none$1"));
        try linker.putCanonicalNameForOwner(wrapper_owner, try std.testing.allocator.dupe(u8, "synthetic_wrapper$1"));

        try std.testing.expectEqualStrings("synthetic_none$1", linker.rename_table.get(no_scope_id) orelse return error.MissingNoScopeSyntheticOwnerRename);
        try std.testing.expectEqualStrings("synthetic_wrapper$1", linker.rename_table.get(wrapper_id) orelse return error.MissingWrapperSyntheticOwnerRename);
        try std.testing.expect(linker.rename_table.get(bundler_symbol.SymbolID.make(module.index, @as(u32, 2))) == null);
        try std.testing.expect(linker.rename_table.get(bundler_symbol.SymbolID.make(module.index, @as(u32, 3))) == null);
    }

    // Private default-export owner capture and canonical sink need direct coverage.
    test "default-export compatibility owner keeps its exact SID without a root-map row" {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const arena_allocator = arena.allocator();

        var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
            .inputs = @import("../../tests/test_helpers.zig").inputs,
        });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var linker = Linker.init(std.testing.allocator, &graph, .esm);
        defer linker.deinit();

        const local_span = Span{ .start = 0, .end = 3 };
        var symbols: std.ArrayList(semantic_symbol.Symbol) = .empty;
        try symbols.append(arena_allocator, .{
            .name = local_span,
            .scope_id = @fromBackingInt(@intCast(0)),
            .kind = .function_decl,
            .declaration_span = local_span,
        });
        try symbols.append(arena_allocator, .{
            .name = local_span,
            .scope_id = @fromBackingInt(@intCast(0)),
            .kind = .variable_const,
            .declaration_span = local_span,
        });

        const root_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
        var scope_maps = [_]std.StringHashMapUnmanaged(usize){root_scope_map};
        const scopes = [_]SemanticScope{.{ .parent = .none, .kind = .module, .is_strict = true }};
        const semantic = ModuleSemanticData{
            .symbols = symbols,
            .scopes = &scopes,
            .scope_maps = &scope_maps,
            .exported_names = .empty,
            .symbol_ids = &.{},
            .unresolved_references = .empty,
        };
        var module = Module.init(@fromBackingInt(@as(u32, 0)), "entry.ts");
        module.source = "foo";
        module.ast = ast_mod.Ast.init(arena_allocator, module.source);
        module.semantic = semantic;
        var export_bindings = [_]ExportBinding{.{
            .exported_name = "default",
            .local_name = "foo",
            .local_span = local_span,
            .kind = .local,
            .symbol = bundler_symbol.SymbolRef.makeSemantic(module.index, @as(u32, 0)),
        }};
        module.export_bindings = &export_bindings;

        var name_to_owners: NameToOwnersMap = .empty;
        defer {
            var owners_it = name_to_owners.valueIterator();
            while (owners_it.next()) |owners| owners.deinit(std.testing.allocator);
            name_to_owners.deinit(std.testing.allocator);
        }
        try linker.collectModuleNames(&module, 0, &name_to_owners);

        const owners = (name_to_owners.get("foo") orelse return error.MissingDefaultExportOwner).items;
        try std.testing.expectEqual(@as(usize, 1), owners.len);
        const owner = owners[0];
        const exact_id = bundler_symbol.SymbolID.make(module.index, @as(u32, 0));
        try std.testing.expectEqual(exact_id, owner.symbol_id orelse return error.MissingDefaultExportOwnerId);

        // A late same-spelling map row must not redirect the captured export owner.
        try scope_maps[0].put(arena_allocator, "foo", 1);
        try linker.putCanonicalNameForOwner(owner, try std.testing.allocator.dupe(u8, "foo$1"));

        try std.testing.expectEqualStrings("foo$1", linker.rename_table.get(exact_id) orelse return error.MissingDefaultExportOwnerRename);
        const decoy_id = bundler_symbol.SymbolID.make(module.index, @as(u32, 1));
        try std.testing.expect(linker.rename_table.get(decoy_id) == null);
    }

    /// Recover a root owner only when the export scanner independently carries
    /// the exact local SymbolId and both the export spelling and semantic symbol
    /// identify the requested root binding. The scope map is deliberately not
    /// consulted here because this path handles a poisoned map row.
    fn exactLocalExportOwnerForName(
        self: *const Linker,
        m: *const Module,
        sem: *const ModuleSemanticData,
        name: []const u8,
    ) !?bundler_symbol.SymbolID {
        if (sem.scopes.len == 0 or sem.scope_maps.len == 0)
            return error.InvalidTopLevelOwnerSymbolIdentity;
        var exact_owner: ?bundler_symbol.SymbolID = null;
        for (m.export_bindings) |binding| {
            if (binding.kind != .local or binding.hasSyntheticDefault(sem.symbols.items)) continue;
            if (!Scanner.identifierNamesEqual(binding.local_name, name)) continue;
            const symbol_index = m.exportBindingSemanticIndex(binding) orelse continue;
            const symbol = sem.symbols.items[symbol_index];
            if (symbol.scope_id.isNone() or symbol.scope_id.toIndex() != 0) continue;
            self.validateTopLevelOwnerSpelling(m, sem, name, symbol_index) catch continue;

            const symbol_id = bundler_symbol.SymbolID.make(m.index, symbol_index);
            if (exact_owner) |previous| {
                if (!bundler_symbol.SymbolID.eql(previous, symbol_id))
                    return error.AmbiguousTopLevelOwnerExportIdentity;
            } else {
                exact_owner = symbol_id;
            }
        }
        return exact_owner;
    }

    /// 단일 모듈의 top-level 심볼 이름을 name_to_owners에 수집한다.
    /// 모듈 스코프의 모든 심볼 + export default 합성 _default 이름을 등록.
    /// import binding은 다른 모듈의 심볼을 참조하므로 건너뛴다.
    fn collectModuleNames(
        self: *const Linker,
        m: *const Module,
        module_index: u32,
        name_to_owners: *NameToOwnersMap,
    ) !void {
        const Ctx = struct {
            linker: *const Linker,
            map: *NameToOwnersMap,

            fn add(c: @This(), name: []const u8, owner: NameOwner) !void {
                try c.linker.addNameOwner(c.map, name, owner);
            }
        };
        try self.forEachNameOwner(m, module_index, Ctx{ .linker = self, .map = name_to_owners }, Ctx.add);
    }

    /// The same for many modules. The threads of the build find the names and their owners, and this
    /// thread enters them in the order of `modules`.
    fn collectNamesOfModules(self: *const Linker, modules: []const ModuleIndex, name_to_owners: *NameToOwnersMap) !void {
        const threads = if (modules.len < 64) null else self.moduleWorkerIo();
        if (threads == null) {
            for (modules) |index| if (self.graph.getModule(index)) |m| try self.collectModuleNames(m, index.toU32(), name_to_owners);
            return;
        }
        const Row = struct { name: []const u8, owner: NameOwner };
        const Work = struct {
            linker: *const Linker,
            modules: []const ModuleIndex,
            found: []std.ArrayList(Row),
            failed: module_workers.FirstError(anyerror) = .{},

            const Target = struct {
                allocator: std.mem.Allocator,
                rows: *std.ArrayList(Row),

                fn add(target: @This(), name: []const u8, owner: NameOwner) !void {
                    try target.rows.append(target.allocator, .{ .name = name, .owner = owner });
                }
            };

            fn step(work: *@This(), place: usize) void {
                work.found[place] = .empty;
                const index = work.modules[place];
                const m = work.linker.graph.getModule(index) orelse return;
                work.linker.forEachNameOwner(m, index.toU32(), Target{ .allocator = work.linker.allocator, .rows = &work.found[place] }, Target.add) catch |err|
                    work.failed.set(place, err);
            }
        };
        var work: Work = .{ .linker = self, .modules = modules, .found = try self.allocator.alloc(std.ArrayList(Row), modules.len) };
        defer self.allocator.free(work.found);
        module_workers.forEach(threads, self.graph.runtime.parallelism(self.graph.max_threads), modules.len, &work, Work.step);
        defer for (work.found) |*rows| rows.deinit(self.allocator);
        try work.failed.check();
        for (work.found) |rows| for (rows.items) |row| try self.addNameOwner(name_to_owners, row.name, row.owner);
    }

    fn forEachNameOwner(
        self: *const Linker,
        m: *const Module,
        module_index: u32,
        context: anytype,
        comptime add: fn (@TypeOf(context), []const u8, NameOwner) anyerror!void,
    ) !void {
        // The scheduler owns one exact output binding planned separately,
        // before ordinary source names. An inactive candidate owns no output.
        if (self.graph.dynamic_import_ast_provider) |provider| if (provider.module_index == m.index) return;
        const Ctx = struct {
            context: @TypeOf(context),
            owner: NameOwner,

            fn topLevel(c: @This(), name: []const u8, identity: TopLevelOwnerIdentity) anyerror!void {
                var owner = c.owner;
                owner.symbol_id = identity.symbol_id;
                owner.preserve_preferred_spelling = identity.preserve_preferred_spelling;
                try add(c.context, name, owner);
            }

            fn hoisted(c: @This(), name: []const u8, symbol_index: u32) anyerror!void {
                var owner = c.owner;
                owner.symbol_id = bundler_symbol.SymbolID.make(@fromBackingInt(@intCast(c.owner.module_index)), symbol_index);
                owner.is_hoisted_block = true;
                try add(c.context, name, owner);
            }
        };
        const ctx: Ctx = .{ .context = context, .owner = .{ .module_index = module_index, .exec_index = m.exec_index, .path = m.path } };
        try self.forEachTopLevelOwnerName(m, Ctx, ctx, Ctx.topLevel);
        try self.forEachHoistedBlockOwner(m, Ctx, ctx, Ctx.hoisted);
    }

    /// 후보 이름이 사용 가능한지 확인.
    /// 예약어/글로벌, 다른 모듈의 top-level 이름, 해당 모듈의 중첩 스코프 바인딩과 충돌하면 불가.
    pub fn isCandidateAvailable(
        self: *const Linker,
        candidate: []const u8,
        module_index: u32,
        name_to_owners: *const NameToOwnersMap,
    ) bool {
        if (self.isReservedOrGlobal(candidate)) return false;
        if (name_to_owners.contains(candidate)) return false;
        if (self.hasNestedBinding(module_index, candidate)) return false;
        // canonical_names에 이미 이 이름으로 리네임된 다른 모듈이 있으면 충돌.
        // resolveNestedShadowConflicts에서 target을 리네임할 때,
        // calculateRenames가 이미 할당한 이름과 겹치지 않도록 확인.
        if (self.isCanonicalNameTaken(candidate)) return false;
        return true;
    }

    /// Assign producer-owned local output hints after the full semantic graph
    /// is available. These names can shadow bindings used by generated code,
    /// so check every source scope in the module before assigning a spelling.
    fn resolvePostGraphOutputHintNames(
        self: *Linker,
        name_to_owners: *const NameToOwnersMap,
        only: ?[]const ModuleIndex,
    ) !void {
        // Many modules ask for the same few spellings (`_this`, `_classThis`, helper
        // names). Remember how far each one is used up instead of counting from 1 again.
        var first_free: std.StringHashMapUnmanaged(u32) = .empty;
        defer first_free.deinit(self.allocator);
        const count = if (only) |modules| modules.len else self.graph.moduleCount();
        for (0..count) |i| {
            const module_index = if (only) |modules| modules[i].toU32() else @as(u32, @intCast(i));
            const module = self.getModule(module_index) orelse continue;
            const semantic = module.semantic orelse continue;
            for (semantic.symbols.items, 0..) |symbol, raw_symbol_id| {
                const kind = symbol.synthetic_kind orelse continue;
                // Runtime-helper imports share a spelling with generated call
                // references and are emitted outside normal AST declarations.
                // Give their exact SymbolId a collision-free linker name before
                // identifier mangling too; the mangler can then shorten that
                // already distinct identity. Other output-owned hints keep the
                // existing mangle-first path.
                if (self.manglerActive() and kind != .runtime_helper_import) continue;
                const is_variable_local = switch (symbol.kind) {
                    .variable_var, .variable_let, .variable_const => true,
                    else => false,
                };
                switch (kind) {
                    .namespace_iife_parameter => {
                        if (symbol.kind != .parameter or symbol.scope_id.isNone() or symbol.output_name_hint.len == 0)
                            return error.InvalidNamespaceIifeParameterOutputBinding;
                        if (scopeChainBlocksOutputRenaming(semantic.scopes, symbol.scope_id)) continue;
                    },
                    .enum_iife_parameter => {
                        if (symbol.kind != .parameter or symbol.scope_id.isNone() or symbol.output_name_hint.len == 0)
                            return error.InvalidEnumIifeParameterOutputBinding;
                        if (scopeChainBlocksOutputRenaming(semantic.scopes, symbol.scope_id)) continue;
                    },
                    .runtime_helper_import => {
                        if (symbol.kind != .import_binding or symbol.scope_id.isNone() or
                            symbol.output_name_hint.len == 0 or
                            !std.mem.eql(u8, symbol.synthetic_name, symbol.output_name_hint))
                            return error.InvalidRuntimeHelperImportOutputBinding;
                    },
                    .lexical_initialization_flag => {
                        const source = symbol.synthetic_owner_id orelse return error.InvalidLexicalInitializationOutputBinding;
                        if (!@import("../../../semantic/lexical_initialization.zig").validatePair(semantic.symbols.items, semantic.scopes, @backingInt(source)) or
                            semantic.symbols.items[@backingInt(source)].lexical_initialization.flag != @as(semantic_symbol.SymbolId, @fromBackingInt(@as(u32, @intCast(raw_symbol_id)))) or
                            !std.mem.eql(u8, symbol.output_name_hint, "__initialized"))
                            return error.InvalidLexicalInitializationOutputBinding;
                    },
                    .worklet_factory_local => {
                        if (symbol.output_name_hint.len == 0 or symbol.scope_id.isNone())
                            return error.InvalidWorkletFactoryLocal;
                    },
                    .stage3_class_this_binding => {
                        if (!is_variable_local or symbol.scope_id.isNone() or
                            !std.mem.eql(u8, symbol.output_name_hint, "_classThis"))
                            return error.InvalidStage3ClassThisOutputBinding;
                    },
                    .stage3_metadata_binding => {
                        if (!is_variable_local or symbol.scope_id.isNone() or
                            !std.mem.eql(u8, symbol.output_name_hint, "_metadata"))
                            return error.InvalidStage3MetadataOutputBinding;
                    },
                    .stage3_class_decorator_binding => {
                        const valid_hint = std.mem.eql(u8, symbol.output_name_hint, "_classDecorators") or
                            std.mem.eql(u8, symbol.output_name_hint, "_classDescriptor") or
                            std.mem.eql(u8, symbol.output_name_hint, "_classExtraInitializers");
                        if (!is_variable_local or symbol.scope_id.isNone() or !valid_hint)
                            return error.InvalidStage3ClassDecoratorOutputBinding;
                    },
                    .stage3_member_decorator_binding => {
                        if (!is_variable_local or symbol.scope_id.isNone() or symbol.output_name_hint.len == 0)
                            return error.InvalidStage3MemberDecoratorOutputBinding;
                    },
                    .optional_catch_binding => {
                        if (symbol.kind != .catch_binding or symbol.scope_id.isNone() or
                            !std.mem.eql(u8, symbol.output_name_hint, "_unused"))
                            return error.InvalidOptionalCatchOutputBinding;
                    },
                    .class_super_parameter => {
                        if (symbol.kind != .parameter or symbol.scope_id.isNone() or
                            !std.mem.eql(u8, symbol.output_name_hint, "_super"))
                            return error.InvalidClassSuperParameterOutputBinding;
                    },
                    .generator_state_parameter => {
                        if (symbol.kind != .parameter or symbol.scope_id.isNone() or
                            !std.mem.eql(u8, symbol.output_name_hint, "_state"))
                            return error.InvalidGeneratorStateOutputBinding;
                    },
                    .new_target_capture_binding => {
                        const valid_kind = is_variable_local or symbol.kind == .parameter;
                        if (!valid_kind or symbol.scope_id.isNone() or
                            !std.mem.eql(u8, symbol.output_name_hint, "_newTarget"))
                            return error.InvalidNewTargetCaptureOutputBinding;
                    },
                    .this_capture_binding => {
                        const valid_kind = is_variable_local or symbol.kind == .parameter;
                        const valid_scope = !symbol.scope_id.isNone() and symbol.scope_id.toIndex() < semantic.scopes.len and
                            (symbol.kind != .parameter or semantic.scopes[symbol.scope_id.toIndex()].kind == .function);
                        if (!valid_kind or !valid_scope or
                            !std.mem.eql(u8, symbol.output_name_hint, "_this"))
                            return error.InvalidThisCaptureOutputBinding;
                    },
                    .arguments_capture_binding => {
                        if ((!is_variable_local and symbol.kind != .parameter) or symbol.scope_id.isNone() or
                            !std.mem.eql(u8, symbol.output_name_hint, "_arguments"))
                            return error.InvalidArgumentsCaptureOutputBinding;
                    },
                    .object_super_home_binding => {
                        if (symbol.kind != .parameter or symbol.scope_id.isNone() or
                            !std.mem.eql(u8, symbol.output_name_hint, "_obj"))
                            return error.InvalidObjectSuperHomeOutputBinding;
                    },
                    .tagged_template_function_binding => {
                        if (symbol.kind != .function_decl or symbol.scope_id.isNone() or
                            !std.mem.eql(u8, symbol.output_name_hint, "_templateObject"))
                            return error.InvalidTaggedTemplateOutputBinding;
                    },
                    else => continue,
                }

                const symbol_id = bundler_symbol.SymbolID.make(
                    @fromBackingInt(@intCast(module_index)),
                    @as(u32, @intCast(raw_symbol_id)),
                );
                const base = symbol.output_name_hint;
                const selected = if (self.postGraphLocalNameAvailable(
                    module_index,
                    @intCast(raw_symbol_id),
                    base,
                    name_to_owners,
                    kind == .runtime_helper_import,
                ))
                    try self.allocator.dupe(u8, base)
                else blk: {
                    const entry = try first_free.getOrPutValue(self.allocator, base, 1);
                    break :blk try self.findHintCandidate(base, module_index, entry.value_ptr, name_to_owners);
                };
                try self.assignSymbolCanonical(symbol_id, selected);
                if (!symbol.scope_id.isNone() and symbol.scope_id.toIndex() > 0)
                    try self.nonminify_nested_shadow_modules.put(self.allocator, module_index, {});
            }
        }
    }

    fn scopeChainBlocksOutputRenaming(scopes: []const SemanticScope, start: SemanticScopeId) bool {
        var scope = start;
        var hops: usize = 0;
        while (!scope.isNone()) : (hops += 1) {
            if (hops >= scopes.len) return true;
            const raw = scope.toIndex();
            if (raw >= scopes.len) return true;
            const current = scopes[raw];
            if (current.blocksMangling()) return true;
            scope = current.parent;
        }
        return false;
    }

    fn postGraphLocalNameAvailable(
        self: *const Linker,
        module_index: u32,
        symbol_index: u32,
        name: []const u8,
        name_to_owners: *const NameToOwnersMap,
        allow_same_module_owner: bool,
    ) bool {
        if (self.isReservedOrGlobal(name) or self.isCanonicalNameTaken(name)) return false;
        if (name_to_owners.get(name)) |owners| {
            for (owners.items) |owner| {
                if (!allow_same_module_owner or owner.module_index != module_index) return false;
            }
        }
        const module = self.getModule(module_index) orelse return false;
        const semantic = module.semantic orelse return false;
        for (semantic.scope_maps) |scope_map| {
            if (scope_map.get(name)) |owner| {
                if (owner != symbol_index) return false;
            }
        }
        return true;
    }

    /// `findAvailableCandidate` from suffix 1, skipping the suffixes below `first_free`.
    /// Those are taken for the whole graph, and names are only added while hints are
    /// assigned. A suffix taken only inside this module stays open for the others.
    fn findHintCandidate(
        self: *const Linker,
        base_name: []const u8,
        module_index: u32,
        first_free: *u32,
        name_to_owners: *const NameToOwnersMap,
    ) ![]const u8 {
        var suffix = first_free.*;
        while (true) : (suffix += 1) {
            const candidate = try std.fmt.allocPrint(self.allocator, "{s}${d}", .{ base_name, suffix });
            const taken = self.isReservedOrGlobal(candidate) or name_to_owners.contains(candidate) or self.isCanonicalNameTaken(candidate);
            const available = !taken and !self.hasNestedBinding(module_index, candidate);
            // The caller assigns an available candidate, which takes it as well.
            if ((taken or available) and suffix == first_free.*) first_free.* += 1;
            if (available) return candidate;
            self.allocator.free(candidate);
        }
    }

    /// 충돌 없는 후보 이름을 찾아 반환. suffix를 증가시키며 검색.
    /// 반환된 문자열은 allocator로 할당되었으므로 호출자가 소유.
    fn findAvailableCandidate(
        self: *const Linker,
        base_name: []const u8,
        module_index: u32,
        suffix_ptr: *u32,
        name_to_owners: *const NameToOwnersMap,
    ) ![]const u8 {
        while (true) : (suffix_ptr.* += 1) {
            const candidate = try self.allocNumbered(base_name, suffix_ptr.*);
            if (self.isCandidateAvailable(candidate, module_index, name_to_owners)) return candidate;
            self.allocator.free(candidate);
        }
    }

    /// `base$12`. An app where many files use the same names needs thousands of them.
    fn allocNumbered(self: *const Linker, base: []const u8, number: u32) std.mem.Allocator.Error![]const u8 {
        var digits: [10]u8 = undefined;
        var start = digits.len;
        var rest = number;
        while (true) {
            start -= 1;
            digits[start] = '0' + @as(u8, @intCast(rest % 10));
            rest /= 10;
            if (rest == 0) break;
        }
        return std.mem.concat(self.allocator, u8, &.{ base, "$", digits[start..] });
    }

    /// name_to_owners에서 충돌하는 이름을 찾아 리네임을 계산한다.
    /// exec_index가 가장 낮은 소유자가 원본 이름 유지, 나머지는 $1, $2, ...
    /// skip_max_module_index가 true이면 module_index == maxInt(u32)인 항목(cross-chunk
    /// import 점유 마커)은 rename 대상에서 제외한다.
    fn calculateRenames(
        self: *Linker,
        name_to_owners: *NameToOwnersMap,
        skip_max_module_index: bool,
    ) !void {
        var nit = name_to_owners.iterator();
        while (nit.next()) |entry| {
            const name = entry.key_ptr.*;
            const owners = entry.value_ptr.items;

            // 단일 소유자라도 예약어/글로벌을 shadowing하면 리네임 필요.
            // scope hoisting 후 const/let 선언이 TDZ를 만들어 다른 모듈의 전역 참조가 실패.
            if (owners.len == 1) {
                // A cross-chunk marker reserves a spelling but never owns a
                // semantic symbol, even when that spelling is otherwise reserved.
                if (owners[0].module_index == std.math.maxInt(u32)) continue;
                if (self.isReservedOrGlobal(name)) {
                    const owner = owners[0];
                    // 후보 이름도 예약어/다른 top-level/nested scope와 충돌할 수 있으므로 검증.
                    var suffix: u32 = 1;
                    const candidate = try self.findAvailableCandidate(name, owner.module_index, &suffix, name_to_owners);
                    try self.putCanonicalNameForOwner(owner, candidate);
                } else if (owners[0].preserve_preferred_spelling or owners[0].is_hoisted_block) {
                    // Output-owned symbols need an explicit final name mapping
                    // even when their preferred spelling stays unchanged.
                    try self.putCanonicalNameForOwner(owners[0], try self.allocator.dupe(u8, name));
                }
                continue;
            }

            // exec_index 순으로 정렬 — 가장 낮은 게 원본 유지. 동률 (cross-chunk marker +
            // 같은 entry barrel) 시 path 사전순 — worker race 비결정 차단.
            std.mem.sort(NameOwner, entry.value_ptr.items, {}, struct {
                fn lessThan(_: void, a: NameOwner, b: NameOwner) bool {
                    // Cross-chunk import markers must keep their occupied name,
                    // then output-owned symbols keep the preferred binding name
                    // ahead of source declarations that can be renamed.
                    const a_is_marker = a.module_index == std.math.maxInt(u32);
                    const b_is_marker = b.module_index == std.math.maxInt(u32);
                    if (a_is_marker != b_is_marker) return a_is_marker;
                    if (a.preserve_preferred_spelling != b.preserve_preferred_spelling)
                        return a.preserve_preferred_spelling;
                    if (a.is_hoisted_block != b.is_hoisted_block) return b.is_hoisted_block;
                    if (a.exec_index != b.exec_index) return a.exec_index < b.exec_index;
                    return types.stringLessThan({}, a.path, b.path);
                }
            }.lessThan);

            // 첫 번째는 원본 유지, 나머지는 $1, $2, ...
            // 단, 예약어/글로벌은 첫 번째도 리네임해야 한다.
            // 그렇지 않으면 scope hoisting 후 TDZ가 발생한다.
            const name_is_reserved = self.isReservedOrGlobal(name);
            var suffix: u32 = 1;
            const start_idx: usize = if (name_is_reserved) 0 else 1;
            for (owners[start_idx..]) |owner| {
                // 점유 마커 (cross-chunk import)는 rename 대상이 아님
                if (skip_max_module_index and owner.module_index == std.math.maxInt(u32)) continue;

                // 충돌 없는 후보 이름 검색
                const candidate = try self.findAvailableCandidate(name, owner.module_index, &suffix, name_to_owners);

                try self.putCanonicalNameForOwner(owner, candidate);
                suffix += 1;
            }
            if (!name_is_reserved and (owners[0].preserve_preferred_spelling or owners[0].is_hoisted_block)) {
                // The runtime identity sorts ahead of source declarations for
                // the same spelling and keeps the preferred name. Persist that
                // unchanged spelling and reserve it for subsequent mangle.
                try self.putCanonicalNameForOwner(owners[0], try self.allocator.dupe(u8, name));
            }
        }
    }

    /// 모든 모듈의 unresolved references를 수집하여 reserved_globals에 합친다.
    /// Rolldown 방식: 하드코딩 목록 대신 실제 사용된 글로벌만 예약.
    pub fn collectReservedGlobals(self: *Linker) !void {
        self.reserved_globals.clearRetainingCapacity();
        try self.reserveSplitLexicalGetterGlobal();
        self.clearExternalParamNames();
        var mit = self.graph.modulesIterator();
        while (mit.next()) |m| {
            if (self.graph.dynamic_import_ast_provider) |provider| if (provider.module_index == m.index and !provider.active) continue;
            const sem = m.semantic orelse continue;
            var it = sem.unresolved_references.iterator();
            while (it.next()) |entry| {
                try self.reserved_globals.put(self.allocator, entry.key_ptr.*, {});
            }
        }
        // 외부 전달된 전역 식별자도 예약 (--global-identifier, RN polyfillGlobal 등)
        for (self.global_identifiers) |name| {
            try self.reserved_globals.put(self.allocator, name, {});
        }
        if (self.keep_names) try self.reserved_globals.put(self.allocator, rt_names.helperName("__name", self.minify_whitespace), {});

        // The CJS factory has a semantic SymbolId but is emitted as raw
        // preamble text, outside source AST nodes. Reserve its selected output
        // spelling so a scope-hoisted source binding cannot redeclare it.
        var runtime_it = self.graph.modulesIterator();
        while (runtime_it.next()) |m| {
            if (self.tree_shaker_active and !m.is_included) continue;
            if (m.wrap_kind != .cjs) continue;
            try self.reserveCjsRuntimeName();
            break;
        }
        var binary_runtime_it = self.graph.modulesIterator();
        while (binary_runtime_it.next()) |m| {
            if (self.tree_shaker_active and !m.is_included) continue;
            if (m.loader != .binary or m.source.len == 0) continue;
            try self.reserveToBinaryRuntimeName();
            break;
        }
        var esm_runtime_it = self.graph.modulesIterator();
        while (esm_runtime_it.next()) |m| {
            if (self.tree_shaker_active and !m.is_included) continue;
            if (m.wrap_kind != .esm) continue;
            try self.reserveEsmRuntimeName();
            break;
        }
        if (self.esm_interop_runtime_names != null or self.graphMayNeedEsmInteropRuntimeUncached()) {
            var facts: ChunkRenameFacts = .{};
            try self.reserveEsmInteropRuntimeNames(&facts);
        }
        if (self.dev_mode) try self.reserveHmrRuntimeInternalNames();

        // (#4530) **생성된 래퍼 심볼 이름도 예약**한다 — CJS `require_X`, ESM-wrap
        // `init_X`/`exports_X`. 이들은 emitter 가 직접 찍는 top-level 선언인데
        // `extendSymbol` 이 `scope_id = .none` 으로 만들어 **scope_maps 에 안 들어간다**
        // → linker 의 rename 풀(`name_to_owners`)이 못 본다. 그래서 사용자 코드에
        // `function require_legacy(){}` 가 있으면 **중복 선언**됐다
        // (`SyntaxError: Identifier 'require_legacy' has already been declared`).
        // **단일 번들에서도** 재현된다(번들 스코프에 모든 모듈의 top-level 이 호이스팅됨).
        //
        // ⚠️ 래퍼 쪽 이름을 바꾸는 걸로 풀면 안 된다 — graph finalize 의 `used_names` 와
        // 여기 `$N` 할당기가 **서로를 못 보는 두 개의 독립 풀**이라 한 단계 위에서 다시
        // 충돌한다(`require_legacy$2` 를 양쪽이 각각 발급). 예약해서 **사용자 심볼을
        // 리네임**시키면 할당기가 하나로 모인다. 래퍼는 자연스러운 이름을 유지하므로
        // size/warm-rebuild 안정성도 낫다(`computeRenames` 는 매 빌드 실행 → watch 도 커버).
        var wit = self.graph.modulesIterator();
        while (wit.next()) |m| try self.reserveWrapperNames(m);
        self.clearCjsMemberLocals();
        var entry_it = self.graph.modulesIterator();
        while (entry_it.next()) |m| if (m.is_entry_point) try self.reserveCjsMemberLocals(m, &.{});

        // UMD/AMD/IIFE wrapper parameters share the factory scope with these
        // generated bindings. Plan them after runtime and module wrapper names
        // are known, before source renames and metadata generation.
        try self.collectExternalParamNames();
        if (self.format == .esm or self.format == .cjs) {
            var external_names = self.external_namespaces.valueIterator();
            while (external_names.next()) |name| try self.reserved_globals.put(self.allocator, name.*, {});
        }
    }

    /// 한 모듈의 래퍼 심볼 이름(`require_X`/`init_X`/`exports_X`)을 `reserved_globals` 에 예약한다 —
    /// 사용자 심볼이 그 이름과 겹치면 리네임되도록(#4530/#4533).
    /// `collectReservedGlobals`(전 모듈)와 `computeRenamesForModules`(청크)가 공유하는 단일 소스.
    fn reserveWrapperNames(self: *Linker, m: *const Module) !void {
        if (m.wrap_kind == .none) return;
        if (m.getInitName(null)) |n| try self.reserved_globals.put(self.allocator, n, {});
        if (m.getExportsName(null)) |n| try self.reserved_globals.put(self.allocator, n, {});
        if (m.getRequireName(null)) |n| try self.reserved_globals.put(self.allocator, n, {});
    }

    const CjsMemberLocal = struct { exporter: u32, member: SymbolRef, name: []const u8 };

    fn clearCjsMemberLocals(self: *Linker) void {
        for (self.cjs_member_locals.items) |local| self.allocator.free(local.name);
        self.cjs_member_locals.clearRetainingCapacity();
    }

    /// The variable from which `exporter` publishes a member of a CommonJS module.
    pub fn cjsMemberLocal(self: *const Linker, exporter: u32, member: SymbolRef) ?[]const u8 {
        for (self.cjs_member_locals.items) |local| {
            if (local.exporter == exporter and sameCanonical(local.member, member)) return local.name;
        }
        return null;
    }

    /// Names the variables for the members of CommonJS modules that `exporter` re-exports.
    /// `occupied` are the names its file imports.
    fn reserveCjsMemberLocals(self: *Linker, exporter: *const Module, occupied: []const []const u8) !void {
        if (self.format != .esm) return;
        var visited: std.AutoArrayHashMapUnmanaged(ModuleIndex, void) = .empty;
        defer visited.deinit(self.allocator);
        try visited.put(self.allocator, exporter.index, {});
        var next: usize = 0;
        while (next < visited.count()) : (next += 1) {
            const m = self.graph.getModule(visited.keys()[next]) orelse continue;
            for (m.export_bindings) |binding| {
                if (binding.kind == .re_export_star) {
                    if (resolvedRecordModule(m.import_records, binding.import_record_index)) |source|
                        try visited.put(self.allocator, @fromBackingInt(source), {});
                    continue;
                }
                if (binding.kind != .re_export) continue;
                const member = self.resolveExportChain(m.index, binding.exported_name, 0) orelse continue;
                const owner = self.graph.getModule(member.module_index) orelse continue;
                if (owner.wrap_kind != .cjs or self.cjsMemberLocal(exporter.index.toU32(), member) != null) continue;
                // Another chunk already gave it a name that all chunks share.
                if (self.isCrossChunkConsumer(exporter.index.toU32(), member.module_index.toU32()) and
                    self.getCrossChunkGlobalName(member.module_index.toU32(), member.export_name) != null) continue;
                const name = try self.freeMemberName(member.export_name, occupied);
                {
                    errdefer self.allocator.free(name);
                    try self.cjs_member_locals.append(self.allocator, .{ .exporter = exporter.index.toU32(), .member = member, .name = name });
                }
                try self.reserved_globals.put(self.allocator, name, {});
            }
        }
    }

    fn freeMemberName(self: *const Linker, member: []const u8, occupied: []const []const u8) ![]const u8 {
        const public_name = materializedPublicName(member);
        const base = if (try @import("identifier_name.zig").isBindingName(self.allocator, public_name, isReservedName)) public_name else "_export";
        var suffix: u32 = 0;
        while (true) : (suffix += 1) {
            const name = if (suffix == 0) try self.allocator.dupe(u8, base) else try std.fmt.allocPrint(self.allocator, "{s}${d}", .{ base, suffix });
            const taken = self.reserved_globals.contains(name) or for (occupied) |other| {
                if (std.mem.eql(u8, other, name)) break true;
            } else false;
            if (!taken) return name;
            self.allocator.free(name);
        }
    }

    /// Discover the graph-level runtime identity before emitted chunks are
    /// prepared. Single-bundle naming happens in computeRenames. Split outputs
    /// select their stable alias through that same pass with a graph-wide set of
    /// source-visible names. Graph finalization must supply an exact factory
    /// SymbolId before a wrapped CJS runtime can be emitted.
    pub fn prepareCjsRuntimeName(self: *Linker) !void {
        var has_included_cjs_runtime = false;
        var runtime_it = self.graph.modulesIterator();
        while (runtime_it.next()) |m| {
            // Cached identity discovery is graph-wide because the module that
            // originally owned it can stop being CJS after an incremental
            // rebuild. It remains usable while any CJS wrapper is emitted.
            if (self.cjs_factory_runtime_symbol_id == null) if (m.cjs_runtime_factory_symbol) |symbol_id| {
                self.cjs_factory_runtime_symbol_id = bundler_symbol.SymbolID.make(m.index, @backingInt(symbol_id));
            };
            if (m.wrap_kind == .cjs and (!self.tree_shaker_active or m.is_included))
                has_included_cjs_runtime = true;
            // Each chunk prepares these names. Once both facts are known,
            // later modules can change neither the first identity nor inclusion.
            if (has_included_cjs_runtime and self.cjs_factory_runtime_symbol_id != null) break;
        }
        const graph_wide_alias = self.graph.code_splitting or self.graph.preserve_modules;
        if (!has_included_cjs_runtime) return;
        const symbol_id = self.cjs_factory_runtime_symbol_id orelse return error.CjsRuntimeFactoryIdentityMissing;
        if (self.cjs_factory_runtime_name != null) {
            try self.restoreCjsRuntimeInternalNames();
            return;
        }
        if (graph_wide_alias) {
            self.cjs_factory_runtime_name = try self.calculateGraphWideCjsRuntimeName(symbol_id);
        }
        try self.restoreCjsRuntimeInternalNames();
    }

    /// Code-split and preserve-modules emit each chunk in an independent rename
    /// pass, but all emitted runtime preambles must use one name. Run the exact
    /// runtime SymbolID through calculateRenames once against graph-wide source
    /// globals and wrapper spellings, then cache that chosen output name for the
    /// per-chunk passes to restore into rename_table.
    fn calculateGraphWideCjsRuntimeName(self: *Linker, symbol_id: bundler_symbol.SymbolID) ![]const u8 {
        const module_index = @backingInt(symbol_id.module);
        const owner_module = self.getModule(module_index) orelse return error.CjsRuntimeFactoryOwnerMissing;

        // A prior whole-graph pass may already have assigned this same output
        // identity. Do not treat that old spelling as occupied by another
        // symbol while selecting its stable graph-wide alias.
        const previous_name = self.rename_table.get(symbol_id);
        if (previous_name) |name| _ = self.canonical_names_used.fetchRemove(name);
        errdefer if (previous_name) |name| self.canonical_names_used.put(self.allocator, name, {}) catch {};

        const previous_reserved_globals = self.reserved_globals;
        self.reserved_globals = .empty;
        var restore_reserved_globals = true;
        defer if (restore_reserved_globals) {
            self.reserved_globals.deinit(self.allocator);
            self.reserved_globals = previous_reserved_globals;
        };

        for (self.global_identifiers) |name| {
            try self.reserved_globals.put(self.allocator, name, {});
        }
        var modules = self.graph.modulesIterator();
        while (modules.next()) |m| {
            if (m.semantic) |sem| {
                var unresolved = sem.unresolved_references.keyIterator();
                while (unresolved.next()) |name| {
                    try self.reserved_globals.put(self.allocator, name.*, {});
                }
            }
            const wrapper_names = [_]?[]const u8{
                m.getInitName(null),
                m.getExportsName(null),
                m.getRequireName(null),
            };
            for (wrapper_names) |name| {
                if (name) |value| try self.reserved_globals.put(self.allocator, value, {});
            }
        }

        var name_to_owners: NameToOwnersMap = .empty;
        defer {
            var owners_it = name_to_owners.valueIterator();
            while (owners_it.next()) |owners| owners.deinit(self.allocator);
            name_to_owners.deinit(self.allocator);
        }

        const base = if (self.minify_whitespace) rt_names.NAMES.CJS_FACTORY_MIN else "__commonJS";
        try self.addNameOwner(&name_to_owners, base, .{
            .module_index = module_index,
            .exec_index = owner_module.exec_index,
            .path = owner_module.path,
            .symbol_id = symbol_id,
            .preserve_preferred_spelling = true,
        });
        try self.calculateRenames(&name_to_owners, false);

        const selected = self.rename_table.get(symbol_id) orelse return error.CjsRuntimeFactoryNameMissing;
        const result = try self.allocator.dupe(u8, selected);
        self.reserved_globals.deinit(self.allocator);
        self.reserved_globals = previous_reserved_globals;
        restore_reserved_globals = false;
        return result;
    }

    /// Reserve the already selected spelling so a scope-hoisted user binding
    /// cannot redeclare the raw-text runtime helper.
    fn reserveCjsRuntimeName(self: *Linker) !void {
        try self.prepareCjsRuntimeName();
        if (self.cjs_factory_runtime_name) |name| {
            try self.reserved_globals.put(self.allocator, name, {});
            if (self.cjs_factory_runtime_symbol_id) |symbol_id| {
                try self.assignSymbolCanonical(symbol_id, try self.allocator.dupe(u8, name));
            }
        }
    }

    /// Assign the output-local Node ESM `createRequire` import to one exact
    /// detached semantic identity. Each bundle/chunk calls this with only its
    /// own modules, so separate files may safely choose different aliases.
    /// Semantic-less output units retain the old string-only fallback.
    pub fn prepareRequireShimLocalName(
        self: *Linker,
        allocator: std.mem.Allocator,
        modules: []const *const Module,
    ) ![]const u8 {
        var owner_index: ?ModuleIndex = null;
        var owner_symbol: ?semantic_symbol.SymbolId = null;
        var has_semantic_module = false;

        // Reuse the typed row first. This keeps an output unit's identity
        // stable if preparation is repeated or its convenience cache is lost.
        for (modules) |module| {
            const sem = module.semantic orelse continue;
            has_semantic_module = true;
            for (sem.symbols.items, 0..) |symbol, raw_id| {
                if (symbol.synthetic_kind != .require_shim_local) continue;
                if (symbol.kind != .import_binding or !std.mem.eql(u8, symbol.synthetic_name, REQUIRE_SHIM_LOCAL_NAME)) {
                    return error.RequireShimLocalIdentityInvalid;
                }
                if (owner_symbol != null) return error.RequireShimLocalIdentityAmbiguous;
                owner_index = module.index;
                owner_symbol = @fromBackingInt(@intCast(raw_id));
            }
        }

        if (owner_symbol == null) {
            // Prefer the source module that introduced the external require;
            // if it is semantic-less, use another parse-backed module in this
            // output unit as the detached identity owner.
            for (modules) |module| {
                if (module.semantic == null or module.parse_arena == null) continue;
                for (module.import_records) |record| {
                    if (record.kind == .require and record.is_external) {
                        owner_index = module.index;
                        break;
                    }
                }
                if (owner_index != null) break;
            }
            if (owner_index == null) {
                for (modules) |module| {
                    if (module.semantic != null and module.parse_arena != null) {
                        owner_index = module.index;
                        break;
                    }
                }
            }
            if (owner_index) |index| {
                owner_symbol = try self.ensureRequireShimLocalSymbol(index);
            } else if (has_semantic_module) {
                // A semantic output must not silently fall back to a raw name
                // when none of its modules can own the exact identity.
                return error.RequireShimLocalOwnerMissing;
            }
        } else if (owner_index) |index| {
            const owner = self.moduleAtMut(@backingInt(index)) orelse return error.RequireShimLocalOwnerMissing;
            owner.require_shim_local_symbol = owner_symbol;
        }

        const candidate = try self.selectRequireShimLocalName(allocator, modules, owner_index, owner_symbol);
        errdefer allocator.free(candidate);

        if (owner_index) |module_index| {
            const symbol_id = bundler_symbol.SymbolID.make(module_index, @backingInt(owner_symbol.?));
            const linker_owned_name = try self.allocator.dupe(u8, candidate);
            errdefer self.allocator.free(linker_owned_name);
            try self.assignSymbolCanonical(symbol_id, linker_owned_name);
        }
        return candidate;
    }

    fn ensureRequireShimLocalSymbol(self: *Linker, module_index: ModuleIndex) !semantic_symbol.SymbolId {
        const owner = self.moduleAtMut(@backingInt(module_index)) orelse return error.RequireShimLocalOwnerMissing;
        const sem = if (owner.semantic) |*value| value else return error.RequireShimLocalOwnerMissing;
        var recovered: ?semantic_symbol.SymbolId = null;
        for (sem.symbols.items, 0..) |symbol, raw_id| {
            if (symbol.synthetic_kind != .require_shim_local) continue;
            if (symbol.kind != .import_binding or !std.mem.eql(u8, symbol.synthetic_name, REQUIRE_SHIM_LOCAL_NAME)) {
                return error.RequireShimLocalIdentityInvalid;
            }
            if (recovered != null) return error.RequireShimLocalIdentityAmbiguous;
            recovered = @fromBackingInt(@intCast(raw_id));
        }
        if (recovered == null) {
            const arena = if (owner.parse_arena) |value| value.allocator() else return error.RequireShimLocalOwnerMissing;
            recovered = try semantic_symbol.extendSymbol(
                arena,
                &sem.symbols,
                .import_binding,
                .require_shim_local,
                REQUIRE_SHIM_LOCAL_NAME,
                Span.EMPTY,
            );
        }
        owner.require_shim_local_symbol = recovered;
        return recovered.?;
    }

    fn selectRequireShimLocalName(
        self: *Linker,
        allocator: std.mem.Allocator,
        modules: []const *const Module,
        owner_index: ?ModuleIndex,
        owner_symbol: ?semantic_symbol.SymbolId,
    ) ![]const u8 {
        var suffix: u32 = 0;
        while (true) : (suffix += 1) {
            const candidate = if (suffix == 0)
                try allocator.dupe(u8, REQUIRE_SHIM_LOCAL_NAME)
            else
                try std.fmt.allocPrint(allocator, "{s}${d}", .{ REQUIRE_SHIM_LOCAL_NAME, suffix });
            if (!self.requireShimNameInUse(candidate, modules, owner_index, owner_symbol)) return candidate;
            allocator.free(candidate);
            if (suffix == std.math.maxInt(u32)) return error.RequireShimAliasExhausted;
        }
    }

    fn requireShimNameInUse(
        self: *const Linker,
        candidate: []const u8,
        modules: []const *const Module,
        owner_index: ?ModuleIndex,
        owner_symbol: ?semantic_symbol.SymbolId,
    ) bool {
        const ignored_id: ?bundler_symbol.SymbolID = if (owner_index) |module_index|
            if (owner_symbol) |inner| bundler_symbol.SymbolID.make(module_index, @backingInt(inner)) else null
        else
            null;
        const ignored_name = if (ignored_id) |id| self.rename_table.get(id) else null;
        if (self.reserved_globals.contains(candidate) or
            (self.canonical_names_used.contains(candidate) and
                !(ignored_name != null and std.mem.eql(u8, ignored_name.?, candidate)))) return true;
        for (self.global_identifiers) |name| {
            if (std.mem.eql(u8, name, candidate)) return true;
        }
        var renamed = self.rename_table.map.iterator();
        while (renamed.next()) |entry| {
            if (ignored_id) |id| {
                if (entry.key_ptr.module == id.module and entry.key_ptr.inner == id.inner) continue;
            }
            if (std.mem.eql(u8, entry.value_ptr.*, candidate)) return true;
        }
        var cross_chunk = self.cross_chunk_global_names.valueIterator();
        while (cross_chunk.next()) |names| {
            var values = names.valueIterator();
            while (values.next()) |name| {
                if (std.mem.eql(u8, name.*, candidate)) return true;
            }
        }
        var consumer_imports = self.consumer_import_local.valueIterator();
        while (consumer_imports.next()) |names| {
            var values = names.valueIterator();
            while (values.next()) |name| {
                if (std.mem.eql(u8, name.text, candidate)) return true;
            }
        }

        for (modules) |module| {
            const sem = module.semantic orelse continue;
            if (sem.unresolved_references.contains(candidate)) return true;
            for (sem.symbols.items, 0..) |symbol, raw_id| {
                // These rows describe prior output-only imports and do not
                // represent source bindings in the current emitted unit.
                if (symbol.synthetic_kind == .require_shim_local) continue;
                if (ignored_id) |id| {
                    if (module.index == id.module and raw_id == @backingInt(id.inner)) continue;
                }
                if (std.mem.eql(u8, symbol.nameText(module.source), candidate)) return true;
            }
        }
        return false;
    }

    fn clearExternalParamNames(self: *Linker) void {
        self.external_param_names.clearRetainingCapacity();
        for (self.external_param_strings.items) |s| self.allocator.free(s);
        self.external_param_strings.clearRetainingCapacity();
    }

    fn ownExternalParamString(self: *Linker, value: []const u8) ![]const u8 {
        const owned = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned);
        try self.external_param_strings.append(self.allocator, owned);
        return owned;
    }

    fn collectExternalParamNames(self: *Linker) !void {
        if (self.code_splitting) return;

        var modules = self.graph.modulesIterator();
        while (modules.next()) |m| {
            if (self.tree_shaker_active and !m.is_included) continue;
            const records = try external_reexport.loaded(self.allocator, self, m);
            defer self.allocator.free(records);
            for (records) |rec| {
                const external_name = rec.externalName();
                if (self.external_param_names.contains(external_name)) continue;

                const mapped = types.GlobalEntry.lookup(self.iife_globals, rec.specifier);
                const global_name = switch (self.format) {
                    .umd, .amd => mapped orelse try types.specifierToParamName(self.allocator, external_name),
                    .iife => mapped orelse continue,
                    else => continue,
                };
                defer if (mapped == null and (self.format == .umd or self.format == .amd)) self.allocator.free(global_name);

                var parameter_name = global_name;
                var parameter_name_temporary: ?[]u8 = null;
                defer if (parameter_name_temporary) |temporary| self.allocator.free(temporary);
                var suffix: u32 = 1;
                while (self.externalParamNameIsUsed(parameter_name) or self.generatedLocalNameIsUsed(parameter_name)) {
                    const candidate = try std.fmt.allocPrint(self.allocator, "{s}${d}", .{ global_name, suffix });
                    suffix += 1;
                    if (self.reserved_globals.contains(candidate)) {
                        self.allocator.free(candidate);
                        continue;
                    }
                    if (self.externalParamNameIsUsed(candidate)) {
                        self.allocator.free(candidate);
                        continue;
                    }
                    parameter_name = candidate;
                    parameter_name_temporary = candidate;
                    break;
                }

                const owned_global = try self.ownExternalParamString(global_name);
                const owned_parameter = if (std.mem.eql(u8, parameter_name, global_name))
                    owned_global
                else
                    try self.ownExternalParamString(parameter_name);
                if (parameter_name_temporary) |temporary| {
                    self.allocator.free(temporary);
                    parameter_name_temporary = null;
                }
                try self.external_param_names.put(self.allocator, external_name, .{
                    .global_name = owned_global,
                    .parameter_name = owned_parameter,
                });
                try self.reserved_globals.put(self.allocator, owned_parameter, {});
            }
        }
    }

    fn externalParamNameIsUsed(self: *const Linker, name: []const u8) bool {
        var it = self.external_param_names.valueIterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.parameter_name, name)) return true;
        }
        return false;
    }

    fn generatedLocalNameIsUsed(self: *const Linker, name: []const u8) bool {
        const runtime_names = [_]?[]const u8{
            self.cjs_factory_runtime_name,
            self.to_binary_runtime_name,
            self.esm_factory_runtime_name,
        };
        for (runtime_names) |runtime_name| {
            if (runtime_name) |value| {
                if (std.mem.eql(u8, value, name)) return true;
            }
        }
        if (self.esm_interop_runtime_names) |interop_names| {
            inline for (rt_names.ESM_INTEROP_RUNTIME_HELPERS) |helper| {
                if (std.mem.eql(u8, interop_names.get(helper), name)) return true;
            }
        }

        var modules = self.graph.modulesIterator();
        while (modules.next()) |m| {
            if (self.tree_shaker_active and !m.is_included) continue;
            const wrapper_names = [_]?[]const u8{
                m.getInitName(null),
                m.getExportsName(null),
                m.getRequireName(null),
            };
            for (wrapper_names) |wrapper_name| {
                if (wrapper_name) |value| {
                    if (std.mem.eql(u8, value, name)) return true;
                }
            }
        }
        return false;
    }

    pub fn externalParamNamesFor(self: *const Linker, external_name: []const u8) ?ExternalParamNames {
        return self.external_param_names.get(external_name);
    }

    fn hasIncludedCjsRuntime(self: *const Linker) bool {
        var runtime_it = self.graph.modulesIterator();
        while (runtime_it.next()) |m| {
            if (m.wrap_kind != .cjs) continue;
            if (self.tree_shaker_active and !m.is_included) continue;
            return true;
        }
        return false;
    }

    fn addCjsRuntimeNameOwner(self: *Linker, name_to_owners: *NameToOwnersMap) !void {
        try self.prepareCjsRuntimeName();
        if (self.cjs_factory_runtime_name != null or !self.hasIncludedCjsRuntime()) return;
        const symbol_id = self.cjs_factory_runtime_symbol_id orelse return;
        const module_index = @backingInt(symbol_id.module);
        const owner_module = self.getModule(module_index) orelse return;
        const base = if (self.minify_whitespace) rt_names.NAMES.CJS_FACTORY_MIN else "__commonJS";
        try self.addNameOwner(name_to_owners, base, .{
            .module_index = module_index,
            .exec_index = 0,
            .path = owner_module.path,
            .symbol_id = symbol_id,
            .preserve_preferred_spelling = true,
        });
    }

    pub fn cjsFactoryRuntimeName(self: *const Linker) ![]const u8 {
        // HMR emits a template that can observe a CJS factory even in an
        // ESM-only graph. Keep the optional template reference available, but
        // require exact identity whenever an actual CJS wrapper is emitted.
        if (!self.hasIncludedCjsRuntime()) {
            return self.cjs_factory_runtime_name orelse if (self.minify_whitespace)
                rt_names.NAMES.CJS_FACTORY_MIN
            else
                "__commonJS";
        }
        const symbol_id = self.cjs_factory_runtime_symbol_id orelse return error.CjsRuntimeFactoryIdentityMissing;
        if (self.rename_table.get(symbol_id)) |name| return name;
        return self.cjs_factory_runtime_name orelse error.CjsRuntimeFactoryNameMissing;
    }

    /// Resolve the graph-level binary helper name from its exact synthetic SID.
    /// A semantic graph missing the identity or its rename entry is an invariant
    /// failure; only fully semantic-less asset graphs use the fixed-name fallback.
    pub fn toBinaryRuntimeName(self: *const Linker) ![]const u8 {
        const symbol_id = try self.resolveToBinaryRuntimeSymbolId();
        if (symbol_id) |id| {
            if (self.rename_table.get(id)) |name| return name;
            if (self.to_binary_runtime_name) |name| return name;
            return error.ToBinaryRuntimeNameMissing;
        }
        var semantic_it = self.graph.modulesIterator();
        while (semantic_it.next()) |module| {
            if (module.semantic != null) return error.ToBinaryRuntimeIdentityMissing;
        }
        if (self.to_binary_runtime_name) |name| return name;
        return rt_names.helperName("__toBinary", self.minify_whitespace);
    }

    /// Select one graph-wide spelling before split/preserve-modules chunks run
    /// independent rename passes. Single-bundle builds leave the SID in the
    /// normal NameToOwnersMap pass.
    pub fn prepareToBinaryRuntimeName(self: *Linker) !void {
        if (!self.hasIncludedToBinaryRuntime()) return;

        const symbol_id = try self.resolveToBinaryRuntimeSymbolId();
        if (symbol_id) |id| {
            self.to_binary_runtime_symbol_id = id;
        } else if (self.hasSemanticRuntimeGraph()) {
            return error.ToBinaryRuntimeIdentityMissing;
        }
        if (self.to_binary_runtime_name != null) return;

        const base = rt_names.helperName("__toBinary", self.minify_whitespace);
        if (symbol_id) |exact_id| {
            self.to_binary_runtime_name = try self.calculateGraphWideRuntimeHelperName(exact_id, base, null);
            return;
        }
        self.to_binary_runtime_name = try self.allocator.dupe(u8, base);
    }

    fn resolveToBinaryRuntimeSymbolId(self: *const Linker) !?bundler_symbol.SymbolID {
        var found: ?bundler_symbol.SymbolID = null;
        var modules = self.graph.modulesIterator();
        while (modules.next()) |module| {
            const inner = module.to_binary_runtime_symbol orelse continue;
            if (!isModuleRuntimeHelperSymbol(module, inner, "__toBinary"))
                return error.ToBinaryRuntimeIdentityInvalid;
            const candidate = bundler_symbol.SymbolID.make(module.index, @backingInt(inner));
            if (found) |existing| {
                if (!std.meta.eql(existing, candidate)) return error.ToBinaryRuntimeIdentityInvalid;
            } else {
                found = candidate;
            }
        }

        if (found) |exact_id| {
            if (self.to_binary_runtime_symbol_id) |cached| {
                if (std.meta.eql(cached, exact_id)) return cached;
            }
            return exact_id;
        }
        if (self.to_binary_runtime_symbol_id != null) return error.ToBinaryRuntimeIdentityInvalid;
        return null;
    }

    fn calculateGraphWideRuntimeHelperName(
        self: *Linker,
        symbol_id: bundler_symbol.SymbolID,
        base: []const u8,
        cross_chunk_export_name: ?[]const u8,
    ) ![]const u8 {
        if (self.names_restored) if (self.rename_table.get(symbol_id)) |restored| return self.allocator.dupe(u8, restored);
        // Only this new class helper requires static direct-eval name hygiene.
        // Compare the already selected provider SID with its real export edge;
        // do not broaden every helper's allocation policy.
        const owner = self.getModule(@backingInt(symbol_id.module)) orelse return error.BundlerRuntimeHelperOwnerMissing;
        const class_descriptor = std.mem.eql(u8, owner.path, @import("../../../runtime_helper_modules.zig").ID_PREFIX ++ "class-define-property") and
            owner.findLocalExportSemanticIndex("__classDefineProperty") == @as(?u32, @backingInt(symbol_id.inner));
        return self.calculateGraphWideRuntimeHelperNameImpl(symbol_id, base, cross_chunk_export_name, class_descriptor);
    }

    fn calculateGraphWideRuntimeHelperNameImpl(
        self: *Linker,
        symbol_id: bundler_symbol.SymbolID,
        base: []const u8,
        cross_chunk_export_name: ?[]const u8,
        avoid_dynamic_eval: bool,
    ) ![]const u8 {
        var eval_names = std.heap.ArenaAllocator.init(self.allocator);
        defer eval_names.deinit();
        const module_index = @backingInt(symbol_id.module);
        const owner_module = self.getModule(module_index) orelse return error.BundlerRuntimeHelperOwnerMissing;
        const previous_name = self.rename_table.get(symbol_id);
        if (previous_name) |name| _ = self.canonical_names_used.fetchRemove(name);
        errdefer if (previous_name) |name| self.canonical_names_used.put(self.allocator, name, {}) catch {};

        const like_helper = GraphSourceNames.startsLikeHelper(base);
        const shared = !avoid_dynamic_eval and like_helper and self.graph_source_names != null and
            (self.cross_chunk_global_names.count() == 0 or (self.graph_source_names.?.has_chunk_names and cross_chunk_export_name == null));
        var own_names: GraphSourceNames = .{ .every_name = !like_helper };
        defer own_names.deinit(self.allocator);
        const names = if (shared) &self.graph_source_names.? else &own_names;
        const is_new = names.all.count() == 0;
        if (is_new) try self.collectGraphSourceNames(names);
        if (!shared or (is_new and names.has_chunk_names)) try self.reserveLinkSpecificNames(names, symbol_id, cross_chunk_export_name, avoid_dynamic_eval, eval_names.allocator());

        // The helper's own declaration is not a collision with itself.
        var declarations: std.ArrayList([]const u8) = .empty;
        defer declarations.deinit(self.allocator);
        defer for (declarations.items) |name| names.all.putAssumeCapacity(name, {});
        if (owner_module.semantic) |sem| if (sem.scope_maps.len != 0) {
            var entries = sem.scope_maps[0].iterator();
            while (entries.next()) |entry| {
                if (entry.value_ptr.* != @backingInt(symbol_id.inner) or names.repeated.contains(entry.key_ptr.*) or !names.all.contains(entry.key_ptr.*)) continue;
                try declarations.append(self.allocator, entry.key_ptr.*);
                _ = names.all.remove(entry.key_ptr.*);
            }
        };
        std.mem.swap(std.StringHashMapUnmanaged(void), &self.reserved_globals, &names.all);
        defer std.mem.swap(std.StringHashMapUnmanaged(void), &self.reserved_globals, &names.all);

        var name_to_owners: NameToOwnersMap = .empty;
        defer {
            var owners_it = name_to_owners.valueIterator();
            while (owners_it.next()) |owners| owners.deinit(self.allocator);
            name_to_owners.deinit(self.allocator);
        }
        try self.addNameOwner(&name_to_owners, base, .{
            .module_index = module_index,
            .exec_index = owner_module.exec_index,
            .path = owner_module.path,
            .symbol_id = symbol_id,
            .preserve_preferred_spelling = true,
        });
        try self.calculateRenames(&name_to_owners, false);
        const selected = self.rename_table.get(symbol_id) orelse return error.BundlerRuntimeHelperNameMissing;
        return self.allocator.dupe(u8, selected);
    }

    /// Runtime callsites can be injected into nested expressions (for example
    /// dynamic-import rewrites). Avoid every source binding, not only
    /// module-scope declarations, so direct eval and nested shadowing keep
    /// observing the source binding.
    fn collectGraphSourceNames(self: *Linker, names: *GraphSourceNames) !void {
        for (self.global_identifiers) |name| {
            try names.add(self.allocator, name);
            try names.repeated.put(self.allocator, name, {});
        }
        // Few names of a file look like a helper, so the threads of the build pick them out.
        const Pick = struct {
            linker: *const Linker,
            picked: []std.ArrayList([]const u8),
            failed: module_workers.FirstError(std.mem.Allocator.Error) = .{},

            fn step(pick: *@This(), index: usize) void {
                pick.picked[index] = .empty;
                const module = pick.linker.getModule(@intCast(index)) orelse return;
                forEachSourceName(module, pick, index, add) catch |err| pick.failed.set(index, err);
            }

            fn add(pick: *@This(), index: usize, name: []const u8) std.mem.Allocator.Error!void {
                if (GraphSourceNames.startsLikeHelper(name)) try pick.picked[index].append(pick.linker.allocator, name);
            }
        };
        const threads = if (names.every_name) null else self.moduleWorkerIo();
        if (threads == null) {
            var modules = self.graph.modulesIterator();
            while (modules.next()) |module| try forEachSourceName(module, names, self.allocator, GraphSourceNames.add);
            return;
        }
        var pick: Pick = .{ .linker = self, .picked = try self.allocator.alloc(std.ArrayList([]const u8), self.graph.moduleCount()) };
        defer self.allocator.free(pick.picked);
        module_workers.forEach(threads, self.graph.runtime.parallelism(self.graph.max_threads), pick.picked.len, &pick, Pick.step);
        defer for (pick.picked) |*picked| picked.deinit(self.allocator);
        try pick.failed.check();
        for (pick.picked) |picked| for (picked.items) |name| try names.add(self.allocator, name);
    }

    /// The names that one file declares or reads from outside, and those of its wrapper.
    fn forEachSourceName(module: *const Module, context: anytype, argument: anytype, comptime add: anytype) !void {
        if (module.semantic) |*sem| {
            var unresolved = sem.unresolved_references.keyIterator();
            while (unresolved.next()) |name| try add(context, argument, name.*);
            for (sem.scope_maps) |*scope_map| {
                var scope_names = scope_map.keyIterator();
                while (scope_names.next()) |name| try add(context, argument, name.*);
            }
        }
        for ([_]?[]const u8{ module.getInitName(null), module.getExportsName(null), module.getRequireName(null) }) |wrapper| {
            if (wrapper) |name| try add(context, argument, name);
        }
    }

    /// Names that depend on the helper or the chunk being named, and so cannot
    /// be shared between helpers.
    fn reserveLinkSpecificNames(
        self: *Linker,
        names: *GraphSourceNames,
        symbol_id: bundler_symbol.SymbolID,
        cross_chunk_export_name: ?[]const u8,
        avoid_dynamic_eval: bool,
        eval_allocator: std.mem.Allocator,
    ) !void {
        var cross_chunk_names = self.cross_chunk_global_names.iterator();
        while (cross_chunk_names.next()) |module_entry| {
            var export_names = module_entry.value_ptr.iterator();
            while (export_names.next()) |export_entry| {
                if (module_entry.key_ptr.* == @backingInt(symbol_id.module)) {
                    if (cross_chunk_export_name) |current_export| {
                        if (std.mem.eql(u8, export_entry.key_ptr.*, current_export)) continue;
                    }
                }
                try names.add(self.allocator, export_entry.value_ptr.*);
                try names.repeated.put(self.allocator, export_entry.value_ptr.*, {});
            }
        }
        if (!avoid_dynamic_eval) return;
        var eval_names: std.StringHashMapUnmanaged(void) = .empty;
        var modules = self.graph.modulesIterator();
        while (modules.next()) |module| {
            const sem = module.semantic orelse continue;
            const ast = if (module.ast) |*value| value else continue;
            const EvalNames = struct { allocator: std.mem.Allocator, ast: *const Ast, scopes: []const @import("../../../semantic/scope.zig").Scope, semantic_editor: ?@import("../../../semantic/editor.zig").SemanticEditor = null };
            var source: EvalNames = .{ .allocator = eval_allocator, .ast = ast, .scopes = sem.scopes };
            try @import("../../../transformer/es_helpers.zig").collectDynamicEvalReservedNames(&source, &eval_names, eval_allocator);
        }
        var reserved = eval_names.keyIterator();
        while (reserved.next()) |name| {
            try names.add(self.allocator, name.*);
            try names.repeated.put(self.allocator, name.*, {});
        }
    }

    /// Cross-chunk runtime-helper names must be chosen before any chunk is emitted:
    /// each chunk clears its local rename table, while provider exports and consumer
    /// imports still need one shared SymbolId-derived public name. Reserve every source
    /// scope so direct eval and nested bindings keep their source-visible spellings.
    pub fn prepareCrossChunkRuntimeHelperNames(self: *Linker) !void {
        if (self.graph.interop_ast_provider) |provider| {
            // The same provider AST can be emitted in several chunk prologues.
            // Keep its names stable across each chunk's clearCanonicalNames().
            try self.selectInteropProviderNames(provider.module_index);
        }
        const helper_modules = @import("../../../runtime_helper_modules.zig");
        var seen: std.AutoHashMapUnmanaged(bundler_symbol.SymbolID, void) = .empty;
        defer seen.deinit(self.allocator);

        var modules = self.graph.modulesIterator();
        while (modules.next()) |m| {
            for (m.import_bindings) |ib| {
                if (!ib.is_helper) continue;
                const resolved = self.getResolvedBinding(m.index.toU32(), ib.local_span) orelse continue;
                const helper_module_index: u32 = @intCast(@backingInt(resolved.canonical.module_index));
                const helper_module = self.getModule(helper_module_index) orelse continue;
                if (!helper_modules.isVirtualId(helper_module.path)) continue;
                if (self.getCrossChunkGlobalName(helper_module_index, resolved.canonical.export_name) == null) continue;

                const export_local = self.getExportLocalName(helper_module_index, resolved.canonical.export_name) orelse resolved.canonical.export_name;
                const helper_inner = helper_module.findLocalExportSemanticIndex(resolved.canonical.export_name) orelse
                    return error.BundlerRuntimeHelperIdentityMissing;
                const helper_id = bundler_symbol.SymbolID.make(helper_module.index, helper_inner);
                const seen_entry = try seen.getOrPut(self.allocator, helper_id);
                if (seen_entry.found_existing) continue;
                seen_entry.value_ptr.* = {};

                const selected = try self.calculateGraphWideRuntimeHelperName(helper_id, export_local, resolved.canonical.export_name);
                errdefer self.allocator.free(selected);
                try self.putCrossChunkGlobalName(helper_module_index, resolved.canonical.export_name, selected);
            }
        }
    }

    fn reserveToBinaryRuntimeName(self: *Linker) !void {
        try self.prepareToBinaryRuntimeName();
        if (self.to_binary_runtime_name) |name| {
            try self.reserved_globals.put(self.allocator, name, {});
            if (self.to_binary_runtime_symbol_id) |symbol_id| {
                try self.assignSymbolCanonical(symbol_id, try self.allocator.dupe(u8, name));
            }
        }
    }

    fn hasIncludedToBinaryRuntime(self: *const Linker) bool {
        var modules = self.graph.modulesIterator();
        while (modules.next()) |m| {
            if (m.loader != .binary or m.source.len == 0) continue;
            if (self.tree_shaker_active and !m.is_included) continue;
            return true;
        }
        return false;
    }

    fn isModuleRuntimeHelperSymbol(module: *const Module, symbol_id: semantic_symbol.SymbolId, name: []const u8) bool {
        const semantic = module.semantic orelse return false;
        const raw: usize = @backingInt(symbol_id);
        if (raw >= semantic.symbols.items.len) return false;
        const symbol = semantic.symbols.items[raw];
        return symbol.synthetic_kind == .bundler_runtime_helper and
            symbol.kind == .variable_var and
            std.mem.eql(u8, symbol.synthetic_name, name);
    }

    /// Return the final names for lexical bindings in the raw CJS helper body.
    /// With no emitted CJS wrapper, return fixed names for optional HMR template
    /// references. When a wrapper is emitted, missing identities or mappings fail closed.
    pub fn cjsFactoryRuntimeInternalNames(self: *const Linker) !rt_names.CjsRuntimeInternalNames {
        if (!self.hasIncludedCjsRuntime()) return .{};
        const factory_id = self.cjs_factory_runtime_symbol_id orelse return error.CjsRuntimeFactoryIdentityMissing;
        const owner = self.getModule(@backingInt(factory_id.module)) orelse return error.CjsRuntimeFactoryOwnerMissing;
        const ids = owner.cjs_runtime_internal_symbols orelse return error.CjsRuntimeInternalSymbolsMissing;
        return .{
            .callback_parameter = self.rename_table.get(bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.callback_parameter))) orelse return error.CjsRuntimeInternalNameMissing,
            .module_parameter = self.rename_table.get(bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.module_parameter))) orelse return error.CjsRuntimeInternalNameMissing,
            .catch_parameter = self.rename_table.get(bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.catch_parameter))) orelse return error.CjsRuntimeInternalNameMissing,
            .require_function = self.rename_table.get(bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.require_function))) orelse return error.CjsRuntimeInternalNameMissing,
        };
    }

    fn restoreCjsRuntimeInternalNames(self: *Linker) !void {
        const factory_id = self.cjs_factory_runtime_symbol_id orelse return;
        const owner = self.getModule(@backingInt(factory_id.module)) orelse return error.CjsRuntimeFactoryOwnerMissing;
        const ids = owner.cjs_runtime_internal_symbols orelse return error.CjsRuntimeInternalSymbolsMissing;
        const names: rt_names.CjsRuntimeInternalNames = .{};
        try self.rename_table.put(self.allocator, bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.callback_parameter)), names.callback_parameter);
        try self.rename_table.put(self.allocator, bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.module_parameter)), names.module_parameter);
        try self.rename_table.put(self.allocator, bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.catch_parameter)), names.catch_parameter);
        try self.rename_table.put(self.allocator, bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.require_function)), names.require_function);
    }

    /// Recover helper-local IDs and fixed output names after a cached rename
    /// reuse, where a fresh Linker may not have run `prepareCjsRuntimeName`.
    pub fn prepareCjsRuntimeInternalNames(self: *Linker) !void {
        if (self.cjs_factory_runtime_symbol_id) |cached| {
            const owner = self.getModule(@backingInt(cached.module));
            const semantic = if (owner) |module| module.semantic else null;
            const raw: usize = @backingInt(cached.inner);
            const current = if (owner) |module| module.cjs_runtime_factory_symbol else null;
            const valid = if (semantic) |sem|
                raw < sem.symbols.items.len and
                    sem.symbols.items[raw].synthetic_kind == .cjs_runtime_factory and
                    current == cached.inner
            else
                false;
            if (!valid) self.cjs_factory_runtime_symbol_id = null;
        }
        if (self.cjs_factory_runtime_symbol_id == null) {
            var module_it = self.graph.modulesIterator();
            while (module_it.next()) |module| {
                const sem = module.semantic orelse continue;
                const cached_symbol_id: ?semantic_symbol.SymbolId = blk: {
                    if (module.cjs_runtime_factory_symbol) |existing| {
                        const raw: usize = @backingInt(existing);
                        if (raw < sem.symbols.items.len and sem.symbols.items[raw].synthetic_kind == .cjs_runtime_factory) break :blk existing;
                    }
                    break :blk null;
                };
                const symbol_id = cached_symbol_id orelse if (module.wrap_kind == .cjs)
                    (findCjsRuntimeFactorySymbol(&sem) orelse continue)
                else
                    continue;
                self.cjs_factory_runtime_symbol_id = bundler_symbol.SymbolID.make(module.index, @backingInt(symbol_id));
                break;
            }
        }
        if (self.cjs_factory_runtime_symbol_id) |factory_id| {
            const owner = self.moduleAtMut(@backingInt(factory_id.module)) orelse return error.CjsRuntimeFactoryOwnerMissing;
            const sem = if (owner.semantic) |*value| value else return error.CjsRuntimeInternalSymbolsMissing;
            if (sem.runtime_identities) |snapshot| {
                const ids = snapshot.cjs_internal orelse return error.CjsRuntimeInternalSymbolsMissing;
                if (!std.meta.eql(owner.cjs_runtime_internal_symbols, ids)) owner.cjs_runtime_internal_symbols = ids;
            }
            var internal_ids_valid = false;
            if (owner.cjs_runtime_internal_symbols) |ids| {
                const names: rt_names.CjsRuntimeInternalNames = .{};
                internal_ids_valid = isCjsRuntimeInternalSymbol(sem, ids.callback_parameter, names.callback_parameter, .parameter) and
                    isCjsRuntimeInternalSymbol(sem, ids.module_parameter, names.module_parameter, .parameter) and
                    isCjsRuntimeInternalSymbol(sem, ids.catch_parameter, names.catch_parameter, .catch_binding) and
                    isCjsRuntimeInternalSymbol(sem, ids.require_function, names.require_function, .function_decl);
            }
            if (!internal_ids_valid) {
                return error.CjsRuntimeInternalSymbolsMissing;
            }
        }
        try self.restoreCjsRuntimeInternalNames();
    }

    fn findCjsRuntimeFactorySymbol(sem: *const ModuleSemanticData) ?semantic_symbol.SymbolId {
        const snapshot = sem.runtime_identities orelse return null;
        const id = snapshot.cjs_factory orelse return null;
        const raw = @backingInt(id);
        if (raw >= sem.symbols.items.len or sem.symbols.items[raw].synthetic_kind != .cjs_runtime_factory) return null;
        return id;
    }

    fn isCjsRuntimeInternalSymbol(
        sem: *const ModuleSemanticData,
        symbol_id: semantic_symbol.SymbolId,
        name: []const u8,
        kind: semantic_symbol.SymbolKind,
    ) bool {
        const raw: usize = @backingInt(symbol_id);
        if (raw >= sem.symbols.items.len) return false;
        const symbol = sem.symbols.items[raw];
        return symbol.synthetic_kind == .cjs_runtime_internal_local and
            symbol.kind == kind and std.mem.eql(u8, symbol.synthetic_name, name);
    }

    /// The Module-owned producer ID is authoritative. The Linker copy is only
    /// a per-pass cache and must match that ID; never reconstruct either one
    /// from a synthetic spelling after semantic reanalysis.
    fn resolveEsmFactoryRuntimeSymbolId(self: *const Linker) !?bundler_symbol.SymbolID {
        var found: ?bundler_symbol.SymbolID = null;
        var modules = self.graph.modulesIterator();
        while (modules.next()) |module| {
            const inner = module.esm_runtime_factory_symbol orelse continue;
            if (!isModuleRuntimeHelperSymbol(module, inner, "__esm"))
                return error.EsmRuntimeFactoryIdentityInvalid;
            const candidate = bundler_symbol.SymbolID.make(module.index, @backingInt(inner));
            if (found) |existing| {
                if (!std.meta.eql(existing, candidate)) return error.EsmRuntimeFactoryIdentityInvalid;
            } else {
                found = candidate;
            }
        }

        if (found) |exact_id| {
            if (self.esm_factory_runtime_symbol_id) |cached| {
                if (std.meta.eql(cached, exact_id)) return cached;
            }
            return exact_id;
        }
        if (self.esm_factory_runtime_symbol_id != null) return error.EsmRuntimeFactoryIdentityInvalid;
        return null;
    }

    /// Resolve the graph-level ESM factory name from its exact synthetic SID.
    /// Fully semantic-less graphs retain the historical string fallback.
    pub fn esmFactoryRuntimeName(self: *const Linker) ![]const u8 {
        if (!self.hasIncludedEsmRuntime()) {
            return self.esm_factory_runtime_name orelse if (self.minify_whitespace)
                rt_names.NAMES.ESM_FACTORY_MIN
            else
                "__esm";
        }
        const symbol_id = try self.resolveEsmFactoryRuntimeSymbolId();
        if (symbol_id) |id| {
            if (self.rename_table.get(id)) |name| return name;
            if (self.esm_factory_runtime_name) |name| return name;
            return error.EsmRuntimeFactoryNameMissing;
        }
        var semantic_it = self.graph.modulesIterator();
        while (semantic_it.next()) |module| {
            if (module.semantic != null) return error.EsmRuntimeFactoryIdentityMissing;
        }
        if (self.esm_factory_runtime_name) |name| return name;
        return if (self.minify_whitespace) rt_names.NAMES.ESM_FACTORY_MIN else "__esm";
    }

    /// Select a graph-wide ESM factory name before chunk helper preambles emit.
    pub fn prepareEsmRuntimeName(self: *Linker) !void {
        if (self.esm_factory_runtime_name != null) {
            if (self.hasIncludedEsmRuntime()) {
                self.esm_factory_runtime_symbol_id = try self.resolveEsmFactoryRuntimeSymbolId();
                if (self.esm_factory_runtime_symbol_id == null and self.hasSemanticRuntimeGraph())
                    return error.EsmRuntimeFactoryIdentityMissing;
            }
            try self.prepareEsmRuntimeInternalNames();
            return;
        }
        if (!self.hasIncludedEsmRuntime()) return;

        const base = rt_names.helperName("__esm", self.minify_whitespace);
        self.esm_factory_runtime_symbol_id = try self.resolveEsmFactoryRuntimeSymbolId();
        if (self.esm_factory_runtime_symbol_id) |symbol_id| {
            self.esm_factory_runtime_name = try self.calculateGraphWideRuntimeHelperName(symbol_id, base, null);
            try self.prepareEsmRuntimeInternalNames();
            return;
        }
        if (self.hasSemanticRuntimeGraph()) return error.EsmRuntimeFactoryIdentityMissing;
        self.esm_factory_runtime_name = try self.allocRuntimeFactoryName(base);
        try self.prepareEsmRuntimeInternalNames();
    }

    fn reserveEsmRuntimeName(self: *Linker) !void {
        try self.prepareEsmRuntimeName();
        if (self.esm_factory_runtime_name) |name| {
            try self.reserved_globals.put(self.allocator, name, {});
            if (self.esm_factory_runtime_symbol_id) |symbol_id| {
                try self.assignSymbolCanonical(symbol_id, try self.allocator.dupe(u8, name));
            }
        }
    }

    /// Return the final names for lexical bindings in the raw ESM helper body.
    /// Recover missing per-pass mappings from exact typed rows; graphs with no
    /// semantic owner retain the fixed template spellings.
    pub fn esmFactoryRuntimeInternalNames(self: *const Linker) !rt_names.EsmRuntimeInternalNames {
        if (!self.hasIncludedEsmRuntime()) return .{};
        // Chunk/dev emitters can arrive here after a rename-table reset that
        // did not pass through the ordinary rename preparation path. Restore
        // names from the exact semantic rows before giving them to the raw
        // runtime-template emitter.
        try @constCast(self).prepareEsmRuntimeInternalNames();
        const factory_id = self.esm_factory_runtime_symbol_id orelse {
            var module_it = self.graph.modulesIterator();
            while (module_it.next()) |module| {
                if (module.semantic != null) return error.EsmRuntimeFactoryIdentityMissing;
            }
            return .{};
        };
        const owner = self.getModule(@backingInt(factory_id.module)) orelse return error.EsmRuntimeFactoryOwnerMissing;
        const ids = owner.esm_runtime_internal_symbols orelse return error.EsmRuntimeInternalSymbolsMissing;
        return .{
            .factory_parameter = self.rename_table.get(bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.factory_parameter))) orelse return error.EsmRuntimeInternalNameMissing,
            .result_parameter = self.rename_table.get(bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.result_parameter))) orelse return error.EsmRuntimeInternalNameMissing,
            .catch_parameter = self.rename_table.get(bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.catch_parameter))) orelse return error.EsmRuntimeInternalNameMissing,
            .init_function = self.rename_table.get(bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.init_function))) orelse return error.EsmRuntimeInternalNameMissing,
            .factory_local = self.rename_table.get(bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.factory_local))) orelse return error.EsmRuntimeInternalNameMissing,
        };
    }

    fn restoreEsmRuntimeInternalNames(self: *Linker) !void {
        const factory_id = self.esm_factory_runtime_symbol_id orelse return;
        const owner = self.getModule(@backingInt(factory_id.module)) orelse return error.EsmRuntimeFactoryOwnerMissing;
        const ids = owner.esm_runtime_internal_symbols orelse return error.EsmRuntimeInternalSymbolsMissing;
        const names: rt_names.EsmRuntimeInternalNames = .{};
        try self.rename_table.put(self.allocator, bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.factory_parameter)), names.factory_parameter);
        try self.rename_table.put(self.allocator, bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.result_parameter)), names.result_parameter);
        try self.rename_table.put(self.allocator, bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.catch_parameter)), names.catch_parameter);
        try self.rename_table.put(self.allocator, bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.init_function)), names.init_function);
        try self.rename_table.put(self.allocator, bundler_symbol.SymbolID.make(factory_id.module, @backingInt(ids.factory_local)), names.factory_local);
    }

    /// Recover cached ESM helper-local IDs, then restore their fixed spellings
    /// after a rename-table reset (for example each split chunk pass).
    pub fn prepareEsmRuntimeInternalNames(self: *Linker) !void {
        if (!self.hasIncludedEsmRuntime()) return;

        self.esm_factory_runtime_symbol_id = try self.resolveEsmFactoryRuntimeSymbolId();

        const factory_id = self.esm_factory_runtime_symbol_id orelse {
            if (self.hasSemanticRuntimeGraph()) return error.EsmRuntimeFactoryIdentityMissing;
            return;
        };
        const owner = self.moduleAtMut(@backingInt(factory_id.module)) orelse return error.EsmRuntimeFactoryOwnerMissing;
        const sem = if (owner.semantic) |*value| value else return error.EsmRuntimeInternalSymbolsMissing;
        if (sem.runtime_identities) |snapshot| {
            const ids = snapshot.esm_internal orelse return error.EsmRuntimeInternalSymbolsMissing;
            if (!std.meta.eql(owner.esm_runtime_internal_symbols, ids)) owner.esm_runtime_internal_symbols = ids;
        }
        var ids_valid = false;
        if (owner.esm_runtime_internal_symbols) |ids| {
            const names: rt_names.EsmRuntimeInternalNames = .{};
            ids_valid = isEsmRuntimeInternalSymbol(sem, ids.factory_parameter, names.factory_parameter, .parameter) and
                isEsmRuntimeInternalSymbol(sem, ids.result_parameter, names.result_parameter, .parameter) and
                isEsmRuntimeInternalSymbol(sem, ids.catch_parameter, names.catch_parameter, .catch_binding) and
                isEsmRuntimeInternalSymbol(sem, ids.init_function, names.init_function, .function_decl) and
                isEsmRuntimeInternalSymbol(sem, ids.factory_local, names.factory_local, .variable_var);
        }
        if (!ids_valid) {
            return error.EsmRuntimeInternalSymbolsMissing;
        }
        try self.restoreEsmRuntimeInternalNames();
    }

    fn hasSemanticRuntimeGraph(self: *const Linker) bool {
        var modules = self.graph.modulesIterator();
        while (modules.next()) |module| {
            if (module.semantic != null) return true;
        }
        return false;
    }

    fn isEsmRuntimeInternalSymbol(
        sem: *const ModuleSemanticData,
        symbol_id: semantic_symbol.SymbolId,
        name: []const u8,
        kind: semantic_symbol.SymbolKind,
    ) bool {
        const raw: usize = @backingInt(symbol_id);
        if (raw >= sem.symbols.items.len) return false;
        const symbol = sem.symbols.items[raw];
        return symbol.synthetic_kind == .esm_runtime_internal_local and
            symbol.kind == kind and std.mem.eql(u8, symbol.synthetic_name, name);
    }

    const ESM_INTEROP_INTERNAL_ROWS = @import("../graph/module.zig").ESM_INTEROP_INTERNAL_ROWS;

    fn validEsmInteropRuntimeHelperSymbol(
        symbol_id: semantic_symbol.SymbolId,
        symbols: []const semantic_symbol.Symbol,
        helper: rt_names.EsmInteropRuntimeHelper,
    ) bool {
        if (symbol_id.isNone()) return false;
        const raw: usize = @backingInt(symbol_id);
        if (raw >= symbols.len) return false;
        const symbol = symbols[raw];
        return symbol.synthetic_kind == .bundler_runtime_helper and
            symbol.kind == .variable_var and
            std.mem.eql(u8, symbol.synthetic_name, rt_names.esmInteropRuntimeHelperBaseName(helper));
    }

    fn createEsmInteropRuntimeHelperSymbols(
        arena: std.mem.Allocator,
        semantic: *ModuleSemanticData,
    ) !EsmInteropRuntimeHelperSymbolIds {
        const rows_to_append: usize = rt_names.ESM_INTEROP_RUNTIME_HELPERS.len;
        const max_symbol_count: usize = std.math.maxInt(u32);
        if (semantic.symbols.items.len > max_symbol_count - rows_to_append)
            return error.RuntimeHelperSymbolTableOverflow;
        const start_len = semantic.symbols.items.len;
        errdefer semantic.symbols.items.len = start_len;

        var ids: EsmInteropRuntimeHelperSymbolIds = undefined;
        inline for (rt_names.ESM_INTEROP_RUNTIME_HELPERS) |helper| {
            const inner = try semantic_symbol.extendSymbol(
                arena,
                &semantic.symbols,
                .variable_var,
                .bundler_runtime_helper,
                rt_names.esmInteropRuntimeHelperBaseName(helper),
                Span.EMPTY,
            );
            @field(ids, @tagName(helper)) = inner;
        }
        return ids;
    }

    /// Runtime prelude demand and import emission use the same exact binding
    /// liveness. An unused import still evaluates its source, without creating
    /// an interop namespace value.
    pub fn isInteropImportLive(self: *const Linker, module: *const Module, binding: ImportBinding) bool {
        if (self.graph.interop_ast_provider == null) return true;
        if (binding.source_type_only == true) return false;
        // The liveness queries consume a scalar SID. Derive its identity from
        // the producer-owned source node so a missing cache does not force an
        // unused interop helper import to stay live; contradictory cached refs
        // remain conservative and cannot hide a real import use.
        const identity = module.checkedImportBindingIdentity(binding) catch return true;
        if (self.reachability) |shaker| return shaker.isImportSymbolLive(module.index.toU32(), identity.symbol);
        if (identity.symbol.moduleIndex() != module.index) return true;
        const id = identity.symbol.semanticIndex() orelse return true;
        const semantic = module.semantic orelse return true;
        if (id >= semantic.symbols.items.len) return true;
        const infos = module.prebuilt_stmt_info orelse return true;
        const ast = module.ast orelse return true;
        for (infos.referencingStmts(id)) |statement| {
            if (statement >= infos.stmts.len) return true;
            const node = infos.stmts[statement].node_idx;
            if (node >= ast.nodes.items.len or ast.nodes.items[node].tag != .import_declaration) return true;
        }
        return false;
    }

    /// Resolve all raw ESM interop helper bindings from graph-level synthetic
    /// SymbolIDs. Fully semantic-less graphs retain the canonical template
    /// names; a semantic graph must have a parse-backed owner for every helper.
    pub fn esmInteropRuntimeNames(self: *const Linker) !rt_names.EsmInteropRuntimeNames {
        if (self.graph.interop_ast_provider != null) return @import("../emission/runtime/runtime_interop_ast.zig").outputNames(self.graph, &self.rename_table);
        const mutable = @constCast(self);
        if (mutable.esm_interop_runtime_names == null) try mutable.prepareEsmInteropRuntimeNames();
        return mutable.esm_interop_runtime_names orelse return error.EsmInteropRuntimeNamesMissing;
    }

    pub fn esmInteropRuntimeHelperName(self: *const Linker, helper: rt_names.EsmInteropRuntimeHelper) ![]const u8 {
        const names = try self.esmInteropRuntimeNames();
        return names.get(helper);
    }

    pub fn currentEsmInteropRuntimeNames(self: *const Linker) WrapperNameError!rt_names.EsmInteropRuntimeNames {
        if (self.graph.interop_ast_provider == null and self.graph.path_to_module.contains(@import("../../../runtime_helper_modules.zig").interopId(.wrapped))) return error.MissingWrapperSymbol;
        if (self.graph.interop_ast_provider != null) return @import("../emission/runtime/runtime_interop_ast.zig").outputNames(self.graph, &self.rename_table) catch return error.MissingWrapperSymbol;
        return self.esm_interop_runtime_names orelse rt_names.defaultEsmInteropRuntimeNames(self.minify_whitespace);
    }

    /// Return exact output spellings for lexical locals in raw ESM interop
    /// helper templates. A semantic graph must recover every output-owned ID;
    /// only fully semantic-less low-level callers use fixed template names.
    pub fn esmInteropRuntimeInternalNames(self: *const Linker) !rt_names.EsmInteropRuntimeInternalNames {
        var facts: ChunkRenameFacts = .{};
        return self.esmInteropRuntimeInternalNamesForChunk(&facts);
    }

    pub fn esmInteropRuntimeInternalNamesForChunk(self: *const Linker, facts: *ChunkRenameFacts) !rt_names.EsmInteropRuntimeInternalNames {
        const mutable = @constCast(self);
        try mutable.prepareChunkInteropNames(facts);
        const owner_index = mutable.esm_interop_runtime_internal_owner orelse {
            var modules = self.graph.modulesIterator();
            while (modules.next()) |module| {
                if (module.semantic != null) return error.EsmInteropRuntimeInternalIdentityMissing;
            }
            return .{};
        };
        const owner = self.getModule(@backingInt(owner_index)) orelse return error.EsmInteropRuntimeInternalOwnerMissing;
        const ids = owner.esm_interop_runtime_internal_symbols orelse return error.EsmInteropRuntimeInternalSymbolsMissing;
        return .{
            .copy_props_to = self.esmInteropInternalName(owner_index, ids.copy_props_to) orelse return error.EsmInteropRuntimeInternalNameMissing,
            .copy_props_from = self.esmInteropInternalName(owner_index, ids.copy_props_from) orelse return error.EsmInteropRuntimeInternalNameMissing,
            .copy_props_desc = self.esmInteropInternalName(owner_index, ids.copy_props_desc) orelse return error.EsmInteropRuntimeInternalNameMissing,
            .copy_props_keys = self.esmInteropInternalName(owner_index, ids.copy_props_keys) orelse return error.EsmInteropRuntimeInternalNameMissing,
            .copy_props_index = self.esmInteropInternalName(owner_index, ids.copy_props_index) orelse return error.EsmInteropRuntimeInternalNameMissing,
            .copy_props_key = self.esmInteropInternalName(owner_index, ids.copy_props_key) orelse return error.EsmInteropRuntimeInternalNameMissing,
            .copy_props_closure_key = self.esmInteropInternalName(owner_index, ids.copy_props_closure_key) orelse return error.EsmInteropRuntimeInternalNameMissing,
            .to_esm_module = self.esmInteropInternalName(owner_index, ids.to_esm_module) orelse return error.EsmInteropRuntimeInternalNameMissing,
            .to_esm_node_mode = self.esmInteropInternalName(owner_index, ids.to_esm_node_mode) orelse return error.EsmInteropRuntimeInternalNameMissing,
            .to_esm_target = self.esmInteropInternalName(owner_index, ids.to_esm_target) orelse return error.EsmInteropRuntimeInternalNameMissing,
            .export_target = self.esmInteropInternalName(owner_index, ids.export_target) orelse return error.EsmInteropRuntimeInternalNameMissing,
            .export_all = self.esmInteropInternalName(owner_index, ids.export_all) orelse return error.EsmInteropRuntimeInternalNameMissing,
            .export_name = self.esmInteropInternalName(owner_index, ids.export_name) orelse return error.EsmInteropRuntimeInternalNameMissing,
            .to_common_js_module = self.esmInteropInternalName(owner_index, ids.to_common_js_module) orelse return error.EsmInteropRuntimeInternalNameMissing,
        };
    }

    fn esmInteropInternalName(self: *const Linker, owner_index: ModuleIndex, inner: semantic_symbol.SymbolId) ?[]const u8 {
        return self.rename_table.get(bundler_symbol.SymbolID.make(owner_index, @backingInt(inner)));
    }

    pub fn hmrRuntimeInternalNames(self: *const Linker) !rt_names.HmrRuntimeInternalNames {
        const mutable = @constCast(self);
        // Low-level emitter tests may enable HMR on EmitOptions while using a
        // linker that has no dev graph state. Preserve the canonical template
        // fallback for that legacy caller shape.
        if (!mutable.dev_mode and mutable.hmr_runtime_internal_names == null) return .{};
        try mutable.ensureHmrRuntimeInternalNames();
        return mutable.hmr_runtime_internal_names orelse return error.HmrRuntimeInternalNamesMissing;
    }

    /// `prepareHmrRuntimeInternalNames` for callers that run once per emitted
    /// module. That function reads every symbol of the graph, which is fixed by
    /// then; only the owner's own rows can still have lost their names.
    pub fn ensureHmrRuntimeInternalNames(self: *Linker) !void {
        if (!self.dev_mode) return;
        if (self.hmr_runtime_internal_names_owned) return self.restoreHmrRuntimeInternalNames();
        try self.prepareHmrRuntimeInternalNames();
    }

    /// Current selected names for synchronous output helpers. Emit entry points
    /// prepare this cache before building metadata or chunks.
    pub fn currentHmrRuntimeInternalNames(self: *const Linker) rt_names.HmrRuntimeInternalNames {
        return self.hmr_runtime_internal_names orelse .{};
    }

    /// Raw HMR templates declare locals in the output bundle's shared scope.
    /// Give each declaration an exact graph SymbolId and choose its output name
    /// against every source scope, unresolved global, and other generated name.
    pub fn prepareHmrRuntimeInternalNames(self: *Linker) !void {
        if (!self.dev_mode) return;

        var semantic_owner: ?ModuleIndex = null;
        var parse_backed_anchor: ?ModuleIndex = null;
        var has_semantic_module = false;
        var modules = self.graph.modulesIterator();
        while (modules.next()) |module| {
            const sem = module.semantic orelse continue;
            has_semantic_module = true;
            if (module.parse_arena != null and parse_backed_anchor == null) parse_backed_anchor = module.index;
            const canonical = if (sem.runtime_identities) |roles| roles.hmr_internal else null;
            if (canonical == null) {
                // A kept module was already checked by the build that installed it.
                const kept = if (self.graph.changed_emit_paths) |changed| !changed.contains(module.path) else false;
                if (module.hmr_runtime_internal_symbols != null or
                    (!kept and @import("../graph/module.zig").hasHmrRuntimeRows(sem.symbols.items)))
                    return error.HmrRuntimeInternalSymbolsMissing;
                continue;
            }
            if (!@import("../graph/module.zig").validHmrRuntimeIds(canonical.?, sem.symbols.items))
                return error.HmrRuntimeInternalSymbolsInvalid;
            if (semantic_owner) |existing| {
                if (existing != module.index) return error.HmrRuntimeInternalOwnerAmbiguous;
            } else {
                semantic_owner = module.index;
            }
        }

        if (!has_semantic_module) {
            if (self.hmr_runtime_internal_names == null) self.hmr_runtime_internal_names = .{};
            return;
        }

        const owner_index = semantic_owner orelse parse_backed_anchor orelse return error.HmrRuntimeInternalOwnerMissing;
        var owner = self.moduleAtMut(@backingInt(owner_index)) orelse return error.HmrRuntimeInternalOwnerMissing;
        const sem = if (owner.semantic) |*value| value else return error.HmrRuntimeInternalSymbolsMissing;
        const arena = if (owner.parse_arena) |value| value.allocator() else return error.HmrRuntimeInternalOwnerMissing;
        const roles = try sem.ensureRuntimeIdentities(arena);
        const ids = if (roles.hmr_internal) |existing| existing else blk: {
            // A live Linker cannot lose its producer record and silently
            // allocate a replacement group. A graphless default has no owner.
            if (self.hmr_runtime_internal_names_owned or self.hmr_runtime_internal_owner != null)
                return error.HmrRuntimeInternalSymbolsMissing;
            const start_len = sem.symbols.items.len;
            errdefer sem.symbols.items.len = start_len;
            var created: [HMR_RUNTIME_INTERNAL_ROWS.len]?semantic_symbol.SymbolId = @splat(null);
            inline for (HMR_RUNTIME_INTERNAL_ROWS, 0..) |row, index| {
                created[index] = try semantic_symbol.extendSymbol(arena, &sem.symbols, row.kind, .hmr_runtime_internal_local, row.identity, Span.EMPTY);
            }
            const complete = hmrRuntimeIdsFromCreatedSlots(created);
            roles.hmr_internal = complete;
            break :blk complete;
        };
        if (!@import("../graph/module.zig").validHmrRuntimeIds(ids, sem.symbols.items)) return error.HmrRuntimeInternalSymbolsInvalid;
        owner.hmr_runtime_internal_symbols = ids;
        self.hmr_runtime_internal_owner = owner_index;

        if (self.hmr_runtime_internal_names_owned) {
            try self.restoreHmrRuntimeInternalNames();
            return;
        }

        var names: rt_names.HmrRuntimeInternalNames = .{};
        var selected_names: [HMR_RUNTIME_INTERNAL_ROWS.len]?[]const u8 = @splat(null);
        errdefer for (selected_names) |selected| if (selected) |name| self.allocator.free(name);
        inline for (HMR_RUNTIME_INTERNAL_ROWS, 0..) |row, row_index| {
            const inner = @field(ids, row.field_name);
            const symbol_id = bundler_symbol.SymbolID.make(owner_index, @backingInt(inner));
            const selected = try self.calculateGraphWideRuntimeHelperName(symbol_id, row.emitted_name, null);
            selected_names[row_index] = selected;
            @field(names, row.field_name) = selected;
        }
        self.hmr_runtime_internal_names = names;
        self.hmr_runtime_internal_names_owned = true;
    }

    fn restoreHmrRuntimeInternalNames(self: *Linker) !void {
        const owner_index = self.hmr_runtime_internal_owner orelse return error.HmrRuntimeInternalOwnerMissing;
        const owner = self.getModule(@backingInt(owner_index)) orelse return error.HmrRuntimeInternalOwnerMissing;
        const sem = owner.semantic orelse return error.HmrRuntimeInternalSymbolsMissing;
        const ids = (sem.runtime_identities orelse return error.HmrRuntimeInternalSymbolsMissing).hmr_internal orelse return error.HmrRuntimeInternalSymbolsMissing;
        if (!@import("../graph/module.zig").validHmrRuntimeIds(ids, sem.symbols.items)) return error.HmrRuntimeInternalSymbolsInvalid;
        const names = self.hmr_runtime_internal_names orelse return error.HmrRuntimeInternalNamesMissing;
        inline for (HMR_RUNTIME_INTERNAL_ROWS) |row| {
            const inner = @field(ids, row.field_name);
            const symbol_id = bundler_symbol.SymbolID.make(owner_index, @backingInt(inner));
            const selected = @field(names, row.field_name);
            const already_assigned = if (self.rename_table.get(symbol_id)) |current|
                std.mem.eql(u8, current, selected)
            else
                false;
            if (!already_assigned) {
                try self.assignSymbolCanonical(symbol_id, try self.allocator.dupe(u8, selected));
            }
        }
    }

    fn reserveHmrRuntimeInternalNames(self: *Linker) !void {
        try self.prepareHmrRuntimeInternalNames();
        const names = self.hmr_runtime_internal_names orelse return error.HmrRuntimeInternalNamesMissing;
        inline for (@typeInfo(rt_names.HmrRuntimeInternalNames).@"struct".field_names) |name| {
            try self.reserved_globals.put(self.allocator, @field(names, name), {});
        }
    }

    fn hmrRuntimeIdsFromCreatedSlots(ids: [HMR_RUNTIME_INTERNAL_ROWS.len]?semantic_symbol.SymbolId) @import("../graph/module.zig").HmrRuntimeInternalSymbolIds {
        return .{
            .global = ids[0] orelse unreachable,
            .modules = ids[1] orelse unreachable,
            .hot_callbacks = ids[2] orelse unreachable,
            .hot_data = ids[3] orelse unreachable,
            .schedule = ids[4] orelse unreachable,
            .reload = ids[5] orelse unreachable,
            .resolve_refresh = ids[6] orelse unreachable,
            .refresh_boundary = ids[7] orelse unreachable,
            .refresh_timer = ids[8] orelse unreachable,
            .enqueue_update = ids[9] orelse unreachable,
            .make_hot = ids[10] orelse unreachable,
            .original_commonjs = ids[11] orelse unreachable,
            .original_esm = ids[12] orelse unreachable,
            .apply_update = ids[13] orelse unreachable,
            .module_function = ids[14] orelse unreachable,
            .run_module = ids[15] orelse unreachable,
        };
    }

    pub fn prepareEsmInteropRuntimeNames(self: *Linker) !void {
        var facts: ChunkRenameFacts = .{};
        return self.prepareChunkInteropNames(&facts);
    }

    fn prepareChunkInteropNames(self: *Linker, facts: *ChunkRenameFacts) !void {
        if (self.graph.interop_ast_provider == null and self.graph.path_to_module.contains(@import("../../../runtime_helper_modules.zig").interopId(.wrapped))) return error.InvalidInteropIdentity;
        if (self.graph.interop_ast_provider != null) {
            _ = try @import("../emission/runtime/runtime_interop_ast.zig").resolveBindings(self.graph);
            return;
        }
        errdefer facts.raw_interop_owner = null;
        const owner_index = facts.raw_interop_owner orelse try self.findRawInteropOwner() orelse {
            if (self.esm_interop_runtime_names == null)
                self.esm_interop_runtime_names = rt_names.defaultEsmInteropRuntimeNames(self.minify_whitespace);
            return;
        };
        var helper_owner = self.moduleAtMut(@backingInt(owner_index)) orelse return error.EsmInteropRuntimeOwnerMissing;
        const helper_sem = if (helper_owner.semantic) |*value| value else return error.EsmInteropRuntimeOwnerMissing;
        const arena = if (helper_owner.parse_arena) |value| value.allocator() else return error.EsmInteropRuntimeOwnerMissing;
        if (self.is_fork and helper_sem.runtime_identities == null) return error.EsmInteropRuntimeIdentityMissing;
        const roles = try helper_sem.ensureRuntimeIdentities(arena);
        const helper_ids = if (roles.interop_helpers) |ids| ids else blk: {
            for (self.esm_interop_runtime_symbol_ids) |cached| {
                if (cached != null) return error.EsmInteropRuntimeIdentityMissing;
            }
            if (self.is_fork) return error.EsmInteropRuntimeIdentityMissing;
            const created = try createEsmInteropRuntimeHelperSymbols(arena, helper_sem);
            roles.interop_helpers = created;
            break :blk created;
        };
        if (!@import("../graph/module.zig").validEsmInteropHelperIds(helper_ids, helper_sem.symbols.items))
            return error.EsmInteropRuntimeIdentityInvalid;
        if (!std.meta.eql(helper_owner.esm_interop_runtime_helper_symbols, helper_ids)) helper_owner.esm_interop_runtime_helper_symbols = helper_ids;
        inline for (rt_names.ESM_INTEROP_RUNTIME_HELPERS) |helper| {
            const inner = @field(helper_ids, @tagName(helper));
            if (!validEsmInteropRuntimeHelperSymbol(inner, helper_sem.symbols.items, helper))
                return error.EsmInteropRuntimeIdentityInvalid;
            self.esm_interop_runtime_symbol_ids[@backingInt(helper)] = bundler_symbol.SymbolID.make(owner_index, @backingInt(inner));
        }

        self.esm_interop_runtime_internal_owner = owner_index;
        try self.prepareEsmInteropRuntimeInternalSymbols(owner_index);
        if (self.esm_interop_runtime_names == null) try self.selectEsmInteropRuntimeNames();
        facts.raw_interop_owner = owner_index;
    }

    /// Find a unique raw runtime producer, or the first parse-backed module
    /// that can own new identities. Only a graph without semantics has neither.
    fn findRawInteropOwner(self: *const Linker) !?ModuleIndex {
        const Check = struct {
            linker: *const Linker,
            failed: module_workers.FirstError(error{ EsmInteropRuntimeIdentityMissing, EsmInteropRuntimeInternalSymbolsMissing }) = .{},

            fn step(check: *@This(), index: usize) void {
                const m = check.linker.getModule(@intCast(index)) orelse return;
                const sem = if (m.semantic) |*value| value else return;
                const helpers = if (sem.runtime_identities) |ids| ids.interop_helpers else null;
                const internals = if (sem.runtime_identities) |ids| ids.interop_internal else null;
                if (helpers == null and (m.esm_interop_runtime_helper_symbols != null or
                    @import("../graph/module.zig").hasEsmInteropHelperRows(sem.symbols.items)))
                    return check.failed.set(index, error.EsmInteropRuntimeIdentityMissing);
                if (internals == null and (m.esm_interop_runtime_internal_symbols != null or
                    @import("../graph/module.zig").hasEsmInteropInternalRows(sem.symbols.items)))
                    return check.failed.set(index, error.EsmInteropRuntimeInternalSymbolsMissing);
                if (internals != null and helpers == null) check.failed.set(index, error.EsmInteropRuntimeIdentityMissing);
            }
        };
        var check: Check = .{ .linker = self };
        module_workers.forEach(self.moduleWorkerIo(), self.graph.runtime.parallelism(self.graph.max_threads), self.graph.moduleCount(), &check, Check.step);

        var has_semantic_module = false;
        var anchor_index: ?ModuleIndex = null;
        var helper_owner_index: ?ModuleIndex = null;
        var modules = self.graph.modulesIterator();
        while (modules.next()) |m| {
            if (m.index.toUsize() == check.failed.index) try check.failed.check();
            const sem = if (m.semantic) |*value| value else continue;
            has_semantic_module = true;
            if (m.parse_arena != null and anchor_index == null) anchor_index = m.index;
            const helpers = if (sem.runtime_identities) |ids| ids.interop_helpers else null;
            if (helpers != null) {
                if (helper_owner_index) |existing| {
                    if (existing != m.index) return error.EsmInteropRuntimeHelperOwnerAmbiguous;
                } else helper_owner_index = m.index;
            }
        }

        if (!has_semantic_module) return null;
        return helper_owner_index orelse anchor_index orelse return error.EsmInteropRuntimeOwnerMissing;
    }

    fn selectEsmInteropRuntimeNames(self: *Linker) !void {
        // One look at the names of the whole program is enough for all helpers.
        const is_own = self.graph_source_names == null;
        if (is_own) self.graph_source_names = .{ .has_chunk_names = true };
        defer if (is_own) {
            self.graph_source_names.?.deinit(self.allocator);
            self.graph_source_names = null;
        };
        var names: rt_names.EsmInteropRuntimeNames = .{};
        var owned_names: [rt_names.ESM_INTEROP_RUNTIME_HELPERS.len][]const u8 = undefined;
        var owned_count: usize = 0;
        errdefer for (owned_names[0..owned_count]) |name| self.allocator.free(name);
        inline for (rt_names.ESM_INTEROP_RUNTIME_HELPERS) |helper| {
            const index = @backingInt(helper);
            const symbol_id = self.esm_interop_runtime_symbol_ids[index] orelse return error.EsmInteropRuntimeIdentityMissing;
            const base_name = rt_names.helperName(rt_names.esmInteropRuntimeHelperBaseName(helper), self.minify_whitespace);
            const selected_name = try self.calculateGraphWideRuntimeHelperName(symbol_id, base_name, null);
            owned_names[owned_count] = selected_name;
            owned_count += 1;
            names.set(helper, selected_name);
        }
        self.esm_interop_runtime_names = names;
        self.esm_interop_runtime_names_owned = true;
    }

    fn prepareEsmInteropRuntimeInternalSymbols(self: *Linker, owner_index: ModuleIndex) !void {
        var owner = self.moduleAtMut(@backingInt(owner_index)) orelse return error.EsmInteropRuntimeInternalOwnerMissing;
        const sem = if (owner.semantic) |*value| value else return error.EsmInteropRuntimeInternalSymbolsMissing;
        const arena = if (owner.parse_arena) |value| value.allocator() else return error.EsmInteropRuntimeInternalOwnerMissing;
        if (self.is_fork and sem.runtime_identities == null) return error.EsmInteropRuntimeIdentityMissing;
        const roles = try sem.ensureRuntimeIdentities(arena);
        if (roles.interop_helpers == null) return error.EsmInteropRuntimeIdentityMissing;
        const ids = if (roles.interop_internal) |existing| existing else blk: {
            if (self.is_fork or self.esm_interop_runtime_names != null) return error.EsmInteropRuntimeInternalSymbolsMissing;
            if (owner.esm_interop_runtime_internal_symbols != null or @import("../graph/module.zig").hasEsmInteropInternalRows(sem.symbols.items))
                return error.EsmInteropRuntimeInternalSymbolsMissing;
            const start_len = sem.symbols.items.len;
            errdefer sem.symbols.items.len = start_len;
            var created: [ESM_INTEROP_INTERNAL_ROWS.len]?semantic_symbol.SymbolId = @splat(null);
            inline for (ESM_INTEROP_INTERNAL_ROWS, 0..) |row, row_index| {
                created[row_index] = try semantic_symbol.extendSymbol(arena, &sem.symbols, row.kind, .esm_interop_runtime_internal_local, row.identity, Span.EMPTY);
            }
            const complete = recoveredToEsmInteropInternalIds(created);
            roles.interop_internal = complete;
            break :blk complete;
        };
        if (!@import("../graph/module.zig").validEsmInteropInternalIds(ids, sem.symbols.items))
            return error.EsmInteropRuntimeInternalSymbolsInvalid;
        if (!std.meta.eql(owner.esm_interop_runtime_internal_symbols, ids)) owner.esm_interop_runtime_internal_symbols = ids;
        try self.restoreEsmInteropRuntimeInternalNames();
    }

    fn recoveredToEsmInteropInternalIds(ids: [ESM_INTEROP_INTERNAL_ROWS.len]?semantic_symbol.SymbolId) @import("../graph/module.zig").EsmInteropRuntimeInternalSymbolIds {
        return .{
            .copy_props_to = ids[0] orelse unreachable,
            .copy_props_from = ids[1] orelse unreachable,
            .copy_props_desc = ids[2] orelse unreachable,
            .copy_props_keys = ids[3] orelse unreachable,
            .copy_props_index = ids[4] orelse unreachable,
            .copy_props_key = ids[5] orelse unreachable,
            .copy_props_closure_key = ids[6] orelse unreachable,
            .to_esm_module = ids[7] orelse unreachable,
            .to_esm_node_mode = ids[8] orelse unreachable,
            .to_esm_target = ids[9] orelse unreachable,
            .export_target = ids[10] orelse unreachable,
            .export_all = ids[11] orelse unreachable,
            .export_name = ids[12] orelse unreachable,
            .to_common_js_module = ids[13] orelse unreachable,
        };
    }

    fn restoreEsmInteropRuntimeInternalNames(self: *Linker) !void {
        const owner_index = self.esm_interop_runtime_internal_owner orelse return error.EsmInteropRuntimeInternalOwnerMissing;
        const owner = self.getModule(@backingInt(owner_index)) orelse return error.EsmInteropRuntimeInternalOwnerMissing;
        const ids = owner.esm_interop_runtime_internal_symbols orelse return error.EsmInteropRuntimeInternalSymbolsMissing;
        const names: rt_names.EsmInteropRuntimeInternalNames = .{};
        const values = .{
            .{ ids.copy_props_to, names.copy_props_to },
            .{ ids.copy_props_from, names.copy_props_from },
            .{ ids.copy_props_desc, names.copy_props_desc },
            .{ ids.copy_props_keys, names.copy_props_keys },
            .{ ids.copy_props_index, names.copy_props_index },
            .{ ids.copy_props_key, names.copy_props_key },
            .{ ids.copy_props_closure_key, names.copy_props_closure_key },
            .{ ids.to_esm_module, names.to_esm_module },
            .{ ids.to_esm_node_mode, names.to_esm_node_mode },
            .{ ids.to_esm_target, names.to_esm_target },
            .{ ids.export_target, names.export_target },
            .{ ids.export_all, names.export_all },
            .{ ids.export_name, names.export_name },
            .{ ids.to_common_js_module, names.to_common_js_module },
        };
        inline for (values) |value| {
            try self.rename_table.put(self.allocator, bundler_symbol.SymbolID.make(owner_index, @backingInt(value[0])), value[1]);
        }
    }

    pub fn prepareEsmInteropRuntimeNamesIfNeeded(self: *const Linker) !void {
        var facts: ChunkRenameFacts = .{};
        try @constCast(self).prepareChunkInteropNamesIfNeeded(&facts);
    }

    pub fn prepareChunkInteropNamesIfNeeded(self: *Linker, facts: *ChunkRenameFacts) !void {
        if (self.esm_interop_runtime_names != null or !self.graphMayNeedEsmInteropRuntime()) return;
        try self.prepareChunkInteropNames(facts);
    }

    /// Emit setup runs before per-module workers start. Revalidate graph-owned
    /// rows there even when the graph-wide helper names were cached earlier.
    pub fn prepareEsmInteropRuntimeNamesForEmit(self: *const Linker) !void {
        const mutable = @constCast(self);
        if (!mutable.graphMayNeedEsmInteropRuntime()) return;
        try mutable.prepareEsmInteropRuntimeNames();
    }

    /// Whether a function whose names direct eval or `with` freezes has a local spelled like an
    /// interop helper. Helper calls are written into such functions as text, and neither the
    /// local nor the call can be renamed there.
    fn interopHelperIsShadowedForGood(self: *const Linker) bool {
        var modules = self.graph.modulesIterator();
        while (modules.next()) |module| {
            const semantic = module.semantic orelse continue;
            for (semantic.scopes, 0..) |scope, i| {
                if (i == 0 or !scope.blocksMangling() or i >= semantic.scope_maps.len or semantic.scope_maps[i].count() == 0) continue;
                inline for (rt_names.ESM_INTEROP_RUNTIME_HELPERS) |helper| {
                    if (semantic.scope_maps[i].contains(rt_names.helperName(rt_names.esmInteropRuntimeHelperBaseName(helper), self.minify_whitespace))) return true;
                }
            }
        }
        return false;
    }

    /// Choose graph-wide names for the interop provider's own bindings.
    fn selectInteropProviderNames(self: *Linker, provider: ModuleIndex) !void {
        if (self.esm_interop_runtime_names != null) return;
        const bindings = try @import("../emission/runtime/runtime_interop_ast.zig").resolveBindings(self.graph);
        inline for (rt_names.ESM_INTEROP_RUNTIME_HELPERS, 0..) |_, i| {
            const binding = bindings[i] orelse return error.InvalidInteropIdentity;
            self.esm_interop_runtime_symbol_ids[i] = bundler_symbol.SymbolID.make(provider, @backingInt(binding.symbol_id));
        }
        try self.selectEsmInteropRuntimeNames();
    }

    fn reserveEsmInteropRuntimeNames(self: *Linker, facts: *ChunkRenameFacts) !void {
        if (self.graph.interop_ast_provider) |provider| {
            if (self.esm_interop_runtime_names == null and facts.shadowsInteropHelper(self)) try self.selectInteropProviderNames(provider.module_index);
            if (self.esm_interop_runtime_names) |names| {
                try self.reserved_globals.put(self.allocator, "Object", {});
                inline for (rt_names.ESM_INTEROP_RUNTIME_HELPERS, 0..) |helper, i| {
                    const id = self.esm_interop_runtime_symbol_ids[i] orelse return error.InvalidInteropIdentity;
                    try self.reserved_globals.put(self.allocator, names.get(helper), {});
                    try self.assignSymbolCanonicalBorrowed(id, names.get(helper));
                }
            }
            return;
        }
        // The raw interop output domain reads the global Object constructor.
        // Reserve this fixed protocol global before naming hoisted source IDs,
        // just as AST-backed helpers reserve their unresolved global reads.
        try self.reserved_globals.put(self.allocator, "Object", {});
        try self.prepareChunkInteropNames(facts);
        const names = try self.currentEsmInteropRuntimeNames();
        inline for (rt_names.ESM_INTEROP_RUNTIME_HELPERS) |helper| {
            const selected_name = names.get(helper);
            try self.reserved_globals.put(self.allocator, selected_name, {});
            const index = @backingInt(helper);
            if (self.esm_interop_runtime_symbol_ids[index]) |symbol_id| {
                if (self.rename_table.get(symbol_id)) |existing| {
                    if (!std.mem.eql(u8, existing, selected_name)) {
                        try self.assignSymbolCanonical(symbol_id, try self.allocator.dupe(u8, selected_name));
                    }
                } else {
                    try self.assignSymbolCanonical(symbol_id, try self.allocator.dupe(u8, selected_name));
                }
            }
        }
    }

    fn moduleMayNeedEsmInteropRuntime(self: *const Linker, module: *const Module) bool {
        if (module.wrap_kind == .esm) return true;
        if (module.wrap_kind != .cjs and module.export_bindings.len != 0 and
            ((self.format == .cjs and (module.is_entry_point or self.graph.preserve_modules)) or
                self.graph.mayPublishSplitEntry(module, self.format))) return true;

        for (module.import_bindings) |binding| {
            if (binding.kind != .namespace and !binding.importsDefault()) continue;
            if (binding.import_record_index >= module.import_records.len) continue;
            const record = module.import_records[binding.import_record_index];
            if (record.resolved.isNone()) continue;
            const target = self.graph.getModule(record.resolved) orelse continue;
            if (target.wrap_kind == .esm) return true;
            if (target.wrap_kind != .cjs) continue;
            if (binding.kind == .namespace or !module.canUseDirectCjsDefaultImport(target)) return true;
        }

        for (module.import_records) |record| {
            if (Module.esmRecordWrapperUse(record.kind) == .init_and_namespace and !record.resolved.isNone()) {
                const target = self.graph.getModule(record.resolved) orelse continue;
                if (target.wrap_kind == .esm) return true;
            }
            if (record.kind == .dynamic_import and !record.resolved.isNone()) {
                const target = self.graph.getModule(record.resolved) orelse continue;
                if (target.wrap_kind == .cjs) return true;
                if (target.wrap_kind == .esm) return true;
            }
            if (record.kind != .require_context) continue;
            var context_modules = self.graph.modulesIterator();
            while (context_modules.next()) |target| {
                if (target.is_context_dep and target.wrap_kind != .none) return true;
            }
        }
        return false;
    }

    fn graphMayNeedEsmInteropRuntime(self: *const Linker) bool {
        if (self.graph_esm_interop_runtime_needed) |needed| return needed;

        const needed = self.graphMayNeedEsmInteropRuntimeUncached();
        @constCast(self).graph_esm_interop_runtime_needed = needed;
        return needed;
    }

    /// The pre-shake rename pass may prepare helpers for modules that are later
    /// excluded. Leave the emit cache untouched there so the serial pre-emit
    /// check can record the final included-module result before workers start.
    fn graphMayNeedEsmInteropRuntimeUncached(self: *const Linker) bool {
        var modules = self.graph.modulesIterator();
        while (modules.next()) |module| {
            if (self.tree_shaker_active and !module.is_included) continue;
            if (self.moduleMayNeedEsmInteropRuntime(module)) return true;
        }
        return false;
    }

    fn chunkMayNeedEsmInteropRuntime(self: *const Linker, module_indices: []const ModuleIndex) bool {
        for (module_indices) |module_index| {
            const module = self.graph.getModule(module_index) orelse continue;
            if (self.tree_shaker_active and !module.is_included) continue;
            if (self.moduleMayNeedEsmInteropRuntime(module)) return true;
        }
        return false;
    }

    fn hasIncludedEsmRuntime(self: *const Linker) bool {
        var modules = self.graph.modulesIterator();
        while (modules.next()) |m| {
            if (m.wrap_kind != .esm) continue;
            if (self.tree_shaker_active and !m.is_included) continue;
            return true;
        }
        return false;
    }

    fn allocRuntimeFactoryName(self: *Linker, base: []const u8) ![]const u8 {
        var suffix: u32 = 0;
        while (true) : (suffix += 1) {
            const candidate = if (suffix == 0)
                try self.allocator.dupe(u8, base)
            else
                try std.fmt.allocPrint(self.allocator, "{s}${d}", .{ base, suffix });
            if (!self.runtimeFactoryNameIsSourceVisible(candidate)) return candidate;
            self.allocator.free(candidate);
        }
    }

    fn runtimeFactoryNameIsSourceVisible(self: *const Linker, candidate: []const u8) bool {
        for (self.global_identifiers) |name| {
            if (std.mem.eql(u8, name, candidate)) return true;
        }

        var modules = self.graph.modulesIterator();
        while (modules.next()) |m| {
            if (m.semantic) |sem| {
                var unresolved = sem.unresolved_references.keyIterator();
                while (unresolved.next()) |name| {
                    if (std.mem.eql(u8, name.*, candidate)) return true;
                }
            }
            // Raw wrapper spellings are stable across per-chunk rename passes;
            // using the transient rename table here could choose a different
            // factory alias after a chunk preamble has already been emitted.
            const wrapper_names = [_]?[]const u8{
                m.getInitName(null),
                m.getExportsName(null),
                m.getRequireName(null),
            };
            for (wrapper_names) |name| {
                if (name) |value| if (std.mem.eql(u8, value, candidate)) return true;
            }
        }
        return false;
    }

    /// 소비자 `m` 이 참조하는 **wrapped 대상 모듈**(일반 import + require.context 매치)을 하나씩
    /// `cb(ctx, w, via_context)` 로 yield 한다. cb 가 true 를 반환하면 순회를 중단한다.
    /// `via_context` = require.context 로 도달(주입 헬퍼가 다름 — `deconflictConsumerShadows` 참조).
    ///
    /// ⚠️ 이 대상 집합을 보는 **세 소비처가 정확히 일치**해야 정합한다: (1) `moduleFingerprint` 의
    /// CJS scope-0 fold 게이트, (2) `resolveWrapperConsumerShadows` 의 shadow rename, (3)
    /// `computeRenamesForModules` 의 per-chunk 래퍼 이름 예약(참조측). 단일 iterator 로 묶어
    /// 드리프트를 막는다(emitter.zig 주입도 같은 context_resolved_paths→path_to_module 를 쓴다).
    fn forEachWrapperImportTarget(
        self: *Linker,
        m: *const Module,
        ctx: anytype,
        comptime cb: fn (@TypeOf(ctx), *const Module, bool) anyerror!bool,
    ) !void {
        for (m.import_records) |rec| {
            if (rec.is_external) continue;
            if (rec.kind == .require_context) {
                for (rec.context_resolved_paths) |abs_opt| {
                    const abs = abs_opt orelse continue;
                    const wi = self.graph.path_to_module.get(abs) orelse continue;
                    const w = self.graph.getModule(wi) orelse continue;
                    if (w.wrap_kind == .none) continue;
                    if (try cb(ctx, w, true)) return;
                }
                continue;
            }
            if (rec.resolved.isNone()) continue;
            const w = self.getModule(@backingInt(rec.resolved)) orelse continue;
            if (w.wrap_kind == .none) continue;
            if (try cb(ctx, w, false)) return;
        }
    }

    /// 이 모듈(소비자)이 wrapped 모듈(또는 asset 래퍼)을 하나라도 import 하는가 —
    /// 그래야 `require_x()`/`init_x()`/헬퍼가 이 모듈에 주입되고 scope 바인딩이 그걸 가릴 수 있다.
    /// `moduleFingerprint` 의 CJS scope-0 fold 게이트 (#4538) — shadow 가 불가능한 모듈까지
    /// 매 편집마다 warm reuse 를 잃지 않도록.
    fn moduleImportsWrapped(self: *Linker, m: *const Module) !bool {
        var found = false;
        const C = struct {
            fn cb(f: *bool, _: *const Module, _: bool) !bool {
                f.* = true;
                return true; // 하나 찾으면 중단
            }
        };
        try self.forEachWrapperImportTarget(m, &found, C.cb);
        return found;
    }

    /// 이름 충돌 감지 + 리네임 계산 (Rolldown renamer 패턴).
    /// exec_index가 가장 낮은 모듈이 원본 이름 유지, 나머지는 $1, $2, ...
    pub fn computeRenames(self: *Linker) !void {
        var scope = profile.begin(.link_compute_renames);
        defer scope.end();

        self.nonminify_nested_shadow_modules.clearRetainingCapacity();
        self.names_restored = false;
        self.namespace_members.clear(self.allocator);
        self.graph_source_names = .{};
        defer {
            if (self.graph_source_names) |*names| names.deinit(self.allocator);
            self.graph_source_names = null;
        }

        // 0. 모든 모듈의 미해결 참조를 수집 → reserved_globals
        try self.collectReservedGlobals();

        // 1. 모든 모듈의 top-level export 이름 수집
        var name_to_owners: NameToOwnersMap = .empty;
        defer {
            var vit = name_to_owners.valueIterator();
            while (vit.next()) |list| list.deinit(self.allocator);
            name_to_owners.deinit(self.allocator);
        }

        for (0..self.graph.moduleCount()) |i| {
            const m = self.getModule(@intCast(i)) orelse continue;
            try self.collectModuleNames(m, @intCast(i), &name_to_owners);
        }
        try self.addCjsRuntimeNameOwner(&name_to_owners);

        // 1.5. nested-binding 캐시 빌드 — 이후 calculateRenames/resolveNestedShadowConflicts 의
        // hasNestedBinding O(scopes) 재스캔을 O(1) 로. owner 모듈만(질의 대상). 빌드 실패(OOM)는
        // 캐시 비우고 전파 — 부분 캐시로 잘못된 멤버십 판정이 새지 않게(아래 build 가 보장).
        try self.buildNestedBindingCache(&name_to_owners);
        defer self.clearNestedBindingCache();

        try self.resolvePostGraphOutputHintNames(&name_to_owners, null);

        if (self.graph.dynamic_import_ast_provider) |provider| if (provider.active) {
            const exact = try @import("../emission/runtime/runtime_dynamic_import_ast.zig").exactBinding(self.graph);
            const owner = self.graph.getModule(exact.module) orelse return error.InvalidCallsiteTarget;
            const selected = try self.calculateGraphWideRuntimeHelperNameImpl(exact, owner.symbolName(exact.inner) orelse return error.InvalidCallsiteTarget, null, true);
            self.allocator.free(selected);
            // Map keys borrow the canonical string owned until Linker deinit.
            const output_name = self.rename_table.get(exact) orelse return error.InvalidCallsiteTarget;
            try self.addNameOwner(&name_to_owners, output_name, .{
                .module_index = exact.module.toU32(),
                .exec_index = owner.exec_index,
                .path = owner.path,
                .symbol_id = exact,
                .preserve_preferred_spelling = true,
            });
        };

        // 2. 충돌하는 이름에 대해 리네임 계산
        try self.calculateRenames(&name_to_owners, false);

        if (self.graph.jsx_runtime == .preserve)
            try self.resolvePreservedJsxImportNames(&name_to_owners);

        // Generated explicit globals have no SymbolId to rename. If a nested
        // source binding with the same spelling encloses one, rename that
        // exact binding so the emitted global reference remains external.
        try self.resolveExplicitGlobalShadows(&name_to_owners, null);

        // 3. import binding의 canonical name이 해당 모듈의 중첩 스코프와 충돌하는지 확인.
        // 충돌하면 target module의 canonical name을 한 단계 더 rename.
        // 예: d3-color의 cubehelix와 d3-interpolate 내부의 function cubehelix 충돌.
        try self.resolveNestedShadowConflicts(&name_to_owners, null);

        // 4. 주입된 래퍼 참조(require_x())가 소비자의 스코프 바인딩에 가려지는 것 방지 (#4533).
        try self.resolveWrapperConsumerShadows(&name_to_owners, null);
        try self.renameStrictReservedBindings(&name_to_owners, null);
        var facts: ChunkRenameFacts = .{};
        try self.preparePinnedClassDescriptorHelperNames(&facts);
    }

    /// A new descriptor helper must stay absent from statically named eval
    /// observations even when no source binding collides with its spelling.
    fn preparePinnedClassDescriptorHelperNames(self: *Linker, facts: *ChunkRenameFacts) !void {
        if (facts.no_class_provider) return;
        var found = false;
        var modules = self.graph.modulesIterator();
        while (modules.next()) |provider| {
            if (!std.mem.eql(u8, provider.path, @import("../../../runtime_helper_modules.zig").ID_PREFIX ++ "class-define-property")) continue;
            found = true;
            const exported = provider.findExportBinding("__classDefineProperty") orelse return error.BundlerRuntimeHelperIdentityMissing;
            const anchor = exported.local_symbol_node orelse return error.BundlerRuntimeHelperIdentityMissing;
            const sem = provider.semantic orelse return error.BundlerRuntimeHelperIdentityMissing;
            const raw = @backingInt(anchor);
            if (raw >= sem.symbol_ids.len) return error.BundlerRuntimeHelperIdentityMissing;
            const inner = sem.symbol_ids[raw] orelse return error.BundlerRuntimeHelperIdentityMissing;
            if (inner >= sem.symbols.items.len or provider.findLocalExportSemanticIndex("__classDefineProperty") != @as(?u32, inner)) return error.BundlerRuntimeHelperIdentityMissing;
            const identity = bundler_symbol.SymbolID.make(provider.index, inner);
            const base = provider.symbolName(@fromBackingInt(inner)) orelse return error.BundlerRuntimeHelperIdentityMissing;
            // TSoff can emit an unused provider declaration. Its actual export
            // identity still must not become visible to statically named eval.
            const selected = try self.calculateGraphWideRuntimeHelperNameImpl(identity, base, "__classDefineProperty", true);
            self.allocator.free(selected);
        }
        facts.no_class_provider = !found;
    }

    /// A preserved JSX import can be written with an uppercase local alias while
    /// its provider's source export is lowercase (`import { x as Component }`).
    /// Scope hoisting emits the provider's canonical name in the JSX tag, so give
    /// that exact provider SymbolId an uppercase-safe canonical spelling too.
    /// ImportBinding.local_symbol is linker-derived and can be absent while the
    /// scanner-owned local node still has an exact semantic SID. Read only that
    /// source anchor here; do not recover identity from the local spelling.
    fn preservedJsxImportRequiresUppercase(importer: *const Module, ib: ImportBinding) bool {
        if (ib.kind == .namespace) return false;
        const local = importer.checkedSourceImportLocalSymbol(ib) catch return false;
        if (!local.isValid() or local.moduleIndex() != importer.index) return false;
        const local_sid = local.semanticIndex() orelse return false;
        const sem = importer.semantic orelse return false;
        if (local_sid >= sem.symbols.items.len) return false;
        return sem.symbols.items[local_sid].requires_uppercase_first_char;
    }

    fn resolvePreservedJsxImportNames(self: *Linker, name_to_owners: *const NameToOwnersMap) !void {
        var importer_it = self.graph.modulesIterator();
        while (importer_it.next()) |importer| {
            for (importer.import_bindings) |ib| {
                if (!preservedJsxImportRequiresUppercase(importer, ib)) continue;

                const source: ?bundler_symbol.SymbolRef = blk: {
                    if (ib.import_record_index < importer.import_records.len) {
                        const target = importer.import_records[ib.import_record_index].resolved;
                        if (!target.isNone()) {
                            if (self.resolveSemanticExportSource(target, ib.imported_name)) |sr| break :blk sr;
                        }
                    }
                    switch (ib.symbol) {
                        .semantic => break :blk ib.symbol,
                        .alias => |a| {
                            if (a.module.isNone()) break :blk null;
                            break :blk self.resolveSemanticExportSource(a.module, ib.imported_name);
                        },
                    }
                };
                const sr = source orelse continue;
                if (sr != .semantic or sr.semantic.module.isNone() or sr.semantic.symbol.isNone()) continue;

                const module_index = @backingInt(sr.semantic.module);
                const symbol_index = @backingInt(sr.semantic.symbol);
                const provider = self.getModule(module_index) orelse continue;
                const provider_sem = provider.semantic orelse continue;
                if (symbol_index >= provider_sem.symbols.items.len) continue;
                const symbol_id = bundler_symbol.SymbolID.make(sr.semantic.module, symbol_index);
                const current_name = self.rename_table.get(symbol_id) orelse
                    provider_sem.symbols.items[symbol_index].preferredOutputName(provider.source);
                if (current_name.len == 0 or !std.ascii.isLower(current_name[0])) continue;

                const uppercase_name = try self.allocator.dupe(u8, current_name);
                uppercase_name[0] = std.ascii.toUpper(uppercase_name[0]);
                if (self.isCandidateAvailable(uppercase_name, module_index, name_to_owners)) {
                    errdefer self.allocator.free(uppercase_name);
                    try self.assignSymbolCanonical(symbol_id, uppercase_name);
                } else {
                    var suffix: u32 = 1;
                    const selected = try self.findAvailableCandidate(uppercase_name, module_index, &suffix, name_to_owners);
                    self.allocator.free(uppercase_name);
                    errdefer self.allocator.free(selected);
                    try self.assignSymbolCanonical(symbol_id, selected);
                }
            }
        }
    }

    /// 소비자의 스코프 바인딩이 **주입된 래퍼 참조**를 가리는 걸 막는다 (#4533).
    ///
    /// `require("./x")` 는 emit 시 그 자리에서 `require_x()` 로 재작성되고, `init_x()` 호출도
    /// 소비자 본문에 끼워진다. 그 지점의 스코프 체인에 래퍼 이름과 **동명 바인딩**이 있으면
    /// 그게 래퍼를 가린다:
    ///
    ///     function load(){
    ///       function require_legacy(){ ... }        // 소비자의 바인딩
    ///       return require("./legacy.cjs").foo();   // → require_legacy().foo() → 가려짐
    ///     }
    ///     → TypeError (빌드 green · 파싱 green · 실행만 실패)
    ///
    /// **가리는 사용자 바인딩을 리네임**한다(래퍼 이름은 절대 안 건드림). 래퍼 이름은 cross-chunk
    /// 전역명·preserve-modules 공개 export·mangler 등 **여러 서브시스템이 공유**하는 값이라 그걸
    /// 바꾸면 파급이 크지만, 소비자의 지역 바인딩은 그 모듈 안에서만 참조되므로 리네임이
    /// **로컬**하다(rename_table 한 entry + codegen 이 참조 치환 — mangler 가 nested local 을
    /// 개명하는 것과 같은 경로).
    ///
    /// 소비자 자기 `import_records` 로 "무엇을 import 하는가" 를 본다(reverse 인접 불필요).
    /// AST-less asset/disabled CJS 래퍼도 `require_symbol` 이름으로 같은 방식으로 커버된다 —
    /// 리네임 대상은 래퍼가 아니라 **소비자의 바인딩**이다(#4536).
    ///
    /// `only` 가 주어지면 그 모듈들만 소비자로 본다(code-splitting per-chunk — 소비자 바인딩은
    /// 그 소비자의 청크에서 rename_table 에 반영된다). `null` 이면 전 모듈.
    fn resolveWrapperConsumerShadows(self: *Linker, name_to_owners: *const NameToOwnersMap, only: ?[]const ModuleIndex) !void {
        // ⚠️ minify 는 skip — mangler 가 **모든** 바인딩을 유일 단문자명으로 개명하고 주입
        // 참조는 래퍼의 mangled 이름을 쓰므로(`a().foo()`) 섀도가 원천 불가하다. 여기서 굳이
        // 리네임하면 metadata 반영이 minify 에서 꺼져 있어(mergeUnifiedPhaseB 가 nested 담당)
        // 헛일이 될 뿐이다.
        if (self.manglerActive()) return;

        const count = if (only) |o| o.len else self.graph.moduleCount();
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const ci: u32 = if (only) |o| o[i].toU32() else @intCast(i);
            const c = self.getModule(ci) orelse continue;
            const csem = if (c.semantic) |*s| s else continue;
            if (csem.scope_maps.len == 0) continue;

            // direct `eval`/`with` 이 있는 소비자는 개명하지 않는다 — 그 안의 동적 조회가
            // 바인딩을 **이름 문자열**로 참조할 수 있어 리네임이 `ReferenceError` 를 낸다.
            // mangler 도 같은 이유로 `blocksMangling()` 모듈을 통째로 skip 한다(#1258). 이
            // 경우 shadow 는 남지만(매우 드문 eval+shadow 조합) 오컴파일보다 낫다.
            if (csem.scopes.len > 0 and csem.scopes[0].blocksMangling()) continue;

            // 소비자가 참조하는 각 wrapped 대상마다 그 자리 주입 이름과 동명인 바인딩을 개명.
            const Ctx = struct { self: *Linker, ci: u32, c: *const Module, csem: *const ModuleSemanticData, nto: *const NameToOwnersMap };
            const C = struct {
                fn cb(x: Ctx, w: *const Module, via_context: bool) !bool {
                    try x.self.deconflictConsumerShadows(x.ci, x.c, x.csem, w, x.nto, via_context);
                    return false; // 계속
                }
            };
            try self.forEachWrapperImportTarget(c, Ctx{ .self = self, .ci = ci, .c = c, .csem = csem, .nto = name_to_owners }, C.cb);
        }
    }

    /// 느슨한 모드의 코드는 `var package = require("./package.json")` 처럼 strict 코드에서 예약된
    /// 단어를 이름으로 쓸 수 있다. 번들은 그런 파일을 ES 모듈 안에 넣기도 하고, 거기서는 이 이름
    /// 하나 때문에 번들 전체가 로드되지 않는다. 그래서 그 바인딩만 개명한다.
    fn renameStrictReservedBindings(self: *Linker, name_to_owners: *const NameToOwnersMap, only: ?[]const ModuleIndex) !void {
        if (self.manglerActive()) return; // mangler 가 모든 바인딩의 이름을 바꾼다.
        const count = if (only) |o| o.len else self.graph.moduleCount();
        for (0..count) |i| {
            const index: u32 = if (only) |o| o[i].toU32() else @intCast(i);
            const module = self.getModule(index) orelse continue;
            const semantic = if (module.semantic) |*s| s else continue;
            if (semantic.scopes.len == 0 or semantic.scopes[0].is_strict or semantic.scopes[0].blocksMangling()) continue;
            for (semantic.symbols.items) |*symbol| {
                const name = symbol.nameText(module.source);
                const word = @import("../../../lexer/token.zig").keywords.get(name) orelse continue;
                if (word != .kw_await and !word.isStrictModeReserved()) continue;
                try self.renameConsumerScopeBindings(index, module, semantic, name, name_to_owners, 0);
            }
        }
    }

    /// 소비자 `c`(index `ci`)가 참조하는 wrapped 모듈 `w` 하나에 대해, `w` 가 이 소비자 자리에
    /// 주입하는 이름들과 동명인 소비자 스코프 바인딩을 개명한다. (require.context 처럼 한 소비자가
    /// 여러 대상을 참조할 수 있어 대상 단위로 분리.)
    fn deconflictConsumerShadows(self: *Linker, ci: u32, c: *const Module, csem: *const ModuleSemanticData, w: *const Module, name_to_owners: *const NameToOwnersMap, via_context: bool) !void {
        // `w` 는 래퍼가 있는 대상임이 보장된다 — 유일 호출 경로인 `forEachWrapperImportTarget`
        // 가 `.none && synthetic==null` 을 이미 걸러 yield 하므로(955/962), `.none` 판단은 그
        // iterator 한 곳에만 둔다(여기서 재검사하면 드리프트 소지 — 이 PR 의 통합 목적과 상충).

        // 래퍼가 이 소비자 자리에 주입하는 이름들(현재 확정 이름 — rename_table 반영).
        // ⚠️ 이 목록은 `reserveWrapperNames`(4개 래퍼명)와 **동기화**해야 한다 — 슬롯을
        // 한쪽에만 추가하면 미매칭(shadow) 또는 미예약(재선언)이 샌다.
        // ESM-wrap 소비 interop 은 `(init_x(), <toCommonJS>(exports_x))` 를 끼우므로 런타임
        // 헬퍼 이름도 가려질 수 있다. emit 은 `--minify-whitespace` 에서 축약명(`$tE`/`$tC`,
        // NAMES.TOESM_MIN/TOCOMMONJS_MIN)을 쓰고 그 외엔 full 이름을 쓰므로 **둘 다** 넣는다.
        //
        // ⚠️ 주입 헬퍼가 소비 방식마다 다르다:
        //   - 일반 import: `__toESM`(래핑된 대상 소비 시) / `__toCommonJS`(ESM-wrap 대상만).
        //   - require.context(via_context): dev 단일번들 codegen 이 **대상 wrap 무관하게** 매치마다
        //     `(__zntc_modules[id].fn(), __toCommonJS(__zntc_modules[id].exports))` 를 찍으므로
        //     `__toCommonJS` 는 **항상** 주입된다. 반대로 `__toESM` 은 context 자리에 안 나온다.
        const to_cjs = via_context or w.wrap_kind == .esm;
        const to_esm = !via_context and w.wrap_kind != .none;
        const names = [_]?[]const u8{
            w.getRequireName(&self.rename_table),
            w.getInitName(&self.rename_table),
            w.getExportsName(&self.rename_table),
            if (to_cjs) "__toCommonJS" else null,
            if (to_cjs) rt.NAMES.TOCOMMONJS_MIN else null,
            if (to_esm) "__toESM" else null,
            if (to_esm) rt.NAMES.TOESM_MIN else null,
        };
        for (names) |maybe_n| {
            const n = maybe_n orelse continue;
            // 소비자의 **전 스코프**(0 포함)에서 n 을 찾아 리네임 (#4538). scope 0 은:
            //   - CJS 소비자: `__commonJS` 클로저 안이라 번들 기준 중첩 → 래퍼도 가림.
            //   - ESM 소비자: 래퍼 이름은 #4530 예약이 이미 개명(→ 아래 skip-guard 가 건너뜀)
            //     하지만 **런타임 헬퍼 이름**(`__toESM` 등)은 예약 대상이 아니라 여기서 처리해야
            //     scope-0 헬퍼 shadow 가 잡힌다.
            // 같은 이름이 여러 스코프에 바인딩될 수 있으므로(함수마다 `function require_legacy(){}`)
            // 전 스코프(0 포함) 순회 — renameConsumerScopeBindings 공용(#4566 self-TDZ 와 동일 기계).
            try self.renameConsumerScopeBindings(ci, c, csem, n, name_to_owners, 0);
        }
    }

    /// consumer `ci` 의 스코프(인덱스 `min_scope` 이상)에서 `name` 바인딩을 안전한 이름으로 리네임.
    /// wrapper shadow(#4533, min_scope=0: CJS scope-0 클로저 포함)와 self-TDZ shadow(#4566,
    /// min_scope=1: nested 만) 공용. 같은 이름이 여러 스코프에 있을 수 있어 전부 순회. 이미 리네임된
    /// 심볼(#4530/중복 import)은 skip. scope 1+ 개명만 metadata nested 스캔 필요(scope 0 은 module-scope
    /// 루프)라 `nonminify_nested_shadow_modules` 로 표시. ⚠️ eval/`with` 소비자는 caller 가 미리 걸러야
    /// 한다(동적 이름 참조 → 리네임 시 ReferenceError).
    fn renameConsumerScopeBindings(self: *Linker, ci: u32, c: *const Module, csem: *const ModuleSemanticData, name: []const u8, name_to_owners: *const NameToOwnersMap, min_scope: usize) !void {
        // A module has far more scopes than wrapper names, and hardly ever such a binding.
        const nested = if (self.nested_binding_cache.getPtr(ci)) |names| names.contains(name) else true;
        for (csem.scope_maps, 0..) |scope_map, sidx| {
            if (sidx < min_scope) continue;
            if (sidx != 0 and !nested) break;
            const sym_idx = scope_map.get(name) orelse continue;
            try self.validateScopeMapOwnerIdentity(c, csem, name, sidx, sym_idx);
            const sid = bundler_symbol.SymbolID.make(@as(ModuleIndex, @fromBackingInt(@intCast(ci))), sym_idx);
            if (self.rename_table.get(sid) != null) continue;
            const cand = try self.pickConsumerShadowName(name, ci, c, name_to_owners);
            try self.assignSymbolCanonical(sid, cand);
            if (sidx >= 1) try self.nonminify_nested_shadow_modules.put(self.allocator, ci, {});
        }
    }

    /// 소비자 바인딩 개명용 안전한 이름을 고른다. `findAvailableCandidate` 는 owner/reserved/
    /// canonical/소비자 **중첩(scope 1+)** 바인딩을 피하지만, CJS 소비자의 **scope 0**(클로저
    /// 안이라 owner 도 nested 스캔 대상도 아님)은 못 본다 → 그 이름과 겹치면 재선언/오컴파일
    /// (#4533 리뷰). 여기서 scope 0 까지 추가로 검사해 정말 안전한 이름을 준다.
    fn pickConsumerShadowName(self: *Linker, base: []const u8, module_index: u32, c: *const Module, name_to_owners: *const NameToOwnersMap) ![]const u8 {
        const csem = c.semantic;
        var suffix: u32 = 1;
        while (true) {
            const cand = try self.findAvailableCandidate(base, module_index, &suffix, name_to_owners);
            // CJS 소비자의 scope 0(클로저 지역)과 충돌하는가? (findAvailableCandidate 미검사 영역)
            const scope0_hit = blk: {
                if (c.wrap_kind != .cjs) break :blk false;
                const sem = csem orelse break :blk false;
                if (sem.scope_maps.len == 0) break :blk false;
                break :blk sem.scope_maps[0].get(cand) != null;
            };
            if (!scope0_hit) return cand;
            self.allocator.free(cand);
            suffix += 1; // 다음 후보로
        }
    }

    /// (#4533) nested 심볼(scope 1+)의 `rename_table` 조회. `buildMetadataForAst` 의
    /// module-scope self-rename 루프는 `scope_maps[0]` 만 보므로, `resolveWrapperConsumerShadows`
    /// 가 nested 바인딩에 건 shadow-rename 은 여기로 조회해 metadata 에 반영한다(non-minify).
    /// ⚠️ minify 빌드에선 mangler(Phase B, `mergeUnifiedPhaseB`)가 nested rename 을 담당하고
    /// 애초에 scope-aware 라 shadow 를 자연히 피하므로, `manglerActive()` 로 게이트해서만 쓴다.
    pub fn nestedRenameFor(self: *const Linker, module_index: u32, sym_idx: u32) ?[]const u8 {
        return self.rename_table.get(bundler_symbol.SymbolID.make(@as(ModuleIndex, @fromBackingInt(@intCast(module_index))), sym_idx));
    }

    /// unified mangler(Phase B nested rename)가 이번 빌드에 도는가.
    pub fn manglerActive(self: *const Linker) bool {
        return self.graph.minify_identifiers;
    }

    /// 이 모듈이 nested(scope 1+) 소비자 shadow-rename 을 받았는가 (#4533). `buildMetadataForAst`
    /// 가 nested-scope rename_table 스캔을 이 모듈에만 돌리도록 게이트한다(영향 모듈에 비례).
    pub fn moduleHasNestedShadow(self: *const Linker, module_index: u32) bool {
        return self.nonminify_nested_shadow_modules.contains(module_index);
    }

    /// computeRenames 전용: owner 모듈마다 nested scope(scope 0 제외) 바인딩 이름 union set 을
    /// 1회 빌드. 키는 borrow(scope_maps 소유). OOM 시 그 모듈의 부분 set 을 폐기하고 에러 전파
    /// (부분 캐시는 false-negative 멤버십을 내 byte-difference 를 만들 수 있으므로 절대 사용 금지).
    fn buildNestedBindingCache(self: *Linker, name_to_owners: *const NameToOwnersMap) !void {
        const Set = struct { module_index: u32, names: std.StringHashMapUnmanaged(void) = .empty };
        const Work = struct {
            linker: *const Linker,
            sets: []Set,
            failed: module_workers.FirstError(std.mem.Allocator.Error) = .{},

            fn step(work: *@This(), index: usize) void {
                const set = &work.sets[index];
                work.linker.addNestedNames(set.module_index, work.linker.allocator, &set.names) catch |err| work.failed.set(index, err);
            }
        };
        var sets: std.ArrayList(Set) = .empty;
        defer sets.deinit(self.allocator);
        // Empty until all sets are complete.
        errdefer for (sets.items) |*set| {
            set.names.deinit(self.allocator);
            _ = self.nested_binding_cache.remove(set.module_index);
        };
        var vit = name_to_owners.valueIterator();
        while (vit.next()) |owners| {
            for (owners.items) |owner| {
                const gop = try self.nested_binding_cache.getOrPut(self.allocator, owner.module_index);
                if (gop.found_existing) continue; // 같은 모듈 중복 빌드 방지
                gop.value_ptr.* = .empty;
                sets.append(self.allocator, .{ .module_index = owner.module_index }) catch |err| {
                    _ = self.nested_binding_cache.remove(owner.module_index);
                    return err;
                };
            }
        }
        var work: Work = .{ .linker = self, .sets = sets.items };
        module_workers.forEach(if (sets.items.len < 64) null else self.moduleWorkerIo(), self.graph.runtime.parallelism(self.graph.max_threads), sets.items.len, &work, Work.step);
        try work.failed.check();
        for (sets.items) |set| self.nested_binding_cache.getPtr(set.module_index).?.* = set.names;
    }

    /// The names inside of the functions and blocks of a module. ES5 output calls some of them
    /// `name$1`: the scopes keep the name of the source, so these come from the tree.
    pub fn addNestedNames(self: *const Linker, module_index: u32, allocator: std.mem.Allocator, names: *std.StringHashMapUnmanaged(void)) !void {
        const m = self.getModule(module_index) orelse return;
        const sem = if (m.semantic) |*value| value else return;
        for (sem.scope_maps, 0..) |scope_map, scope_idx| {
            if (scope_idx == 0) continue; // top-level 제외(hasNestedBinding 스캔과 동일)
            var it = scope_map.keyIterator();
            while (it.next()) |name| try names.put(allocator, name.*, {});
        }
        const ast = if (m.ast) |*tree| tree else return;
        for (ast.nodes.items, 0..) |node, i| {
            if (node.tag != .binding_identifier or node.data.string_ref.start & ast_mod.Ast.STRING_TABLE_BIT == 0) continue;
            const symbol = if (i < sem.symbol_ids.len) sem.symbol_ids[i] orelse continue else break;
            const scope = if (symbol < sem.symbols.items.len) sem.symbols.items[symbol].scope_id else continue;
            if (!scope.isNone() and scope.toIndex() != 0) try names.put(allocator, ast.getText(node.data.string_ref), {});
        }
    }

    /// nested-binding 캐시 해제(inner set deinit + outer clear). computeRenames defer + deinit 양쪽 호출(멱등).
    fn clearNestedBindingCache(self: *Linker) void {
        var it = self.nested_binding_cache.valueIterator();
        while (it.next()) |set| set.deinit(self.allocator);
        self.nested_binding_cache.clearRetainingCapacity();
    }

    // ── HMR rename 보존/재사용 (perf/hmr-link-rename-reuse) ────────────────────

    /// `computeRenames` 직후, 현재 `rename_table` + `reserved_globals` 를 owned
    /// 스냅샷으로 박제한다. 다음 HMR rebuild 가 가드 통과 시 재주입해 computeRenames 를
    /// skip 한다. fingerprint 도 한 번에 빌드 (scope_maps[0] 1-pass, import 스캔은
    /// `forEachTopLevelOwnerName` 안에서만 — collectModuleNames 와 동일 비용).
    ///
    /// 모든 문자열은 스냅샷 arena 가 dupe 소유 — Linker.deinit 후에도 유효
    /// (canonical_strings borrow 금지, RFC #3933 dangling 회피).
    ///
    /// Return null rather than capture a partial table when a cached ID is
    /// invalid or a unique owner token cannot be assigned. The caller recomputes
    /// instead of dropping renames or recovering their identities by spelling.
    pub fn buildRenameSnapshot(self: *Linker, gpa: std.mem.Allocator) !?PreservedRenames {
        return self.buildRenameSnapshotAfter(gpa, null);
    }

    /// `buildRenameSnapshot` for a graph kept since `previous`. Emission adds generated
    /// code to a module after its names are chosen, so an untouched module no longer looks
    /// as it did then, while a reparsed one does. Untouched modules keep the fingerprint
    /// taken at that point.
    pub fn buildRenameSnapshotAfter(self: *Linker, gpa: std.mem.Allocator, previous: ?*const PreservedRenames) !?PreservedRenames {
        // These names live outside the rename table; there is nothing to restore them from.
        if (self.external_param_names.count() != 0 or self.external_namespaces.count() != 0 or self.cjs_member_locals.items.len != 0) return null;
        var snap: PreservedRenames = .{
            .arena = std.heap.ArenaAllocator.init(gpa),
            .entries = &.{},
            .reserved_globals = &.{},
            .fingerprint = &.{},
            .module_count = @intCast(self.graph.moduleCount()),
        };
        errdefer snap.arena.deinit();
        const a = snap.arena.allocator();

        // Capture exact IDs and owned output names. Spelling is never an
        // identity key; nested and AST-less bindings need the same contract.
        var entries: std.ArrayList(PreservedRenames.Entry) = .empty;
        try entries.ensureTotalCapacity(a, self.rename_table.count());
        var rit = self.rename_table.map.iterator();
        while (rit.next()) |e| {
            const id = e.key_ptr.*;
            if (!self.hasCurrentSymbolId(id)) {
                self.graph.runtime.trace.print(.rename_reuse, "buildRenameSnapshot: invalid exact identity module={d} inner={d}; capture discarded\n", .{ @backingInt(id.module), @backingInt(id.inner) });
                snap.arena.deinit();
                return null;
            }
            entries.appendAssumeCapacity(.{
                .id = id,
                .canonical = try a.dupe(u8, e.value_ptr.*),
            });
        }
        snap.entries = try entries.toOwnedSlice(a);

        // 2. reserved_globals owned dupe.
        var rg: std.ArrayList([]const u8) = .empty;
        try rg.ensureTotalCapacity(a, self.reserved_globals.count());
        var git = self.reserved_globals.keyIterator();
        while (git.next()) |k| rg.appendAssumeCapacity(try a.dupe(u8, k.*));
        snap.reserved_globals = try rg.toOwnedSlice(a);

        // 3. per-index fingerprint 1-pass.
        const mc = self.graph.moduleCount();
        const fps = try a.alloc(PreservedRenames.ModuleFingerprint, mc);
        for (0..mc) |i| {
            const m = self.getModule(@intCast(i)) orelse {
                fps[i] = .{
                    .path_hash = 0,
                    .exec_index = std.math.maxInt(u32),
                    .toplevel_name_set_hash = 0,
                    .unresolved_refs_hash = 0,
                    .nested_name_set_hash = 0,
                    .import_locals_wrap_hash = 0,
                };
                continue;
            };
            const mutable = self.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse unreachable;
            if (mutable.semantic) |*sem| {
                if (sem.captureOwnerToken() == .unassigned) {
                    snap.arena.deinit();
                    return null;
                }
            }
            if (previous) |old| if (i < old.fingerprint.len) {
                const known = old.fingerprint[i];
                const owner = if (mutable.semantic) |sem| sem.owner_token else null;
                if (known.owner_token != null and owner != null and known.owner_token.? == owner.? and
                    known.exec_index == m.exec_index and known.path_hash == modulePathHash(m.path))
                {
                    fps[i] = known;
                    continue;
                }
            };
            fps[i] = try self.moduleFingerprint(m);
            fps[i].identity_hash = try self.moduleIdentityHash(m);
        }
        snap.fingerprint = fps;

        const nested = try a.alloc(u32, self.nonminify_nested_shadow_modules.count());
        var nested_it = self.nonminify_nested_shadow_modules.keyIterator();
        for (nested) |*slot| slot.* = nested_it.next().?.*;
        snap.nested_rename_modules = nested;

        return snap;
    }

    /// 재사용 안전성 가드 (G0~G4). 현재(fresh) 그래프가 스냅샷과 "rename deconflict
    /// 결과가 동일하게 나오는" 형태인지 판정한다. **하나라도 불확실하면 false → 호출자가
    /// full computeRenames** (기존 경로). fail-safe: 가드 버그의 최악은 perf 회귀이지
    /// 정확성 사고가 아니다.
    ///
    /// All modules first undergo cheap token comparisons. Only changed modules
    /// need the existing heavy name/namespace fingerprint calculation when the
    /// preserved-topology carrier is present.
    /// - G0 모듈 추가/삭제: module_count 불일치 → false.
    /// - G1 index/exec_index: per-index path_hash + exec_index 비교.
    /// - G2 변경 모듈 이름집합: per-index toplevel_name_set_hash 비교.
    /// - G3 exact SID: every physical semantic owner must match the snapshot.
    /// - G4 reserved_globals: per-index unresolved_refs_hash 비교.
    /// - G5 nested shadow 입력: per-index nested_name_set_hash 비교
    ///   (scope_maps[1..] 이름이 import canonical 을 shadow → 추가 rename 유발).
    /// - G6 import local + wrap: per-index import_locals_wrap_hash 비교
    ///   (import local_name 집합 / ESM↔CJS wrap flip 시 synthetic 이름 landscape 변동).
    pub fn renameReuseGuard(self: *Linker, snap: *const PreservedRenames) bool {
        const mc = self.graph.moduleCount();
        // G0: 모듈 수 동일.
        if (mc != snap.module_count) return false;
        if (snap.fingerprint.len != mc) return false;
        if (!self.snapshotOwnersMatch(snap)) return false;

        // HMR 보존-hit(carrier changed_emit_paths non-null = 위상 보존)에서는 **변경 모듈만**
        // full fingerprint 를 검사한다. 위의 O(modules) owner 비교는 항상 수행한다.
        // unchanged 모듈은 #4174 renumber identity(위상 보존 시
        // module_index 불변) + 물리 보존(path/exec_index/semantic 불변)으로 fingerprint 가 자명히
        // snapshot 과 일치하기 때문. carrier 는 emit source-hash skip(#4172) / injectPreservedRenames
        // 가 이미 정확성에 신뢰하는 동일 출처라, 가드가 carrier 를 신뢰하는 것은 새로운 trust 가
        // 아니라 종전 #4173 의 per-unchanged G1 경량(redundant fail-safe)을 제거하는 것이다.
        // (#4173 G1 이 막던 renumber non-identity 는 #4174 가 구조적으로 차단.)
        // count(G0) 가 모듈 add/remove 를, carrier=null(위상 변경 시)이 fallback 전량 비교를 보장.
        if (self.graph.changed_emit_paths) |ch| {
            var it = ch.iterator();
            while (it.next()) |e| {
                const idx = self.graph.path_to_module.get(e.key_ptr.*) orelse return false;
                const i = @backingInt(idx);
                if (i >= mc) return false;
                const m = self.getModule(@intCast(i)) orelse return false;
                if (!self.fingerprintMatches(m, snap.fingerprint[i])) return false;
            }
            return true;
        }

        // carrier=null(fallback / 비보존): 전량 비교(종전).
        for (0..mc) |i| {
            const m = self.getModule(@intCast(i)) orelse return false;
            if (!self.fingerprintMatches(m, snap.fingerprint[i])) return false;
        }
        return true;
    }

    /// 모듈의 현재 fingerprint(G1 path/exec + G2 toplevel + G4 unresolved + G5 nested +
    /// G6 import-locals/wrap)가 snapshot 의 `old` 와 전부 일치하는지. OOM 은 fail-safe(false).
    fn fingerprintMatches(self: *Linker, m: *const Module, old: PreservedRenames.ModuleFingerprint) bool {
        const cur = self.moduleFingerprint(m) catch return false;
        return cur.path_hash == old.path_hash and
            cur.exec_index == old.exec_index and
            cur.toplevel_name_set_hash == old.toplevel_name_set_hash and
            cur.unresolved_refs_hash == old.unresolved_refs_hash and
            cur.nested_name_set_hash == old.nested_name_set_hash and
            cur.import_locals_wrap_hash == old.import_locals_wrap_hash;
    }

    fn modulePathHash(path: []const u8) u64 {
        return std.hash.Wyhash.hash(0x5a, path);
    }

    /// Let modules that were parsed again keep their names when nothing the names depend
    /// on changed. Editing a string or an expression leaves every declaration, scope and
    /// import where it was, so each SymbolID in the snapshot still means the same
    /// declaration; the module's new semantic owner then takes over the old one's entry.
    /// A module that differs keeps the old token, and `renameReuseGuard` rejects the snapshot.
    pub fn adoptReparsedModules(self: *Linker, snap: *PreservedRenames) !void {
        const changed = self.graph.changed_emit_paths orelse return;
        if (snap.fingerprint.len != self.graph.moduleCount()) return;
        var paths = changed.keyIterator();
        while (paths.next()) |path| {
            const index = self.graph.path_to_module.get(path.*) orelse return;
            const module = self.graph.moduleAtMut(index) orelse return;
            const semantic = if (module.semantic) |*value| value else return;
            const known = &snap.fingerprint[index.toUsize()];
            const previous_owner = known.owner_token orelse return;
            if (previous_owner == semantic.owner_token) continue;
            const before = known.identity_hash orelse return;
            const after = try self.moduleIdentityHash(module) orelse return;
            if (before != after or known.path_hash != modulePathHash(module.path)) return;
            known.owner_token = semantic.captureOwnerToken();
        }
    }

    /// See `PreservedRenames.ModuleFingerprint.identity_hash`. Installed packages are not
    /// edited while a dev server runs, so hashing them would only slow the first build.
    fn moduleIdentityHash(self: *Linker, module: *const Module) !?u64 {
        if (std.mem.indexOf(u8, module.path, "node_modules") != null) return null;
        const semantic = if (module.semantic) |*value| value else return null;
        // That pass places each generated global read in the syntax tree. Leave it to it.
        if (try self.explicitGlobalNameIsBound(module)) return null;

        var hasher: IdentityHasher = .{};
        hasher.number(@backingInt(module.wrap_kind));
        hasher.number(@backingInt(module.exports_kind));
        hasher.number(@intFromBool(module.in_async_cone));
        hasher.number(semantic.symbols.items.len);
        for (semantic.symbols.items) |*symbol| {
            hasher.text(symbol.nameText(module.source));
            hasher.text(symbol.output_name_hint);
            hasher.number(@backingInt(symbol.kind));
            hasher.number(if (symbol.synthetic_kind) |kind| @as(u64, @backingInt(kind)) + 1 else 0);
            hasher.number(if (symbol.synthetic_owner_id) |id| @as(u64, @backingInt(id)) + 1 else 0);
            hasher.number(@backingInt(symbol.scope_id));
            hasher.number(@backingInt(symbol.origin_scope));
            hasher.number(@as(u16, @bitCast(symbol.decl_flags)));
            hasher.number(@intFromBool(symbol.requires_uppercase_first_char));
        }
        hasher.number(semantic.scopes.len);
        for (semantic.scopes) |scope| {
            hasher.number(@backingInt(scope.parent));
            hasher.number(@backingInt(scope.kind));
            hasher.number(@intFromBool(scope.is_strict));
            hasher.number(@intFromBool(scope.blocksMangling()));
        }
        for (semantic.scope_maps) |scope_map| {
            var rows: u64 = 0;
            var entries = scope_map.iterator();
            while (entries.next()) |entry| rows +%= std.hash.Wyhash.hash(entry.value_ptr.*, entry.key_ptr.*);
            hasher.number(rows);
        }
        var globals: u64 = 0;
        var unresolved = semantic.unresolved_references.keyIterator();
        while (unresolved.next()) |name| globals +%= std.hash.Wyhash.hash(0, name.*);
        hasher.number(globals);
        hasher.number(module.import_records.len);
        for (module.import_records) |record| {
            hasher.text(record.specifier);
            hasher.number(@backingInt(record.kind));
            hasher.number(@backingInt(record.resolved));
            hasher.number(@intFromBool(record.is_external));
        }
        hasher.number(module.import_bindings.len);
        for (module.import_bindings) |binding| {
            hasher.text(binding.local_name);
            hasher.text(binding.imported_name);
            hasher.number(@backingInt(binding.kind));
            hasher.number(@backingInt(binding.local_role));
            hasher.number(binding.import_record_index);
            hasher.number(@intFromBool(binding.is_helper));
            const target = binding.callsite_target orelse continue;
            // `resolveCallsiteReadShadows` looks outward from every scope that reads it.
            hasher.number(@backingInt(target.role));
            hasher.number(@backingInt(target.symbol.module));
            hasher.number(@backingInt(target.symbol.inner));
            const local = binding.local_symbol.semanticIndex() orelse return null;
            var readers = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, semantic.scopes.len);
            defer readers.deinit(self.allocator);
            for (semantic.references) |reference| {
                if (@backingInt(reference.symbol_id) != local or !reference.isValueUse()) continue;
                if (reference.scope_id.isNone() or reference.scope_id.toIndex() >= semantic.scopes.len) return null;
                readers.set(reference.scope_id.toIndex());
            }
            var scopes = readers.iterator(.{});
            while (scopes.next()) |scope| hasher.number(scope);
            hasher.number(std.math.maxInt(u64));
        }
        hasher.number(module.export_bindings.len);
        for (module.export_bindings) |binding| {
            hasher.text(binding.exported_name);
            hasher.number(@backingInt(binding.kind));
            hasher.number(if (binding.import_record_index) |index| @as(u64, index) + 1 else 0);
            hasher.number(@intFromBool(binding.has_default_export_facade));
            hasher.number(if (binding.symbol.semanticIndex()) |index| @as(u64, index) + 1 else 0);
        }
        return hasher.state.final();
    }

    const IdentityHasher = struct {
        state: std.hash.Wyhash = .init(0x1d),

        fn number(self: *IdentityHasher, value: u64) void {
            self.state.update(std.mem.asBytes(&value));
        }

        fn text(self: *IdentityHasher, value: []const u8) void {
            self.number(value.len);
            self.state.update(value);
        }
    };

    /// A snapshot can contain only exact, in-range semantic identities.
    fn hasCurrentSymbolId(self: *const Linker, id: bundler_symbol.SymbolID) bool {
        const module = self.getModule(@backingInt(id.module)) orelse return false;
        const sem = module.semantic orelse return false;
        return !id.inner.isNone() and @backingInt(id.inner) < sem.symbols.items.len;
    }

    /// Cheap owner checks intentionally cover every module, including unchanged
    /// carrier entries. Arena address reuse can never make a new owner match.
    fn snapshotOwnersMatch(self: *const Linker, snap: *const PreservedRenames) bool {
        if (snap.module_count != self.graph.moduleCount() or snap.fingerprint.len != self.graph.moduleCount()) return false;
        for (snap.fingerprint, 0..) |fp, i| {
            const module = self.getModule(@intCast(i)) orelse return false;
            if (module.semantic) |sem| {
                if (sem.owner_token == .unassigned or fp.owner_token == null or fp.owner_token.? != sem.owner_token) return false;
            } else if (fp.owner_token != null) return false;
        }
        for (snap.entries) |entry| {
            if (!self.hasCurrentSymbolId(entry.id)) return false;
        }
        return true;
    }

    /// 모듈의 fingerprint 계산. order-independent 해시(sum)로 이름집합/unresolved 비교 —
    /// scope_maps iteration 순서(비결정)에 무관해야 가드가 안정적이다.
    /// pub: linker_test.zig 가 per-field 게이트 동작을 직접 대조 (which-gate 검증).
    pub fn moduleFingerprint(self: *Linker, m: *const Module) !PreservedRenames.ModuleFingerprint {
        var fp: PreservedRenames.ModuleFingerprint = .{
            .owner_token = if (m.semantic) |sem| sem.owner_token else null,
            .path_hash = modulePathHash(m.path),
            .exec_index = m.exec_index,
            .toplevel_name_set_hash = 0,
            .unresolved_refs_hash = 0,
            .nested_name_set_hash = 0,
            // wrap_kind 를 seed 로 접어 넣는다(빈 import 모듈도 wrap flip 을 감지).
            .import_locals_wrap_hash = @backingInt(m.wrap_kind) +% 1,
        };

        // top-level owner 이름집합 (G2) — collectModuleNames 와 동일 필터 공유.
        const Ctx = struct {
            acc: *u64,
            fn add(c: @This(), name: []const u8, identity: TopLevelOwnerIdentity) anyerror!void {
                // order-independent: 각 이름 해시를 wrapping-add. 같은 집합 → 같은 합.
                c.acc.* +%= std.hash.Wyhash.hash(0xc0, name);
                c.acc.* +%= std.hash.Wyhash.hash(0xc2, std.mem.asBytes(&identity.symbol_id));
            }
        };
        try self.forEachTopLevelOwnerName(m, Ctx, .{ .acc = &fp.toplevel_name_set_hash }, Ctx.add);
        const HoistedCtx = struct {
            acc: *u64,
            fn add(c: @This(), name: []const u8, _: u32) anyerror!void {
                c.acc.* +%= std.hash.Wyhash.hash(0xc0, name);
            }
        };
        try self.forEachHoistedBlockOwner(m, HoistedCtx, .{ .acc = &fp.toplevel_name_set_hash }, HoistedCtx.add);

        // nested binding 이름집합 (G5) — resolveNestedShadowConflicts/hasNestedBinding 입력.
        // forEachNestedBindingName 으로 shadow pass 와 동일한 scope_maps[1..] 집합을 본다.
        const NestedCtx = struct {
            acc: *u64,
            fn add(c: @This(), name: []const u8) anyerror!void {
                c.acc.* +%= std.hash.Wyhash.hash(0xc0, name);
            }
        };
        try forEachNestedBindingName(m, NestedCtx, .{ .acc = &fp.nested_name_set_hash }, NestedCtx.add);

        // (#4538) CJS 로 래핑된 소비자의 **scope 0** 은 `__commonJS` 클로저 안이라 번들 기준
        // 중첩이다 — `resolveWrapperConsumerShadows`(#4533)가 그 이름도 주입 래퍼와 대조해
        // 개명한다. 그런데 G2(toplevel)는 CJS scope-0 사용자 로컬을 제외하므로, warm 재빌드에서
        // scope-0 shadow 바인딩이 **새로 생겨도** fingerprint 가 안 바뀌어 stale snapshot 이
        // 재사용되고 shadow 가 재출현한다. G5 에 CJS scope-0 이름을 접어 넣어 그 변화를 잡는다.
        //
        // ⚠️ scope-0 은 **다른 seed(0xc1)** 로 해시한다 — nested(scope 1+, 0xc0)와 같은 seed·같은
        //   누산기면 이름이 scope-0↔nested 로 **이동**할 때 두 항이 상쇄돼 fingerprint 가 불변
        //   (relocation miscompile). seed 를 나누면 이동도 변화로 잡힌다.
        // ⚠️ 소비자가 **wrapped 모듈을 import 할 때만** 접는다 — 안 그러면 wrapped import 가 없어
        //   scope-0 shadow 가 애초에 불가능한 CJS 모듈까지 매 scope-0 편집마다 reuse 를 잃는다(perf).
        if (m.wrap_kind == .cjs and try self.moduleImportsWrapped(m)) {
            if (m.semantic) |sem| {
                if (sem.scope_maps.len > 0) {
                    var s0 = sem.scope_maps[0].keyIterator();
                    while (s0.next()) |k| fp.nested_name_set_hash +%= std.hash.Wyhash.hash(0xc1, k.*);
                }
            }
        }

        // import binding local_name 집합 (G6) — nested shadow 비교의 다른 한쪽.
        // 모든 binding 의 local_name 을 해시(namespace 포함, conservative superset).
        for (m.import_bindings) |ib| {
            fp.import_locals_wrap_hash +%= std.hash.Wyhash.hash(0xe0, ib.local_name);
        }

        // unresolved_references 집합 (G4) — collectReservedGlobals 입력.
        if (m.semantic) |sem| {
            var it = sem.unresolved_references.keyIterator();
            while (it.next()) |k| fp.unresolved_refs_hash +%= std.hash.Wyhash.hash(0xd0, k.*);
        }
        return fp;
    }

    /// 보존 스냅샷을 현재(fresh) 그래프의 `rename_table`/`reserved_globals` 에 주입한다.
    /// `renameReuseGuard` 통과 후에만 호출 — 이름집합/모듈순서 불변이 보장된 상태.
    ///
    /// Different semantic owners are rejected before any table is modified.
    /// Same-owner IDs remain exact even if lookup maps contain another spelling.
    pub fn injectPreservedRenames(self: *Linker, snap: *const PreservedRenames) !void {
        // Validate before mutating tables, so direct callers cannot partially
        // inject a snapshot from a different owner or with an invalid SID.
        if (!self.snapshotOwnersMatch(snap)) return error.InvalidPreservedRenameIdentity;
        // reserved_globals 복원 (collectReservedGlobals 를 skip 하므로 직접).
        self.reserved_globals.clearRetainingCapacity();
        for (snap.reserved_globals) |name| {
            try self.reserved_globals.put(self.allocator, name, {});
        }
        // 외부 전달 전역 식별자도 동일하게 예약 (collectReservedGlobals 와 parity).
        for (self.global_identifiers) |name| {
            try self.reserved_globals.put(self.allocator, name, {});
        }

        for (snap.entries) |entry| {
            // 스냅샷 문자열 borrow — 매 빌드 N dupe(alloc) 제거(lInj 절감, RFC_PERSISTENT_LINKER
            // Phase 1). `entry.canonical` 은 snap(=PreservedRenames, IncrementalBundler 수명)
            // 소유라 emit 까지 유효하고, linker.deinit 가 free 하지 않는다.
            try self.assignSymbolCanonicalBorrowed(entry.id, entry.canonical);
        }
        self.nonminify_nested_shadow_modules.clearRetainingCapacity();
        for (snap.nested_rename_modules) |module| try self.nonminify_nested_shadow_modules.put(self.allocator, module, {});
        self.names_restored = true;
    }

    /// import binding의 canonical name이 importer 모듈의 중첩 스코프에 같은 이름이
    /// 있으면 final SymbolId rename으로 shadowing 충돌을 해소한다. Generated helper
    /// references are intentionally bound outside the lexical scope chain, so their local
    /// spelling can equal a nested parameter even though ordinary source references cannot.
    /// Shared runtime-helper exports keep one graph-wide name: with identifier mangling the
    /// mangler renames consumer locals; without it, rename those exact nested SymbolIds here.
    /// `only` non-null(#4563 per-chunk 경로): 그 모듈들의 import binding 만 검사하고, target(정의)이
    /// **같은 청크**일 때만 rename 한다 — 다른 청크면 cross-chunk 네이밍이 담당(여기서 그 청크의
    /// canonical 을 건드리면 그 청크 per-chunk rename 과 충돌). null(global computeRenames, 비-splitting)
    /// 은 전 모듈·청크 무관(기존 동작).
    fn resolveNestedShadowConflicts(self: *Linker, name_to_owners: *const NameToOwnersMap, only: ?[]const ModuleIndex) !void {
        var members: @import("namespace_names.zig").Collector = .{ .linker = self };
        defer members.deinit();
        const count = if (only) |mods| mods.len else self.graph.moduleCount();
        for (0..count) |index| {
            members.clear();
            const mod_i: u32 = if (only) |mods| mods[index].toU32() else @intCast(index);
            try self.resolveNestedShadowForModule(mod_i, name_to_owners, only != null, &members);
        }
    }

    /// Whether any scope of the module declares a name that generated code reads as a
    /// global. Without one there is nothing to shadow, wherever the reads are.
    fn explicitGlobalNameIsBound(self: *const Linker, module: *const Module) !bool {
        const cache = module.transform_cache orelse return false;
        const semantic = if (module.semantic) |*value| value else return false;
        const ast = if (module.ast) |*value| value else return false;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(self.allocator);
        for (cache.explicit_global_ref_nodes) |raw| {
            if (raw >= ast.nodes.items.len or ast.nodes.items[raw].tag != .identifier_reference) continue;
            try names.put(self.allocator, ast.getText(ast.nodes.items[raw].data.string_ref), {});
        }
        for (semantic.scope_maps) |scope_map| {
            if (scope_map.count() == 0) continue;
            var globals = names.keyIterator();
            while (globals.next()) |name| if (scope_map.contains(name.*)) return true;
        }
        return false;
    }

    /// Rename each actual enclosing binding that would capture a generated
    /// explicit global after a nearer binding is renamed. `reserved_globals`
    /// already handles the top-level case in `calculateRenames`; this also
    /// covers nested bindings absent from `name_to_owners`.
    fn resolveExplicitGlobalShadows(
        self: *Linker,
        name_to_owners: *const NameToOwnersMap,
        only: ?[]const ModuleIndex,
    ) !void {
        if (self.manglerActive()) return;
        if (only) |modules| {
            for (modules) |module_index| try self.resolveExplicitGlobalShadowsInModule(
                module_index.toU32(),
                name_to_owners,
            );
        } else {
            for (0..self.graph.moduleCount()) |module_index| try self.resolveExplicitGlobalShadowsInModule(
                @intCast(module_index),
                name_to_owners,
            );
        }
    }

    fn resolveExplicitGlobalShadowsInModule(
        self: *Linker,
        module_index: u32,
        name_to_owners: *const NameToOwnersMap,
    ) !void {
        const module = self.getModule(module_index) orelse return;
        const semantic = if (module.semantic) |*value| value else return;
        const transform_cache = module.transform_cache orelse return;
        if (transform_cache.explicit_global_ref_nodes.len == 0) return;
        if (semantic.scopes.len == 0 or semantic.scope_maps.len == 0) return;
        if (!try self.explicitGlobalNameIsBound(module)) return;

        // Renaming a source binding visible to direct eval or `with` changes
        // dynamic name lookup. Preserve the existing dynamic-scope boundary.
        if (semantic.scopes[0].blocksMangling()) return;

        const ast = if (module.ast) |*value| value else return;
        const root = ast.transformed_root orelse if (ast.nodes.items.len > 0)
            @as(NodeIndex, @fromBackingInt(@intCast(ast.nodes.items.len - 1)))
        else
            return;

        const Frame = struct { node: NodeIndex, parent: ?u32 };
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.allocator);
        try stack.append(self.allocator, .{ .node = root, .parent = null });

        var reachable: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer reachable.deinit(self.allocator);
        var parents: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer parents.deinit(self.allocator);
        var ambiguous: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer ambiguous.deinit(self.allocator);

        while (stack.pop()) |frame| {
            if (frame.node.isNone() or @backingInt(frame.node) >= ast.nodes.items.len) continue;
            const raw = @backingInt(frame.node);
            if (reachable.contains(raw)) {
                if (frame.parent) |parent| {
                    if (parents.get(raw)) |first_parent| {
                        if (first_parent != parent) try ambiguous.put(self.allocator, raw, {});
                    }
                }
                continue;
            }
            try reachable.put(self.allocator, raw, {});
            if (frame.parent) |parent| try parents.put(self.allocator, raw, parent);

            var children = ast_walk.children(ast, ast.getNode(frame.node));
            while (children.next()) |child| {
                if (!child.isNone()) try stack.append(self.allocator, .{ .node = child, .parent = raw });
            }
        }

        var renamed_symbols: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer renamed_symbols.deinit(self.allocator);
        for (transform_cache.explicit_global_ref_nodes) |raw| {
            if (!reachable.contains(raw)) continue;
            if (raw >= ast.nodes.items.len or ast.nodes.items[raw].tag != .identifier_reference) continue;
            const name = ast.getText(ast.nodes.items[raw].data.string_ref);

            var scope_cursor: ?u32 = null;
            var node_cursor: ?u32 = raw;
            var hops: usize = 0;
            while (node_cursor) |node| : (hops += 1) {
                if (hops > ast.nodes.items.len) return error.CyclicExplicitGlobalParent;
                if (ambiguous.contains(node)) return error.AmbiguousExplicitGlobalParent;
                if (semantic.scope_owner_map.get(node)) |scope| {
                    scope_cursor = scope;
                    break;
                }
                node_cursor = parents.get(node);
            }

            var scope = scope_cursor orelse continue;
            var scope_hops: usize = 0;
            while (true) : (scope_hops += 1) {
                if (scope >= semantic.scopes.len or scope_hops >= semantic.scopes.len)
                    return error.InvalidExplicitGlobalScope;
                const scope_index: usize = @intCast(scope);
                const binding = if (scope_index < semantic.scope_maps.len)
                    semantic.scope_maps[scope_index].get(name)
                else
                    null;
                if (binding) |symbol_index| {
                    if (symbol_index >= semantic.symbols.items.len)
                        return error.InvalidExplicitGlobalBinding;
                    self.validateScopeMapOwnerIdentity(module, semantic, name, scope_index, symbol_index) catch
                        return error.InvalidExplicitGlobalBinding;
                    const symbol_raw: u32 = @intCast(symbol_index);
                    const symbol_id = bundler_symbol.SymbolID.make(
                        @fromBackingInt(@intCast(module_index)),
                        symbol_index,
                    );
                    if (semantic.scopes[scope_index].blocksMangling()) break;
                    const selected = self.rename_table.get(symbol_id);
                    const already_renamed = renamed_symbols.contains(symbol_raw) or
                        (selected != null and !std.mem.eql(u8, selected.?, name));
                    if (!already_renamed) {
                        const candidate = try self.pickConsumerShadowName(
                            name,
                            module_index,
                            module,
                            name_to_owners,
                        );
                        try self.assignSymbolCanonical(symbol_id, candidate);
                        try renamed_symbols.put(self.allocator, symbol_raw, {});
                        if (scope > 0)
                            try self.nonminify_nested_shadow_modules.put(self.allocator, module_index, {});
                    }
                    // A renamed self name can uncover another same-spelling
                    // source binding. Continue only this exact marker's chain.
                }
                const parent = semantic.scopes[scope_index].parent;
                if (parent.isNone()) break;
                scope = parent.toIndex();
            }
        }
    }

    /// Compiler import uses carry their foreign identity and actual read scope.
    /// Plain deconfliction consumes that edge too, without changing semantic IDs.
    fn resolveCallsiteReadShadows(self: *Linker, module: *const Module, binding: ImportBinding, name_to_owners: *const NameToOwnersMap) !void {
        if (self.manglerActive()) return;
        const target = binding.callsite_target orelse return;
        const sem = if (module.semantic) |*value| value else return error.InvalidCallsiteBinding;
        const ast = if (module.ast) |*value| value else return error.InvalidCallsiteBinding;
        // This pass mutates rename state, so it enforces the same exact local
        // declaration and source ownership contract as callsite construction.
        if (binding.local_role != .import_binding or
            binding.local_declaration_node != target.declaration or
            binding.import_record_index >= module.import_records.len)
            return error.InvalidCallsiteBinding;
        const record = module.import_records[binding.import_record_index];
        if (record.kind != .static_import or record.resolved != target.symbol.module or
            !binding.symbol.eql(target.symbol.toRef()) or !module.importBindingOwnsSource(binding, ast))
            return error.InvalidCallsiteBinding;
        const local = module.checkedSourceImportLocalSymbol(binding) catch return error.InvalidCallsiteBinding;
        // The source anchor may stand in for a missing cache, but not a stale one.
        if (binding.local_symbol.isValid() and !local.eql(binding.local_symbol)) return error.InvalidCallsiteBinding;
        const local_sid = local.semanticIndex() orelse return error.InvalidCallsiteBinding;
        const name = if ((target.role == .tdz_helper or target.role == .keep_names_helper) and self.isCrossChunkConsumer(module.index.toU32(), target.symbol.module.toU32())) selected_helper: {
            try @import("../emission/runtime/runtime_callsite_targets.zig").validateTargetRole(self.graph, target);
            const published = self.getConsumerImportTarget(target.symbol.module.toU32(), binding.imported_name) orelse return error.MissingCallsiteImportDeclaration;
            if (published.role != .binding) return error.InvalidCallsiteImportDeclaration;
            break :selected_helper published.text;
        } else try self.callsiteTargetName(target);
        if (sem.scopes.len == 0 or sem.scopes[0].blocksMangling()) return;
        for (sem.references) |reference| {
            if (@backingInt(reference.symbol_id) != local_sid or !reference.isValueUse()) continue;
            var scope = reference.scope_id;
            var hops: usize = 0;
            while (!scope.isNone()) : (hops += 1) {
                if (hops >= sem.scopes.len or scope.toIndex() >= sem.scopes.len or scope.toIndex() >= sem.scope_maps.len) return error.InvalidCallsiteReference;
                if (sem.scopes[scope.toIndex()].blocksMangling()) break;
                if (sem.scope_maps[scope.toIndex()].get(name)) |shadow| {
                    self.validateScopeMapOwnerIdentity(module, sem, name, scope.toIndex(), shadow) catch
                        return error.InvalidCallsiteReference;
                    if (shadow != local_sid) {
                        const identity = bundler_symbol.SymbolID.make(module.index, shadow);
                        const selected = self.rename_table.get(identity);
                        if (selected == null or std.mem.eql(u8, selected.?, name)) {
                            const replacement = try self.pickConsumerShadowName(name, module.index.toU32(), module, name_to_owners);
                            try self.assignSymbolCanonical(identity, replacement);
                            if (scope.toIndex() > 0) try self.nonminify_nested_shadow_modules.put(self.allocator, module.index.toU32(), {});
                        }
                    }
                    break;
                }
                scope = sem.scopes[scope.toIndex()].parent;
            }
        }
    }

    /// `per_chunk`(#4563/#4566 splitting·preserve-modules per-chunk 경로): target 이 consumer 와
    /// **같은 청크**면 target canonical 을 리네임(같은 청크라 안전, #4563), **다른 청크/파일경계**
    /// (cross-chunk splitting·preserve-modules·미배정)면 target 을 못 건드리므로 대신 **consumer 의
    /// nested(scope 1+) 바인딩**을 리네임(#4566). false(글로벌 computeRenames, 비-splitting)는 단일
    /// 번들이라 항상 target-rename(기존 동작).
    fn resolveNestedShadowForModule(self: *Linker, mod_i: u32, name_to_owners: *const NameToOwnersMap, per_chunk: bool, members: *@import("namespace_names.zig").Collector) !void {
        const m = self.getModule(mod_i) orelse return;
        if (m.import_bindings.len == 0) return;
        const chunk: ?types.ChunkIndex = if (per_chunk) self.chunkOfModule(m.index.toU32()) else null;
        // With no assigned chunk every target is external to this pass. Both consumer
        // renames and callsite shadow checks are already handled by the mangler here.
        if (chunk) |cc| if (cc.isNone() and self.manglerActive()) return;

        // Match hasNestedBinding exactly. A cached set also contains generated ES5 names.
        // Files without a top-level owner may have no set, even when their scopes bind names.
        const nested = self.nested_binding_cache.getPtr(m.index.toU32());
        const has_nested = if (nested) |names| names.count() != 0 else scan: {
            const sem = if (m.semantic) |*s| s else break :scan false;
            for (sem.scope_maps, 0..) |scope, i| if (i != 0 and scope.count() != 0) break :scan true;
            break :scan false;
        };
        if (!has_nested and m.wrap_kind != .cjs and self.manglerActive()) return;
        for (m.import_bindings) |ib| {
            if (ib.callsite_target != null) {
                try self.resolveCallsiteReadShadows(m, ib, name_to_owners);
                continue;
            }
            // Only a direct helper read in a CJS factory can be captured at scope zero.
            // Namespace members never have this exception, even for a named namespace export.
            if (!has_nested and (m.wrap_kind != .cjs or !ib.is_helper or ib.kind == .namespace)) continue;
            if (ib.kind == .namespace) {
                try members.members(m, ib);
                continue;
            }
            const resolved = self.getResolvedBinding(mod_i, ib.local_span) orelse continue;
            if (has_nested) {
                const known = members.found.items.len;
                try members.export_(resolved.canonical.module_index, resolved.canonical.export_name);
                if (members.found.items.len > known) {
                    const first = members.found.items[known];
                    if (first.owner == resolved.canonical.module_index and std.mem.eql(u8, first.exported, resolved.canonical.export_name))
                        _ = members.found.orderedRemove(known);
                }
            }
            try self.keepReadVisible(m, ib, resolved.canonical, name_to_owners, chunk, nested);
        }
        // `space.parse()` becomes `parse()`, a name that the source did not have to keep free.
        for (members.found.items) |variable| {
            try self.keepReadVisible(m, null, .{ .module_index = variable.owner, .export_name = variable.exported }, name_to_owners, chunk, nested);
        }
    }

    /// Renames `canonical`, or what hides it in a function of `m`. `import`: the import that names it, null for a member.
    fn keepReadVisible(self: *Linker, m: *const Module, import: ?ImportBinding, canonical: SymbolRef, name_to_owners: *const NameToOwnersMap, chunk: ?types.ChunkIndex, nested: ?*const std.StringHashMapUnmanaged(void)) !void {
        const helper_modules = @import("../../../runtime_helper_modules.zig");
        const mod_i = m.index.toU32();
        const cmod: u32 = @intCast(@backingInt(canonical.module_index));

        // null은 단일 번들이다. 청크별 처리 중 소비자 청크가 미배정(.none)이면
        // 두 모듈이 모두 미배정이어도 다른 청크로 처리한다.
        const other_chunk = if (chunk) |cc| cc.isNone() or cc != self.chunkOfModule(cmod) else false;
        if (other_chunk and self.manglerActive()) return;
        // (#4566 C) same-chunk 라도 target 이 **cross-chunk-export** 되면, dev-split 의 lazy override
        // (computeRenamesForModules 2.5)가 target canonical 을 전역 공개명으로 되돌려 target-rename 이
        // 무효화(shadow 부활 → self-TDZ)된다. 그 경우 target 대신 **consumer** 를 리네임(2.5 는 target
        // 만 건드리므로 consumer-rename 은 안전). cross-chunk-export 여부 = 전역명 맵에 있는가.
        const public = if (chunk != null) self.getCrossChunkGlobalName(cmod, canonical.export_name) else null;
        const use_target_rename = !other_chunk and public == null;
        // Then the mangler chooses the names of the functions and avoids this one.
        if (!use_target_rename and self.manglerActive()) return;

        // 소비자 본문이 이 import 를 참조하는 **이름**: cross-chunk(다른 청크)면 전역 공개명(import 로
        // 그 이름을 들여옴), same-chunk/글로벌이면 canonical **local**(같은 청크 참조는 로컬명). 이
        // 이름과 동명인 nested 바인딩이 self-TDZ 를 낸다. ⚠️ same-chunk 에 전역명을 쓰면(local!=global)
        // 로컬명 shadow 를 놓쳐 #4563 이 회귀(code-review).
        const ref_name = (if (other_chunk) public else null) orelse self.resolveToLocalName(canonical) orelse return;

        // Ordinary imports cannot retain a reference through a same-name nested binding,
        // so equal local/canonical spellings need no repair for them. Generated helper
        // references bypass lexical resolution by SymbolId and can be captured in output.
        if (import) |ib| if (!ib.is_helper and std.mem.eql(u8, ib.local_name, ref_name)) return;
        const hidden = if (nested) |names| names.contains(ref_name) else self.hasNestedBinding(mod_i, ref_name);
        if (!hidden and (import == null or !self.helperFactoryScopeZeroShadow(m, import.?, ref_name))) return;

        if (use_target_rename) {
            // target canonical 을 한 단계 더 rename (글로벌 경로 / same-chunk splitting, #4563).
            const target_module = self.getModule(cmod) orelse return;
            if (helper_modules.isVirtualId(target_module.path)) {
                // A runtime helper has one shared output SymbolId across all importers.
                // Choose its alias against every source scope so a user parameter (including
                // one visible to direct eval) keeps its spelling and cannot capture calls.
                const export_local = self.getExportLocalName(cmod, canonical.export_name) orelse canonical.export_name;
                const helper_inner = target_module.findLocalExportSemanticIndex(canonical.export_name) orelse return;
                const helper_id = bundler_symbol.SymbolID.make(target_module.index, helper_inner);
                const helper_name = try self.calculateGraphWideRuntimeHelperName(helper_id, export_local, canonical.export_name);
                self.allocator.free(helper_name);
                return;
            }
            // A CJS export is a runtime object property, not a lexical
            // local carrying this public name. In a single bundle the
            // property read cannot be captured by a consumer's nested
            // binding, and the CJS module may contain an unrelated local
            // with the same spelling. Never resolve a lexical SID from
            // the public property name. Cross-chunk consumers take the
            // other branch and rename their exact nested SID.
            if (target_module.wrap_kind == .cjs) return;
            var suffix: u32 = 1;
            const candidate = try self.findAvailableCandidate(ref_name, cmod, &suffix, name_to_owners);
            if (try self.putCanonicalNameForLocalExport(cmod, canonical.export_name, candidate)) return;
            // A non-local export (for example `export * as math`) has no lexical
            // provider SID. Do not recover one from its public spelling; free the
            // unused candidate and rename the consumer's exact nested binding below.
            self.allocator.free(candidate);
        }

        // (#4566) Cross-chunk/preserve-modules targets and non-local export aliases
        // have no target lexical SID to rename. Rename the consumer's exact nested
        // binding instead (same machine as resolveWrapperConsumerShadows). Minify
        // supplies unique names; direct eval/`with` consumers keep dynamic spellings.
        if (self.manglerActive()) return;
        const csem = if (m.semantic) |*s| s else return;
        if (csem.scopes.len > 0 and csem.scopes[0].blocksMangling()) return;
        try self.renameConsumerScopeBindings(mod_i, m, csem, ref_name, name_to_owners, 1);
    }

    /// A CJS factory emits source scope zero inside a function. Its user
    /// bindings can capture a helper provider's canonical global spelling,
    /// although they are deliberately outside hasNestedBinding's scope 1+ set.
    /// A removed helper import itself is not a physical factory-local shadow.
    fn checkedRuntimeHelperImportLocalSid(module: *const Module, binding: ImportBinding) ?u32 {
        if (!binding.is_helper) return null;
        const local = module.checkedSourceImportLocalSymbol(binding) catch return null;
        if (!local.isValid() or local.moduleIndex() != module.index) return null;
        const local_sid = local.semanticIndex() orelse return null;
        const sem = module.semantic orelse return null;
        if (local_sid >= sem.symbols.items.len or sem.symbols.items[local_sid].kind != .import_binding) return null;
        return local_sid;
    }

    fn helperFactoryScopeZeroShadow(self: *const Linker, m: *const Module, binding: ImportBinding, name: []const u8) bool {
        if (!binding.is_helper or m.wrap_kind != .cjs) return false;
        const sem = if (m.semantic) |*value| value else return false;
        const local = checkedRuntimeHelperImportLocalSid(m, binding);
        const selected = if (sem.scope_maps.len > 0) sem.scope_maps[0].get(name) else null;
        const id = selected orelse {
            for (sem.symbols.items, 0..) |symbol, raw| {
                if (symbol.scope_id.isNone() or symbol.scope_id.toIndex() != 0) continue;
                if (local) |local_id| if (@as(usize, local_id) == raw and symbol.kind == .import_binding) continue;
                self.validateTopLevelOwnerSpelling(m, sem, name, raw) catch continue;
                return true;
            }
            return false;
        };
        if (id >= sem.symbols.items.len) return true;
        // This is a classification gate, not a rename sink. If a present row
        // cannot prove the exact factory-local owner, treat it as a possible
        // shadow so the helper receives a collision-free provider alias.
        self.validateScopeMapOwnerIdentity(m, sem, name, 0, id) catch return true;
        if (sem.symbols.items[id].kind == .import_binding)
            if (local) |local_id| if (id == local_id) return false;
        return true;
    }

    /// Whether the output has another name wherever this file uses the import, so that its own name
    /// is free.
    fn importIsReplaced(
        self: *const Linker,
        m: *const Module,
        binding: ImportBinding,
        symbol: bundler_symbol.SymbolRef,
        imports: *@import("namespace_names.zig").Collector,
    ) !bool {
        if (self.graph.preserve_modules or self.dev_mode) return false;
        const local = symbol.semanticIndex() orelse return false;
        if (self.shared_cjs_imports.readers.contains(bundler_symbol.SymbolID.make(m.index, local))) return true;
        if (binding.kind == .namespace) return false;
        const variable = try imports.singleVariable(m.import_records[binding.import_record_index].resolved, binding.imported_name) orelse return false;
        const found = variable.symbol.semantic;
        const owner = self.graph.getModule(found.module) orelse return false;
        const semantic = owner.semantic orelse return false;
        const id = @backingInt(found.symbol);
        return id < semantic.symbols.items.len and semantic.symbols.items[id].kind != .import_binding;
    }

    /// unified_mangler.mangleAll() 을 호출하기 위한 입력 수집. `(module_index,
    /// symbol_id)` 단위 후보를 개별 생성한다 (이름별 집계 없음). 결과는
    /// caller 가 `deinit` 해야 함.
    /// `files` 가 non-null 이면 그 파일들만 모은다 (#4045 per-chunk mangle): 그래프 번호, 오름차순.
    /// `modules` 와 `bitsets` 는 이 목록의 순서를 따른다. `extra_reserved` 는 cross-chunk import 로
    /// 이 청크에 도입되는 이름 — 청크 내부 mangle 이 그 이름을 재사용하지 않도록 reserved 에
    /// 합친다. 전역 mangle(`computeMangling`)은 `(null, &.{})` 로 호출한다.
    pub fn collectUnifiedInput(
        self: *const Linker,
        files: ?[]const u32,
        extra_reserved: []const []const u8,
    ) !UnifiedCollect {
        // Only callers inspecting the input need a flat list of reserved names.
        var reserved: std.StringHashMapUnmanaged(void) = .empty;
        defer reserved.deinit(self.allocator);
        var collected = try self.collectMangleInput(files, extra_reserved, false, &reserved);
        errdefer collected.deinit();
        collected.reserved_names = try self.allocator.alloc([]const u8, reserved.count());
        var keys = reserved.keyIterator();
        for (collected.reserved_names) |*name| name.* = keys.next().?.*;
        return collected;
    }

    fn collectMangleInput(
        self: *const Linker,
        files: ?[]const u32,
        extra_reserved: []const []const u8,
        skip_empty_scopes: bool,
        reserved: *std.StringHashMapUnmanaged(void),
    ) !UnifiedCollect {
        const um = @import("../../../codegen/unified_mangler.zig");
        // helper module / dead module / sem-less module 모두 같은 빈 입력으로
        // Phase B 를 skip 시킨다.
        const emptyInput = struct {
            fn make(source: []const u8, bitset: std.DynamicBitSet) um.ModuleMangleInput {
                return .{
                    .scopes = &.{},
                    .symbols = &.{},
                    .scope_maps = &.{},
                    .references = &.{},
                    .source = source,
                    .module_scope_symbols = bitset,
                };
            }
        }.make;

        // A build can write many outputs, so this must not look at the files of the others.
        const mod_count = if (files) |list| list.len else self.graph.moduleCount();
        const modules = try self.allocator.alloc(um.ModuleMangleInput, mod_count);
        errdefer self.allocator.free(modules);

        const scopes = try ModuleScopeMasks.init(self.allocator, mod_count);
        errdefer scopes.deinit();
        const bitsets = scopes.items;

        // Store offsets until refs no longer grows, then publish slices.
        var imports: @import("namespace_names.zig").Collector = .{ .linker = self };
        defer imports.deinit();
        var refs: std.ArrayList(um.ImportRef) = .empty;
        errdefer refs.deinit(self.allocator);
        const counts = try self.allocator.alloc(usize, mod_count);
        defer self.allocator.free(counts);
        @memset(counts, 0);

        var candidate_symbols = try std.DynamicBitSet.initEmpty(self.allocator, 0);
        defer candidate_symbols.deinit();
        var hoisted: std.ArrayListUnmanaged(u32) = .empty;
        defer hoisted.deinit(self.allocator);
        var class_name_slices: std.ArrayListUnmanaged([]const @import("../../../codegen/scope_names.zig").ClassName) = .empty;
        errdefer {
            for (class_name_slices.items) |s| self.allocator.free(s);
            class_name_slices.deinit(self.allocator);
        }

        var candidates: std.ArrayListUnmanaged(um.TopLevelCandidate) = .empty;
        errdefer candidates.deinit(self.allocator);
        var jsx_component_sources: std.AutoHashMapUnmanaged(um.ModuleSymKey, void) = .empty;
        defer jsx_component_sources.deinit(self.allocator);

        // 두 set 을 한 module pass 로 채운다:
        //   - exported: candidate 단계 skip filter (entry export + external import 만)
        //   - reserved: Phase A base54 회피 set (위 + non-external import binding 까지)
        // (#2971) zod 의 \`class z\` 가 entry import alias \`z\` 와 충돌한 root cause —
        // inline 처리되어 var 가 안 만들어지더라도 entry source 의 reference 식별자는
        // 그대로 emit 되므로 mangler 가 같은 이름을 다른 binding 의 short name 으로
        // 부여하면 SyntaxError. is_external 무관하게 reserved 에 등록.
        var exported: std.StringHashMapUnmanaged(void) = .empty;
        defer exported.deinit(self.allocator);

        // #4045: cross-chunk import 로 이 청크에 바인딩되는 이름(import binding local /
        // deconflict alias). 청크 내부 mangle 이 같은 이름을 다른 binding 의 short name 으로
        // 부여하면 cross-chunk 참조가 깨진다 → reserved 로 회피.
        for (extra_reserved) |name| {
            try reserved.put(self.allocator, name, {});
        }

        // Scope-hoisted output shares one top-level lexical environment. If a
        // minified top-level declaration reuses an unresolved global name
        // (`Set`, `Promise`, app-provided globals, ...), the declaration is
        // hoisted and shadows that global even in modules evaluated earlier.
        var global_it = self.reserved_globals.keyIterator();
        while (global_it.next()) |name| {
            try reserved.put(self.allocator, name.*, {});
        }

        // Each import is checked against the tree of its own file, by the threads of the build. What its
        // name means for the other files is decided here, in order.
        const Identities = struct {
            linker: *const Linker,
            files: ?[]const u32,
            /// By place, the first row of the file.
            starts: []usize,
            rows: []?Module.CheckedImportBindingIdentity,

            fn step(work: *const @This(), place: usize) void {
                const m = work.linker.getModule(if (work.files) |list| list[place] else @intCast(place)).?;
                if (work.linker.tree_shaker_active and !m.is_included) return;
                for (m.import_bindings, work.rows[work.starts[place]..][0..m.import_bindings.len]) |ib, *row|
                    row.* = m.checkedImportBindingIdentity(ib) catch null;
            }
        };
        const starts = try self.allocator.alloc(usize, mod_count);
        defer self.allocator.free(starts);
        var import_count: usize = 0;
        for (starts, 0..) |*start, place| {
            start.* = import_count;
            import_count += self.getModule(if (files) |list| list[place] else @intCast(place)).?.import_bindings.len;
        }
        const identities: Identities = .{
            .linker = self,
            .files = files,
            .starts = starts,
            .rows = try self.allocator.alloc(?Module.CheckedImportBindingIdentity, import_count),
        };
        defer self.allocator.free(identities.rows);
        module_workers.forEach(if (mod_count < 64) null else self.moduleWorkerIo(), self.graph.runtime.parallelism(self.graph.max_threads), mod_count, &identities, Identities.step);

        for (0..mod_count) |place| {
            const m = self.getModule(if (files) |list| list[place] else @intCast(place)).?;
            // The names of files that are left out do not meet the names here.
            if (self.tree_shaker_active and !m.is_included) continue;
            if (m.is_entry_point) {
                for (m.export_bindings) |eb| {
                    const exported_name = eb.exported_name;
                    const local_name = m.exportBindingLocalName(eb);
                    try exported.put(self.allocator, exported_name, {});
                    try exported.put(self.allocator, local_name, {});
                    try reserved.put(self.allocator, exported_name, {});
                    try reserved.put(self.allocator, local_name, {});
                }
            }
            for (m.import_bindings, identities.rows[starts[place]..][0..m.import_bindings.len]) |ib, identity| {
                if (ib.import_record_index >= m.import_records.len) continue;
                // External import bindings may not have a semantic local symbol when the
                // import is only preserved for output syntax. In that case the scanner
                // local name is the external contract we must not mangle.
                // Reservation consumes a spelling, not a SID. Use the exact
                // scanner-backed identity when available; stale/missing identity
                // falls back to the scanner spelling instead of entering the
                // strict accessor's panic path or trusting a different SID.
                const local_name = if (identity) |known| known.name else ib.local_name;
                if (m.import_records[ib.import_record_index].is_external or self.externalImport(m, ib) != null) {
                    try exported.put(self.allocator, local_name, {});
                } else if (identity) |known| if (try self.importIsReplaced(m, ib, known.symbol, &imports)) continue;
                try reserved.put(self.allocator, local_name, {});
            }
        }

        const helper_modules = @import("../../../runtime_helper_modules.zig");

        // (#4586) run_before_main 모듈 인덱스를 **루프 전 1회** 수집. 아래 per-symbol mangle
        // 제외 판정이 매번 findModuleByPath(O(N))를 재계산하면 O(mod×sym×rbm×N)이 되므로
        // (RN 번들에서 수백만 비교) 집합으로 O(1) 조회한다. run_before_main_files 는 폴리필
        // merge(bundler.zig)까지 반영된 authoritative 리스트.
        var rbm_module_indices: std.AutoHashMapUnmanaged(ModuleIndex, void) = .empty;
        defer rbm_module_indices.deinit(self.allocator);
        for (self.graph.run_before_main_files) |p| {
            if (self.graph.findModuleByPath(p)) |rbm| {
                try rbm_module_indices.put(self.allocator, rbm.index, {});
            }
        }

        // Collect importer-side JSX component requirements before building Phase A
        // candidates. Graph iteration order is not guaranteed to visit a provider
        // after every importer, so discovering these while visiting candidates can
        // leave an already-created provider candidate lowercase-safe by accident.
        var jsx_importer_it = self.graph.modulesIterator();
        while (jsx_importer_it.next()) |importer| {
            if (self.graph.jsx_runtime != .preserve) break;
            for (importer.import_bindings) |ib| {
                if (!preservedJsxImportRequiresUppercase(importer, ib)) continue;

                const source: ?bundler_symbol.SymbolRef = blk: {
                    if (ib.import_record_index < importer.import_records.len) {
                        const target = importer.import_records[ib.import_record_index].resolved;
                        if (!target.isNone()) {
                            if (self.resolveSemanticExportSource(target, ib.imported_name)) |sr| break :blk sr;
                        }
                    }
                    switch (ib.symbol) {
                        .semantic => break :blk ib.symbol,
                        .alias => |a| {
                            if (a.module.isNone()) break :blk null;
                            break :blk self.resolveSemanticExportSource(a.module, ib.imported_name);
                        },
                    }
                };
                if (source) |sr| {
                    if (sr == .semantic) {
                        try jsx_component_sources.put(self.allocator, .{
                            .module_index = @backingInt(sr.semantic.module),
                            .symbol_id = @backingInt(sr.semantic.symbol),
                        }, {});
                    }
                }
            }
        }

        for (0..mod_count) |place| {
            // Cross-chunk 로 참조되는 이름은 extra_reserved 가 이미 보호한다.
            const mi: usize = if (files) |list| list[place] else place;
            const m = self.getModule(@intCast(mi)).?;
            const sem_opt = m.semantic;
            const sym_count = if (sem_opt) |s| s.symbols.items.len else 0;
            bitsets[place] = try std.DynamicBitSet.initEmpty(scopes.arena.allocator(), sym_count);

            // tree-shake 후 dead 로 판정된 모듈은 후보에서 제외 — 짧은 이름 풀이
            // emit 안 될 binding 으로 잠식되는 회귀 방지. tree_shaker_active=false
            // 일 땐 is_included 가 default false 라 잘못 skip 되므로 active 일 때만 가드.
            if (self.tree_shaker_active and !m.is_included) {
                modules[place] = emptyInput(m.source, bitsets[place]);
                continue;
            }

            // #1961 PR 1h: ZNTC runtime helper virtual module 의 top-level 식별자
            // (`$aS` / `$gn` 등) 는 transformer 가 이미 축약 이름으로 emit 한 결과.
            // mangler 가 추가 rename 하면 cross-module binding 이 깨진다 (main 의
            // `$aS` import 호출 site 와 helper 의 var declaration 이 다른 이름).
            // helper module 은 후보 / Phase B 양쪽 skip — modules[place] 는 빈 entry 로 init.
            const is_helper_module = helper_modules.isVirtualId(m.path);
            if (is_helper_module) {
                if (sem_opt) |sem| {
                    if (sem.scopes.len == 0 or !sem.scopes[0].blocksMangling()) {
                        for (sem.symbols.items, 0..) |*sym, si| {
                            const sk = sym.synthetic_kind orelse continue;
                            switch (sk) {
                                .cjs_exports, .cjs_require, .esm_init => {},
                                else => continue,
                            }
                            // (#4532 증상1 minify) preserve-modules 는 래퍼 심볼을 canonical 로 emit
                            // (preserveModulesWrapperChunk) 하므로 mangle 후보에서 제외 — wrapped
                            // 헬퍼 virtual module 도 자기 chunk 라 동일 규칙. 아래 line 1832 의 일반
                            // synthetic 루프 가드와 대칭.
                            if (self.graph.preserve_modules) continue;
                            // RFC #3940 L.4c: dedup key 도 build-scope rename_table 경유. miss → synthetic_name.
                            const key = self.rename_table.get(bundler_symbol.SymbolID.make(@as(ModuleIndex, @fromBackingInt(@intCast(mi))), si)) orelse sym.preferredOutputName(m.source);
                            if (exported.contains(key)) continue;
                            try candidates.append(self.allocator, .{
                                .module_index = @intCast(mi),
                                .symbol_id = @intCast(si),
                                .name = key,
                                .ref_count = @max(1, self.manglingReferenceCount(m.index, si, sym.reference_count)),
                                .module_path = m.path,
                                .requires_uppercase_first_char = self.graph.jsx_runtime == .preserve and sym.requires_uppercase_first_char,
                            });
                        }
                    }
                }
                modules[place] = emptyInput(m.source, bitsets[place]);
                continue;
            }

            if (sem_opt) |sem| {
                // Textual scope aliases can share one exact binding. Keep
                // eligibility/reservation checks, but allocate its Phase A name
                // only once, including the synthetic-symbol pass below.
                if (sym_count > candidate_symbols.capacity()) try candidate_symbols.resize(sym_count, false);
                if (sym_count != 0) candidate_symbols.setRangeValue(.{ .start = 0, .end = sym_count }, false);
                const blocks = sem.scopes.len > 0 and sem.scopes[0].blocksMangling();
                const class_names = try classNamesOf(self.allocator, m, &sem);
                if (class_names.len != 0) class_name_slices.append(self.allocator, class_names) catch |err| {
                    self.allocator.free(class_names);
                    return err;
                };
                if (sem.scope_maps.len > 0) {
                    var sit = sem.scope_maps[0].iterator();
                    while (sit.next()) |entry| {
                        const sym_name = entry.key_ptr.*;
                        const sym_idx_usize = entry.value_ptr.*;
                        // Root-map entries select the exact SID passed to the
                        // mangler. Prove that the row spelling and semantic
                        // owner agree before using it as a candidate or bitset
                        // index; stale aliases must fail closed.
                        try self.validateManglerRootMapOwner(m, &sem, sym_name, sym_idx_usize);
                        if (sym_idx_usize >= sym_count) continue;
                        const sym_idx: u32 = @intCast(sym_idx_usize);

                        // Phase B 는 module scope 심볼 skip (Phase A 담당).
                        bitsets[place].set(sym_idx_usize);

                        if (blocks) continue;
                        // The CJS callback parameter and its body references
                        // share one SymbolId. Keep that identity canonical for
                        // Metro and for the existing wrapper-mangle kill switch.
                        if (m.wrap_kind == .cjs and
                            (self.graph.resolve_cache.platform == .react_native or self.graph.runtime.flags.cjs_wrap_mangle_disabled) and
                            (std.mem.eql(u8, sym_name, "exports") or std.mem.eql(u8, sym_name, "module")))
                        {
                            try reserved.put(self.allocator, sym_name, {});
                            continue;
                        }
                        if (exported.contains(sym_name)) continue;
                        const is_jsx_component = jsx_component_sources.contains(.{
                            .module_index = @intCast(mi),
                            .symbol_id = sym_idx,
                        });
                        if (std.mem.eql(u8, sym_name, "default")) continue;
                        if (std.mem.eql(u8, sym_name, "arguments")) continue;

                        const sym = &sem.symbols.items[sym_idx];
                        // The variable for a member of a CommonJS module is an import that is written.
                        const import_id = bundler_symbol.SymbolID.make(m.index, sym_idx);
                        if (sym.kind == .import_binding and (sym.synthetic_kind != null or !self.shared_cjs_imports.declared.contains(import_id))) continue;
                        // synthetic default 는 아래 별도 루프가 처리 —
                        // 같은 symbol 을 candidates 에 중복 추가하면
                        // mangleAll 의 renames.put 이 이전 value 를 덮어써 leak.
                        if (sym.synthetic_kind == .default_export) continue;
                        const needed = !self.tree_shaker_active or m.isStatementAliveBySym(sym_idx_usize);

                        // RFC #3940 L.4c: dedup key 를 build-scope rename_table 경유 (parity 로 동치).
                        const key = self.rename_table.get(bundler_symbol.SymbolID.make(@as(ModuleIndex, @fromBackingInt(@intCast(mi))), sym_idx)) orelse sym_name;
                        if (exported.contains(key)) continue;

                        if (candidate_symbols.isSet(sym_idx_usize)) continue;
                        candidate_symbols.set(sym_idx_usize);
                        try candidates.append(self.allocator, .{
                            .module_index = @intCast(mi),
                            .symbol_id = sym_idx,
                            .name = key,
                            .ref_count = self.manglingReferenceCount(m.index, sym_idx, sym.reference_count) + (self.shared_cjs_imports.declared.get(import_id) orelse 0),
                            .needed = needed,
                            .written_anywhere = sym.synthetic_kind != null or !usesAreReferences(sym, sym_idx, &sem, class_names),
                            .module_path = m.path,
                            .requires_uppercase_first_char = self.graph.jsx_runtime == .preserve and
                                (sym.requires_uppercase_first_char or is_jsx_component),
                        });
                    }
                }

                const HoistedCtx = struct {
                    list: *std.ArrayListUnmanaged(u32),
                    allocator: std.mem.Allocator,
                    fn add(c: @This(), _: []const u8, symbol_index: u32) anyerror!void {
                        try c.list.append(c.allocator, symbol_index);
                    }
                };
                hoisted.clearRetainingCapacity();
                try self.forEachHoistedBlockOwner(m, HoistedCtx, .{ .list = &hoisted, .allocator = self.allocator }, HoistedCtx.add);
                for (hoisted.items) |sym_idx| {
                    // Phase B would name them like locals of the module.
                    bitsets[place].set(sym_idx);
                    if (blocks or (self.tree_shaker_active and !m.isStatementAliveBySym(sym_idx))) continue;
                    const sym = &sem.symbols.items[sym_idx];
                    const key = self.rename_table.get(bundler_symbol.SymbolID.make(m.index, sym_idx)) orelse sym.nameText(m.source);
                    if (exported.contains(key) or candidate_symbols.isSet(sym_idx)) continue;
                    candidate_symbols.set(sym_idx);
                    try candidates.append(self.allocator, .{
                        .module_index = @intCast(mi),
                        .symbol_id = sym_idx,
                        .name = key,
                        .ref_count = self.manglingReferenceCount(m.index, sym_idx, sym.reference_count),
                        .written_anywhere = sym.synthetic_kind != null or !usesAreReferences(sym, sym_idx, &sem, class_names),
                        .module_path = m.path,
                        .requires_uppercase_first_char = self.graph.jsx_runtime == .preserve and sym.requires_uppercase_first_char,
                    });
                }

                if (!blocks) {
                    for (sem.symbols.items, 0..) |*sym, si| {
                        const sk = sym.synthetic_kind orelse continue;
                        switch (sk) {
                            .implicit_arguments => continue,
                            .default_export, .cjs_exports, .cjs_require, .esm_init, .namespace_iife_parameter, .enum_iife_parameter, .runtime_helper_preamble, .runtime_helper_import, .worklet_factory_local, .enum_iife_member, .cjs_wrapper_exports_parameter, .cjs_wrapper_module_parameter, .cjs_runtime_factory, .cjs_runtime_internal_local, .esm_runtime_internal_local, .esm_interop_runtime_internal_local, .hmr_runtime_internal_local, .bundler_runtime_helper, .require_shim_local, .optional_catch_binding, .stage3_metadata_binding, .stage3_class_this_binding, .stage3_class_decorator_binding, .stage3_member_decorator_binding, .generator_state_parameter, .class_super_parameter, .new_target_capture_binding, .this_capture_binding, .arguments_capture_binding, .class_self_write_binding, .class_self_alias_binding, .anonymous_class_export_binding, .anonymous_class_expression_binding, .block_scoping_loop_binding, .for_of_step_binding, .object_super_home_binding, .block_scoping_loop_ret_binding, .tagged_template_function_binding, .standalone_temp_binding, .standalone_generated_binding, .lexical_initialization_flag => {},
                        }
                        // Tagged-template caches are ordinary program-scope
                        // function declarations and were already collected from
                        // scope_maps[0] above. Their post-graph marker carries the
                        // output-name hint; it must not add a second mangle
                        // candidate for the same exact SymbolId.
                        if (sk == .tagged_template_function_binding) continue;
                        if (sk == .runtime_helper_import) {
                            if (sym.kind != .import_binding or sym.scope_id.isNone() or
                                sym.scope_id.toIndex() != 0 or sym.output_name_hint.len == 0 or
                                !std.mem.eql(u8, sym.synthetic_name, sym.output_name_hint))
                                return error.InvalidRuntimeHelperImportMangleBinding;
                            // Generated helper import locals are owned by the program
                            // scope even when a same-spelled user binding occupies the
                            // scope map's single textual key. Include both exact IDs in
                            // the minifier's module-scope candidate set.
                            bitsets[place].set(si);
                        }
                        if (sk == .runtime_helper_import and self.shared_cjs_imports.readers.contains(bundler_symbol.SymbolID.make(m.index, si))) continue;
                        if (sk == .enum_iife_member) continue;
                        if (sk == .cjs_runtime_internal_local) continue;
                        if (sk == .esm_runtime_internal_local) continue;
                        if (sk == .esm_interop_runtime_internal_local) continue;
                        if (sk == .hmr_runtime_internal_local) continue;
                        // The graph-wide CJS runtime helper is emitted by the
                        // preamble; reserveCjsRuntimeName assigns its selected
                        // output spelling to the canonical helper SymbolId.
                        if (sk == .cjs_runtime_factory) continue;
                        // The graph-level binary helper is assigned explicitly
                        // by reserveToBinaryRuntimeName, not a source scope map.
                        if (sk == .bundler_runtime_helper) continue;
                        // The createRequire import local is output-unit scoped
                        // and receives its exact name during preamble emission.
                        if (sk == .require_shim_local) continue;
                        // Unshadowed CJS callback parameters have a compatibility
                        // alias in the source root map and are candidates there.
                        // A lexical conflict keeps its parameter in the virtual
                        // callback scope and receives an explicit collision-free
                        // rename in assignCjsWrapperParameterAliases above.
                        if (sk == .cjs_wrapper_exports_parameter or sk == .cjs_wrapper_module_parameter) continue;
                        if (sk == .namespace_iife_parameter or sk == .enum_iife_parameter or sk == .runtime_helper_preamble) {
                            // Keep virtual output-owned binding names reserved
                            // so another linked symbol cannot capture them.
                            try reserved.put(self.allocator, sym.synthetic_name, {});
                            continue;
                        }
                        // default_export 는 wrapper 와 달리 cross-module emit 보장이 없다 — ref=0 이면 대개
                        // binding 도 없다. 네임스페이스 객체나 래퍼 밖의 getter 만 읽는 것은 있으므로 다른
                        // 이름 뒤에 받는다.
                        const needed = sk != .default_export or self.manglingReferenceCount(m.index, si, sym.reference_count) > 0;
                        // (#4532 증상1 minify) preserve-modules 는 래퍼 심볼(exports_X/init_X/
                        // require_X)을 **canonical(미-mangle) 이름**으로 emit 한다 —
                        // `preserveModulesWrapperChunk`(chunks.zig #4528)가 wrapper export/declaration
                        // 을 `wrapperNamesFor(em, null)`(rename_table 미사용)로 직접 찍는다. mangle
                        // 하면 본문(codegen rename)은 `var n={}`·`__export(n,…)` 인데 wrapper export
                        // 는 canonical `exports_b` 라 undefined → ReferenceError. splitting 은 wrapper
                        // 를 rename_table 경유로 브리지하므로 mangle 해도 일관돼 제외하지 않는다.
                        // default_export 는 canonical wrapper 경로가 아니라 일반 export 브리지라 제외 안 함.
                        if (self.graph.preserve_modules and sk != .default_export) continue;
                        // (#4586) run_before_main 모듈의 래퍼 init/require 는 entry 청크가 **cross-chunk**
                        // 로 참조(emitRunBeforeMainCrossImports)하는데 per-chunk mangle 은 그걸 모른다.
                        // mangle 하면 common 청크는 `exports.n`(mangled)인데 entry 는 canonical `init_X`
                        // 를 참조 → `init_X is not a function`(#4579 계열 rename_table 타이밍). RBM 은
                        // 드물어(RN) canonical 유지의 size 비용 무시 가능 → mangle 후보서 제외.
                        if ((sk == .esm_init or sk == .cjs_require) and rbm_module_indices.contains(m.index)) continue;
                        // RFC #3940 L.4c: dedup key 를 build-scope rename_table 경유 (parity 로 동치).
                        const key = self.rename_table.get(bundler_symbol.SymbolID.make(@as(ModuleIndex, @fromBackingInt(@intCast(mi))), si)) orelse sym.preferredOutputName(m.source);
                        if (exported.contains(key)) continue;

                        // 래퍼 심볼(`init_<path>`, `exports_<path>`)은 소스 AST가 아니라
                        // 번들러가 직접 emit하므로 semantic reference_count가 보통 0이다.
                        // 그래도 선언과 cross-module 호출에 실제로 등장하고 RN 번들에서는
                        // 매우 길어지므로, 작은 0이 아닌 가중치로 최상위 망글 후보에 남긴다.
                        const weighted_count = self.manglingReferenceCount(m.index, si, sym.reference_count) +
                            (self.shared_cjs_imports.declared.get(bundler_symbol.SymbolID.make(m.index, si)) orelse 0);
                        const ref_count: u32 = if ((sk == .cjs_exports or sk == .cjs_require or sk == .esm_init or sk == .default_export) and weighted_count == 0)
                            1
                        else
                            weighted_count;

                        if (candidate_symbols.isSet(si)) continue;
                        candidate_symbols.set(si);
                        const object_can_go = sk == .cjs_exports and m.wrap_kind == .esm and !m.is_entry_point and m.dynamic_importers.items.len == 0;
                        // Phase A owns this actual synthetic SID even when its
                        // lexical scope is nested. Phase B must not rename it again.
                        bitsets[place].set(si);
                        try candidates.append(self.allocator, .{
                            .module_index = @intCast(mi),
                            .symbol_id = @intCast(si),
                            .name = key,
                            .ref_count = ref_count,
                            .needed = needed and !(object_can_go and weighted_count == 0),
                            .found_by_text = object_can_go,
                            .written_anywhere = sk != .runtime_helper_import and sk != .default_export,
                            .module_path = m.path,
                            .requires_uppercase_first_char = self.graph.jsx_runtime == .preserve and sym.requires_uppercase_first_char,
                        });
                    }
                }

                // Only local name assignment and the optional audit consume
                // the written import references. Phase A still sees the full
                // symbol, scope and candidate tables for this module.
                const skip_locals = skip_empty_scopes and bitsets[place].count() == sym_count;
                const start = refs.items.len;
                if (!skip_locals) try @import("written_names.zig").append(self, m, &imports, &refs);
                counts[place] = refs.items.len - start;

                modules[place] = .{
                    .scopes = sem.scopes,
                    .symbols = sem.symbols.items,
                    .scope_maps = sem.scope_maps,
                    .references = sem.references,
                    .source = m.source,
                    .module_scope_symbols = bitsets[place],
                    .class_names = class_names,
                    .skip_local_names = skip_locals,
                    // Without the pass over the whole graph a file is still transformed when it is written.
                    .references_are_final = m.transform_cache != null,
                    .block_scopes = !self.graph.transform_options_base.unsupported.block_scoping,
                    .wrapper_isolated = m.wrap_kind.isWrapped(),
                    .preserve_jsx_components = self.graph.jsx_runtime == .preserve,
                };
            } else {
                modules[place] = emptyInput(m.source, bitsets[place]);
            }
        }

        var remaining = refs.items;
        for (modules, counts) |*module, count| {
            module.cross_module_imports = remaining[0..count];
            remaining = remaining[count..];
        }
        std.debug.assert(remaining.len == 0);

        if (jsx_component_sources.count() != 0) for (candidates.items) |*candidate| {
            if (jsx_component_sources.contains(.{
                .module_index = candidate.module_index,
                .symbol_id = candidate.symbol_id,
            })) candidate.requires_uppercase_first_char = true;
        };

        const top_level = try candidates.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(top_level);
        return .{
            .top_level_candidates = top_level,
            .modules = modules,
            .scopes = scopes,
            .reserved_names = &.{},
            .import_refs = refs,
            .class_name_slices = try class_name_slices.toOwnedSlice(self.allocator),
            .allocator = self.allocator,
        };
    }

    /// The classes of a file whose name stands for two symbols, see `scope_names.ClassName`.
    fn classNamesOf(allocator: std.mem.Allocator, m: *const Module, sem: *const @import("../graph/module.zig").ModuleSemanticData) ![]const @import("../../../codegen/scope_names.zig").ClassName {
        var pairs: std.ArrayListUnmanaged(@import("../../../codegen/scope_names.zig").ClassName) = .empty;
        errdefer pairs.deinit(allocator);
        const ast = if (m.ast) |*value| value else return pairs.toOwnedSlice(allocator);
        const ids = if (m.transform_cache) |cache| cache.symbol_ids else sem.symbol_ids;
        var classes = sem.class_self_symbol_map.iterator();
        while (classes.next()) |entry| {
            if (entry.key_ptr.* >= ast.nodes.items.len) continue;
            const node = ast.nodes.items[entry.key_ptr.*];
            if (node.tag != .class_declaration and node.tag != .class_expression) continue;
            const name = ast.extra_data.items[node.data.extra + @import("../../../parser/ast.zig").ClassExtra.name];
            if (name >= ids.len) continue;
            const outer = ids[name] orelse continue;
            if (outer != entry.value_ptr.*) try pairs.append(allocator, .{ .inner = entry.value_ptr.*, .outer = outer });
        }
        return pairs.toOwnedSlice(allocator);
    }

    /// Whether the references of the file show every place where the name of a variable stands.
    /// The body of a class has its own symbol for the name.
    fn usesAreReferences(symbol: *const @import("../../../semantic/symbol.zig").Symbol, id: u32, sem: *const @import("../graph/module.zig").ModuleSemanticData, class_names: []const @import("../../../codegen/scope_names.zig").ClassName) bool {
        if (!symbol.decl_flags.is_class or sem.class_self_symbol_map.count() == 0) return true;
        return for (class_names) |pair| {
            if (pair.outer == id) break true;
        } else false;
    }

    /// minify 활성화 시, scope hoisting 후 모든 top-level 이름을 짧은 이름으로 교체.
    /// computeRenames 이후에 호출해야 함 (충돌 해결 완료 상태).
    ///
    /// #1760: unified `mangleAll()` 한 번의 호출로 top-level + nested 모두 결정.
    /// Phase A 결과는 `rename_table` 에 주입, Phase B 결과는
    /// linker 필드에 보관되어 `metadata.buildMetadataForAst` 가 조회 (Step 3c).
    pub fn computeMangling(self: *Linker) !void {
        var scope = profile.begin(.link_compute_mangling);
        defer scope.end();
        try self.collectReservedGlobals();
        // The graph knows more about its imports than when the names were chosen.
        self.namespace_members.clear(self.allocator);
        // 전역 mangle: 청크 필터 없음(null), cross-chunk 예약 없음.
        try self.runUnifiedMangle(null, &.{});
    }

    /// 입력 수집 → 이름 축약 → Phase A 주입 → Phase B 보관 시퀀스.
    /// 전역(`computeMangling`)과 per-chunk(`computeChunkMangling`)가 공유한다. 호출자가
    /// `files`/`extra_reserved` 와 `reserved_globals`(전역=collectReservedGlobals,
    /// per-chunk=청크 unresolved)를 미리 세팅한다.
    fn runUnifiedMangle(
        self: *Linker,
        files: ?[]const u32,
        extra_reserved: []const []const u8,
    ) !void {
        const diagnostics = self.mangle_report != null or self.graph.runtime.trace.enabled(.mangle_audit);
        var reserved: std.StringHashMapUnmanaged(void) = .empty;
        defer reserved.deinit(self.allocator);
        try reserved.ensureTotalCapacity(self.allocator, self.reserved_globals.count());
        var collected = try self.collectMangleInput(files, extra_reserved, !diagnostics, &reserved);
        // takeScopes transfers the only data kept by the linker.
        defer collected.deinit();

        var result = try unified_mangler.mangleAllWithReserved(self.allocator, .{
            .trace = self.graph.runtime.trace,
            .modules = collected.modules,
            .files = files orelse &.{},
            .top_level_candidates = collected.top_level_candidates,
        }, &reserved);
        // result 소유권을 linker 로 이관 (deinit 은 linker.deinit 이 담당).
        errdefer result.deinit();

        try self.injectPhaseARenames(collected.top_level_candidates, &result);

        // mangle_report / mangle_dump 진단은 *전역* mangle(files==null)에서만 낸다.
        // per-chunk(splitting)에서 내면 top_level 이 청크마다 덮어써지고 recordNested 가
        // 모듈을 청크 수만큼 중복 기록한다 — 리팩터 전 computeChunkMangling 은 두 블록 다
        // 없었으므로 동작 보존.
        if (files == null) {
            if (self.mangle_report) |r| {
                r.top_level = result.phase_a;
                r.top_level_reserved_pool = result.phase_a.reserved_size;
                for (result.phase_b_modules, 0..) |stats, mi| {
                    const m = self.getModule(@intCast(mi)) orelse continue;
                    try r.recordNested(m.path, stats);
                }
            }
        }

        if (files == null and self.graph.runtime.trace.enabled(.mangle_dump)) {
            self.graph.runtime.trace.print(.mangle_dump, "module\tsymbol_id\torig\tmangled\tref_count\tkind\tmod_included\n", .{});
            for (collected.top_level_candidates) |cand| {
                const key: unified_mangler.ModuleSymKey = .{ .module_index = cand.module_index, .symbol_id = cand.symbol_id };
                const mangled = result.renames.get(key) orelse cand.name;
                const cand_mod = self.getModule(cand.module_index) orelse continue;
                const sem = cand_mod.semantic orelse continue;
                if (cand.symbol_id >= sem.symbols.items.len) continue;
                const sym = &sem.symbols.items[cand.symbol_id];
                const kind_str = if (sym.synthetic_kind) |sk| @tagName(sk) else "user";
                self.graph.runtime.trace.print(.mangle_dump, "{s}\t{d}\t{s}\t{s}\t{d}\t{s}\t{}\n", .{
                    cand_mod.path,
                    cand.symbol_id,
                    cand.name,
                    mangled,
                    cand.ref_count,
                    kind_str,
                    cand_mod.is_included,
                });
            }
        }

        self.unified_result = result;
        self.unified_module_scopes = collected.takeScopes();
    }

    /// The rename table and the mangler result can be cleared separately.
    /// Keep one allocation for all the table's short names. The mangler
    /// already knows the total length, including unchanged candidates.
    fn injectPhaseARenames(
        self: *Linker,
        candidates: []const unified_mangler.TopLevelCandidate,
        result: *const unified_mangler.UnifiedMangleResult,
    ) !void {
        if (result.renames.count() == 0) return;
        try self.canonical_strings.ensureUnusedCapacity(self.allocator, 1);
        var storage = try self.allocator.alloc(u8, result.phase_a.slot_name_length_sum);
        self.canonical_strings.appendAssumeCapacity(storage);
        for (candidates) |cand| {
            const key: unified_mangler.ModuleSymKey = .{ .module_index = cand.module_index, .symbol_id = cand.symbol_id };
            const mangled = result.renames.get(key) orelse continue;
            const cand_mod = self.getModule(cand.module_index) orelse continue;
            const sem = cand_mod.semantic orelse continue;
            if (cand.symbol_id >= sem.symbols.items.len) continue;
            // Each (file, symbol) must occur only once in the candidate list.
            if (mangled.len > storage.len) return error.InvalidMangleCandidate;
            const name = storage[0..mangled.len];
            @memcpy(name, mangled);
            storage = storage[mangled.len..];
            const id = bundler_symbol.SymbolID.make(cand_mod.index, cand.symbol_id);
            try self.registerCanonical(id, name);
        }
    }

    /// 다른 모듈의 리네임 대상으로 이미 할당된 이름인지 O(1) 확인.
    fn isCanonicalNameTaken(self: *const Linker, name: []const u8) bool {
        return self.canonical_names_used.contains(name);
    }

    // ── cross-chunk 전역 일관 네이밍(RFC #3940 / #4101) ─────────────────────────

    /// `(canonical_module, export_name)` 의 cross-chunk 전역 이름을 등록. `global_name` 은
    /// owned(caller 가 dupe 해 넘김) — 맵이 소유하고 `clearCrossChunkGlobalNames`/`deinit` 에서
    /// 해제. `export_name` 키는 borrow(export binding 소유, bundle 수명 안정).
    pub fn putCrossChunkGlobalName(self: *Linker, module_index: u32, export_name: []const u8, global_name: []const u8) !void {
        const gop = try self.cross_chunk_global_names.getOrPut(self.allocator, module_index);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        // 같은 (mod, name) 재등록 시 이전 owned value 해제(leak 방지).
        if (try gop.value_ptr.fetchPut(self.allocator, export_name, global_name)) |old| {
            self.allocator.free(old.value);
        }
    }

    /// cross-chunk 전역 이름 조회. 없으면 null(호출처는 기존 per-chunk fallback).
    pub fn getCrossChunkGlobalName(self: *const Linker, module_index: u32, export_name: []const u8) ?[]const u8 {
        const inner = self.cross_chunk_global_names.get(module_index) orelse return null;
        return inner.get(export_name);
    }

    /// (#4572) per-chunk consumer-local import 이름 등록. `local_name` 을 맵이 dupe 소유.
    /// key 는 `(canonical_module, export_name)` — import 블록이 그 sym 을 소비자-로컬로 deconflict
    /// 한 이름(예 `tag$3`). `export_name` 키는 borrow(sym.name, bundle 수명).
    pub fn putConsumerImportLocal(self: *Linker, module_index: u32, export_name: []const u8, local_name: []const u8) !void {
        try self.putConsumerImportTarget(module_index, export_name, local_name, .binding, null);
    }

    /// Only the live-import producer builds this expression from its actual
    /// namespace holder and export key; consumers do not infer roles from text.
    /// property_value is an ECMAScript StringValue, never an identifier or
    /// quoted-literal spelling. Backslashes and quote characters stay data.
    pub fn putConsumerImportMember(self: *Linker, module_index: u32, export_name: []const u8, namespace_name: []const u8, property_value: []const u8) !void {
        const names = @import("identifier_name.zig");
        if (!try names.isBindingName(self.allocator, namespace_name, isReservedName) or
            !std.unicode.utf8ValidateSlice(property_value)) return error.InvalidConsumerImportMember;
        const access = if (std.mem.indexOfScalar(u8, property_value, '\\') == null and names.isIdentifierName(property_value))
            try std.fmt.allocPrint(self.allocator, ".{s}", .{property_value})
        else blk: {
            const quoted_value = try std.json.Stringify.valueAlloc(self.allocator, property_value, .{});
            defer self.allocator.free(quoted_value);
            break :blk try std.fmt.allocPrint(self.allocator, "[{s}]", .{quoted_value});
        };
        defer self.allocator.free(access);
        const expression = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ namespace_name, access });
        defer self.allocator.free(expression);
        try self.putConsumerImportTarget(module_index, export_name, expression, .namespace_member_expression, null);
    }

    /// The synchronous producer owns the physical require path and public
    /// StringValue key. Read at reference time, even during importer reentry.
    /// The comma removes the namespace receiver for imported calls and tags.
    pub fn putConsumerImportRequireMember(self: *Linker, module_index: u32, export_name: []const u8, accessor: []const u8, key: []const u8, namespace: []const u8) !void {
        const identifiers = @import("identifier_name.zig");
        if (!try identifiers.isBindingName(self.allocator, accessor, isReservedName) or
            !try identifiers.isBindingName(self.allocator, namespace, isReservedName)) return error.InvalidConsumerImportMember;
        const quoted_key = try std.json.Stringify.valueAlloc(self.allocator, key, .{});
        defer self.allocator.free(quoted_key);
        const expression = try std.fmt.allocPrint(self.allocator, "(0,({s}||{s}())[{s}])", .{ namespace, accessor, quoted_key });
        defer self.allocator.free(expression);
        try self.putConsumerImportTarget(module_index, export_name, expression, .namespace_member_expression, if (self.graph.preserve_modules) .pm_require_member else .split_require_member);
    }

    /// Cross-chunk public names identify properties. For a mutable lexical
    /// export the consumer must read the selected property on every access.
    pub fn splitLexicalRead(self: *const Linker, consumer: u32, provider: u32, name: []const u8) ?[]const u8 {
        if (self.format == .esm or self.graph.preserve_modules or !self.isCrossChunkConsumer(consumer, provider)) return null;
        const target = self.getConsumerImportTarget(provider, name) orelse return null;
        if (target.role != .namespace_member_expression or target.producer != .split_require_member) return null;
        return target.text;
    }

    fn reserveSplitLexicalGetterGlobal(self: *Linker) !void {
        if (self.format != .esm and self.graph.code_splitting and !self.graph.preserve_modules)
            try self.reserved_globals.put(self.allocator, "Object", {});
    }

    pub fn putConsumerImportRequireDefault(self: *Linker, module_index: u32, export_name: []const u8, accessor: []const u8) !void {
        if (!try @import("identifier_name.zig").isBindingName(self.allocator, accessor, isReservedName)) return error.InvalidConsumerImportMember;
        const expression = try std.fmt.allocPrint(self.allocator, "{s}()", .{accessor});
        defer self.allocator.free(expression);
        try self.putConsumerImportTarget(module_index, export_name, expression, .namespace_member_expression, .pm_require_default);
    }

    fn putConsumerImportTarget(self: *Linker, module_index: u32, export_name: []const u8, text: []const u8, role: ConsumerImportRole, producer: ?ConsumerImportProducer) !void {
        const dup = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(dup);
        const gop = try self.consumer_import_local.getOrPut(self.allocator, module_index);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        errdefer if (!gop.found_existing) {
            gop.value_ptr.deinit(self.allocator);
            _ = self.consumer_import_local.remove(module_index);
        };
        if (try gop.value_ptr.fetchPut(self.allocator, export_name, .{ .text = dup, .role = role, .producer = producer })) |old| {
            self.allocator.free(old.value.text);
        }
    }

    pub fn getConsumerImportTarget(self: *const Linker, module_index: u32, export_name: []const u8) ?ConsumerImportTarget {
        const inner = self.consumer_import_local.get(module_index) orelse return null;
        return inner.get(export_name);
    }

    /// Compatibility projection for existing import-emission callers.
    pub fn getConsumerImportLocal(self: *const Linker, module_index: u32, export_name: []const u8) ?[]const u8 {
        return if (self.getConsumerImportTarget(module_index, export_name)) |target| target.text else null;
    }

    /// (#4572) per-chunk 리셋 — 다음 청크 import 블록 전에 owned value 해제.
    pub fn clearConsumerImportLocal(self: *Linker) void {
        var reads = self.split_factory_reads.valueIterator();
        while (reads.next()) |read| self.allocator.free(read.*);
        self.split_factory_reads.clearRetainingCapacity();
        var it = self.consumer_import_local.valueIterator();
        while (it.next()) |inner| {
            var vit = inner.valueIterator();
            while (vit.next()) |v| self.allocator.free(v.text);
            inner.deinit(self.allocator);
        }
        self.consumer_import_local.clearRetainingCapacity();
    }

    /// (#4120) consumer 모듈과 canonical 모듈이 *다른* 청크에 있는지. `module_to_chunk` 가
    /// 세팅된 splitting emit 경로에서만 의미 있고, 미세팅(단일번들/finalize)이면 false(=same-chunk).
    /// 둘 중 하나라도 청크 미배정(.none)이면 보수적으로 false(기존 same-chunk preamble 유지).
    pub fn usesCjsLiveWrapperNamespaces(self: *const Linker) bool {
        if (self.graph.preserve_modules or self.useDevModuleRegistry()) return false;
        // Split IIFE, UMD and AMD chunks have `exports` like CommonJS files.
        return self.format == .cjs or (self.code_splitting and self.format.isWrappedFormat());
    }

    /// Whether the exports object of the module is its namespace for every reader, because
    /// `import * as` reads that one. Other modules have an object of their own.
    pub fn exportsAreNamespace(self: *const Linker, target: u32) bool {
        if (self.useDevModuleRegistry()) return false;
        const module = self.getModule(target) orelse return false;
        if (module.wrap_kind != .esm) return false;
        if (self.graph.preserve_modules) return self.format == .cjs;
        // Names of CommonJS files are copied onto the exports when the file runs, nowhere else.
        return self.usesCjsLiveWrapperNamespaces() or self.commonjs_names.contains(module.index);
    }

    /// Reads that object behind a file that only passes it on, and so does not run the module.
    pub fn allocExportsNamespace(self: *const Linker, target: u32) ![]const u8 {
        const module = self.getModule(target) orelse return error.MissingWrapperSymbol;
        const init_name = module.getInitName(&self.rename_table) orelse return error.MissingWrapperSymbol;
        const exports_name = module.getExportsName(&self.rename_table) orelse return error.MissingWrapperSymbol;
        return std.fmt.allocPrint(self.allocator, "({s}(),{s})", .{ init_name, exports_name });
    }

    /// Whether a CommonJS consumer in another file must read `export_name` of a
    /// lazily initialized ES module through that module's namespace object.
    /// Copying the value would freeze an export that its module assigns again.
    pub fn readsWrappedExportThroughNamespace(self: *const Linker, owner: *const Module, export_name: []const u8) bool {
        if (owner.wrap_kind != .esm) return false;
        if (self.usesCjsLiveWrapperNamespaces()) return true;
        if (self.format != .cjs or self.useDevModuleRegistry()) return false;
        // In a circle the consumer runs while the owner is still running and has not set the export.
        if (owner.isInCycle()) return true;
        const binding = owner.findExportBinding(export_name) orelse return false;
        const index = owner.exportBindingSemanticIndex(binding.*) orelse return false;
        const semantic = owner.semantic orelse return false;
        const symbol = &semantic.symbols.items[index];
        return symbol.write_count > 0 and !symbol.decl_flags.is_const;
    }

    /// Whether imports from `owner` are read from its exports object. In dev they always are: the
    /// code of an update is evaluated on its own and sees no variable of a bundle that is a module
    /// script, and a running bundle may know the variable by a name from before an edit.
    pub fn readsThroughDevExports(self: *const Linker, owner: *const Module) bool {
        return owner.wrap_kind == .esm and self.useDevModuleRegistry();
    }

    /// The exports object of `owner`: `exports_x`, or its registry entry where chunks are split.
    /// `emitter.UpdateImports` declares the former in the code of an update.
    pub fn allocDevExports(self: *const Linker, owner: *const Module) ![]const u8 {
        if (self.code_splitting)
            return std.fmt.allocPrint(self.allocator, "{s}[\"{s}\"].exports", .{ self.currentHmrRuntimeInternalNames().modules, owner.dev_id });
        return owner.allocExportsName(self.allocator, &self.rename_table);
    }

    /// A read of one export. The comma keeps a call from passing the object as `this`.
    pub fn allocDevExportRead(self: *const Linker, owner: *const Module, target: SymbolRef) ![]const u8 {
        const exports = try self.allocDevExports(owner);
        defer self.allocator.free(exports);
        const access = try preamble_writer.allocMemberAccess(self.allocator, target.export_name);
        defer self.allocator.free(access);
        const member = target.synthetic_member orelse
            return std.fmt.allocPrint(self.allocator, "(0,{s}{s})", .{ exports, access });
        const member_access = try preamble_writer.allocMemberAccess(self.allocator, member);
        defer self.allocator.free(member_access);
        return std.fmt.allocPrint(self.allocator, "(0,{s}{s}{s})", .{ exports, access, member_access });
    }

    pub fn isCrossChunkConsumer(self: *const Linker, consumer_mod: u32, canonical_mod: u32) bool {
        const m2c = self.module_to_chunk orelse return false;
        if (consumer_mod >= m2c.len or canonical_mod >= m2c.len) return false;
        const cc = m2c[consumer_mod];
        const pc = m2c[canonical_mod];
        if (cc.isNone() or pc.isNone()) return false;
        return cc != pc;
    }

    /// (#4502) `module_index → ChunkIndex` raw 조회. 청크 컨텍스트가 없거나(단일 번들 /
    /// preserve_modules) 미배정이면 `.none`. `ns_inline_cache` 의 emitter-청크 키 계산에 쓴다.
    pub fn chunkOfModule(self: *const Linker, mod_idx: u32) types.ChunkIndex {
        const m2c = self.module_to_chunk orelse return .none;
        if (mod_idx >= m2c.len) return .none;
        return m2c[mod_idx];
    }

    /// 전역 이름 맵 비우기 — owned value 해제 + inner 맵 deinit.
    pub fn clearCrossChunkGlobalNames(self: *Linker) void {
        var keys = self.lazy_entry_keys.valueIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.lazy_entry_keys.clearRetainingCapacity();
        // Namespace-global names borrow the owned values below. Remove their temporary
        // reservation before freeing those values so no namespace-name key dangles.
        var ns_it = self.ns_shared_global_names.iterator();
        while (ns_it.next()) |entry| {
            if (self.ns_shared_inline_cache.get(entry.key_ptr.module.toU32())) |shared| {
                if (!std.mem.eql(u8, shared.var_name, entry.value_ptr.*)) _ = self.ns_shared_var_names.remove(entry.value_ptr.*);
            } else _ = self.ns_shared_var_names.remove(entry.value_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.ns_shared_global_names.clearRetainingCapacity();
        var it = self.cross_chunk_global_names.valueIterator();
        while (it.next()) |inner| {
            var vit = inner.valueIterator();
            while (vit.next()) |v| self.allocator.free(v.*);
            inner.deinit(self.allocator);
        }
        self.cross_chunk_global_names.clearRetainingCapacity();
    }

    /// Assign an export's canonical spelling from its scanner-owned SymbolRef.
    /// Return false only for a non-local export, whose alias identity is owned by
    /// the export-chain path and may still use the legacy name contract.
    fn putCanonicalNameForLocalExport(
        self: *Linker,
        module_index: u32,
        exported_name: []const u8,
        value: []const u8,
    ) !bool {
        const module = self.getModule(module_index) orelse return false;
        const export_binding = module.findExportBinding(exported_name) orelse {
            self.allocator.free(value);
            return error.BundlerCanonicalExportBindingMissing;
        };
        if (export_binding.kind != .local) return false;
        const symbol_index = module.findLocalExportSemanticIndex(exported_name) orelse {
            self.allocator.free(value);
            return error.BundlerLocalExportIdentityMissing;
        };
        const symbol_id = bundler_symbol.SymbolID.make(module.index, symbol_index);
        try self.assignSymbolCanonical(symbol_id, value);
        return true;
    }

    fn putCanonicalNameForOwner(self: *Linker, owner: NameOwner, value: []const u8) !void {
        const symbol_id = owner.symbol_id orelse {
            self.allocator.free(value);
            return error.MissingCanonicalNameOwnerSymbolId;
        };
        try self.assignSymbolCanonical(symbol_id, value);
        try self.reserved_globals.put(self.allocator, value, {});
    }

    /// SymbolID 에 최종 이름(canonical)을 할당하는 단일 write sink. value 소유권을
    /// canonical_strings로 이전 (deinit까지 보관). 같은 id 에 이전 이름이 있으면
    /// used set에서만 제거 후 `rename_table` 에 재기록한다.
    ///
    /// RFC #3940 Sub-PR-L.5c — `Symbol.canonical_name` field 제거 후 rename_table 이 유일 store.
    /// 호출처(owner의 exact SymbolId/computeMangling)는 모두 valid id(`SymbolID.make(real,real)`).
    fn assignSymbolCanonical(self: *Linker, id: bundler_symbol.SymbolID, value: []const u8) !void {
        try self.canonical_strings.append(self.allocator, value);
        try self.registerCanonical(id, value);
    }

    /// Called only after canonical_strings owns the spelling or its buffer.
    fn registerCanonical(self: *Linker, id: bundler_symbol.SymbolID, value: []const u8) !void {
        if (id.isValid()) {
            if (self.rename_table.get(id)) |prior| _ = self.canonical_names_used.fetchRemove(prior);
        }
        try self.canonical_names_used.put(self.allocator, value, {});
        if (id.isValid()) try self.rename_table.put(self.allocator, id, value);
    }

    /// `assignSymbolCanonical` 의 reuse-hit 전용 변형 — emit 이 소비하는 `rename_table` 만
    /// 채운다. 단일 호출처 = `injectPreservedRenames`(reuse-hit, `PreservedRenames` 스냅샷,
    /// `IncrementalBundler.preserved_renames` 수명).
    ///
    /// 두 가지를 생략한다(reuse-hit 정밀화):
    ///  1. `canonical_strings.append` — `value` 는 스냅샷 소유라 linker.deinit 가 free 하면
    ///     안 됨(double-free/dangling 방지). rename_table/canonical_names_used 는 값 미소유라 put 안전.
    ///  2. `canonical_names_used.put`/`fetchRemove` — `canonical_names_used` 는 deconflict 의
    ///     `isCanonicalNameTaken`(=`findAvailableCandidate`) 만 읽는데, reuse-hit 은 computeRenames/
    ///     deconflict 를 통째로 skip 한다 → 이 맵은 reuse-hit 에서 *write-only(dead)*. 매 entry 의
    ///     put 은 낭비라 생략(lInj 절감). canonical_names_used 는 per-build(deinit) 라 다음 빌드에도
    ///     영향 없음. (fresh rename_table 이라 prior 도 없어 fetchRemove 도 dead.)
    fn assignSymbolCanonicalBorrowed(self: *Linker, id: bundler_symbol.SymbolID, value: []const u8) !void {
        if (id.isValid()) try self.rename_table.put(self.allocator, id, value);
    }

    /// nested-scope binding(scope_maps[1..]) 의 모든 이름을 1-pass 로 순회한다.
    /// `hasNestedBinding`(단일 lookup) 과 `moduleFingerprint`(G5 nested 이름집합)의 **공유
    /// 입력 소스** — 둘이 보는 scope 1+ 집합이 정확히 같도록 단일 정의로 묶는다
    /// (드리프트 = G5 가 shadow pass 가 실제로 보는 것과 어긋남 = 정확성 버그).
    /// scope_maps[0](모듈 스코프)은 여기선 제외.
    ///
    /// ⚠️ 단, `moduleFingerprint` 는 이 함수의 출력에 더해 **CJS 소비자의 scope-0** 이름을 별도
    /// seed(0xc1)로 추가 fold 한다(#4538 — CJS scope-0 도 `resolveWrapperConsumerShadows` 의
    /// shadow 대상). 즉 CJS 모듈에선 G5 fingerprint 가 이 함수 출력의 **상위집합**이다 — 이건
    /// 의도된 것이지 드리프트가 아니다(scope-0 은 별도 seed 라 상쇄 안 됨).
    fn forEachNestedBindingName(
        m: *const Module,
        comptime Ctx: type,
        ctx: Ctx,
        comptime cb: fn (Ctx, []const u8) anyerror!void,
    ) !void {
        const sem = m.semantic orelse return;
        for (sem.scope_maps, 0..) |scope_map, scope_idx| {
            if (scope_idx == 0) continue;
            var it = scope_map.iterator();
            while (it.next()) |e| try cb(ctx, e.key_ptr.*);
        }
    }

    /// 모듈의 중첩 스코프 (비-모듈 스코프) 에 해당 이름이 존재하는지 확인.
    /// esbuild/rolldown/rollup 과 동일하게 semantic.scope_maps 직접 scan — scope 깊이는
    /// 보통 1~10 정도라 별도 cache 없이 충분.
    // pub: shared_namespace.zig (RFC #3399 PR-2) 가 동일 scan 을 재사용 (단일 소스 — 복제 제거).
    // 순회하는 scope_maps[1..] 집합은 `forEachNestedBindingName` 과 동일해야 한다
    // (moduleFingerprint G5 해시가 같은 집합을 본다). 여기는 early-return lookup 이라
    // 별도 구현이지만 *순회 범위*(scope_idx != 0)는 한 군데서만 바뀌도록 주석으로 고정.
    pub fn hasNestedBinding(self: *const Linker, module_index: u32, name: []const u8) bool {
        // computeRenames 빌드한 union set 이 있으면 O(1) 멤버십. set 은 scope_maps[1..] 모든 키의
        // 정확한 union 이라 아래 스캔과 *동일* 결과(byte-identical). 미존재(per-chunk/빌드 전)면 스캔.
        if (self.nested_binding_cache.get(module_index)) |set| return set.contains(name);
        const m = self.getModule(module_index) orelse return false;
        const sem = m.semantic orelse return false;
        for (sem.scope_maps, 0..) |scope_map, scope_idx| {
            if (scope_idx == 0) continue;
            if (scope_map.get(name) != null) return true;
        }
        return false;
    }

    pub fn preserveRuntimeHelperImportIsShadowed(
        self: *const Linker,
        consumer_module_index: u32,
        helper_module_index: u32,
        export_name: []const u8,
        binding_name: []const u8,
    ) bool {
        const helper_modules = @import("../../../runtime_helper_modules.zig");
        const helper_module = self.getModule(helper_module_index) orelse return false;
        if (!helper_modules.isVirtualId(helper_module.path)) return false;
        if (self.getCrossChunkGlobalName(helper_module_index, export_name) != null) return false;
        if (self.hasNestedBinding(consumer_module_index, binding_name)) return true;
        const consumer = self.getModule(consumer_module_index) orelse return false;
        const provider_sid = helper_module.findLocalExportSemanticIndex(export_name) orelse return false;
        const provider_sem = helper_module.semantic orelse return false;
        if (provider_sid >= provider_sem.symbols.items.len) return false;
        for (consumer.import_bindings) |binding| {
            if (!binding.is_helper) continue;
            const resolved = self.getResolvedBinding(consumer_module_index, binding.local_span) orelse continue;
            if (resolved.canonical.module_index != helper_module.index or
                !std.mem.eql(u8, resolved.canonical.export_name, export_name)) continue;
            // The installed binding can be missing during graph reuse. Its exact
            // scanner-owned node still authorizes this import's semantic SID;
            // never use a stale stored SID or a same-spelling scope entry here.
            _ = checkedRuntimeHelperImportLocalSid(consumer, binding) orelse continue;
            if (self.helperFactoryScopeZeroShadow(consumer, binding, binding_name)) return true;
        }
        return false;
    }

    pub fn preserveRuntimeHelperImportAliasAvailable(self: *const Linker, consumer_module_index: u32, name: []const u8) bool {
        if (self.isReservedOrGlobal(name) or self.isCanonicalNameTaken(name)) return false;
        for (self.global_identifiers) |global| {
            if (std.mem.eql(u8, global, name)) return false;
        }
        const module = self.getModule(consumer_module_index) orelse return false;
        const sem = module.semantic orelse return false;
        if (sem.unresolved_references.contains(name)) return false;
        for (sem.scope_maps) |scope_map| {
            if (scope_map.contains(name)) return false;
        }
        return true;
    }

    /// RFC #3399 PR-2: namespace `X.member` → exp.local 직접 재작성(ns-object
    /// 제거) 이 shadow-safe 한 빌드 경로인가. 안전성은 측정 우연이 아니라
    /// **mangler invariant**: `collectUnifiedInput` 이 namespace target export
    /// 를 항상 importer 의 cross_module_imports 로 등록 → `unified_mangler` 가
    /// 그 mangled 이름을 importer per-module reserved 에 넣어 nested local 이
    /// 절대 같은 이름을 받지 않음 (Debug panic 으로 기계 증명). 단 이는
    /// mangle 활성 시에만 성립 — 비-minify/dev/preserve-modules 는 exp.local
    /// 이 source 이름 그대로라 importer nested binding 과 자기-shadow 충돌
    /// 실재 → 보수적 shadow-skip 유지. 세 플래그 모두 graph 단일 출처에서
    /// 읽어 dev_mode 출처 혼용을 방지한다.
    pub fn nsMemberRewriteSafe(self: *const Linker) bool {
        return self.graph.minify_identifiers and
            !self.graph.preserve_modules and
            !self.graph.dev_mode;
    }

    /// ECMAScript 예약어 + CJS 런타임 + 브라우저/Node 주요 글로벌인지 확인.
    /// 브라우저 글로벌(window, document 등)은 unresolved_references 자동 수집의 안전망.
    /// (해당 글로벌을 참조하지 않는 모듈에서 선언하면 unresolved에 안 잡히므로)
    /// comptime StaticStringMap으로 O(1) 조회.
    pub fn isReservedName(name: []const u8) bool {
        const map = comptime std.StaticStringMap(void).initComptime(.{
            // ECMAScript 예약어 (keywords + future reserved words)
            .{ "break", {} },       .{ "case", {} },       .{ "catch", {} },      .{ "class", {} },
            .{ "const", {} },       .{ "continue", {} },   .{ "debugger", {} },   .{ "default", {} },
            .{ "delete", {} },      .{ "do", {} },         .{ "else", {} },       .{ "enum", {} },
            .{ "export", {} },      .{ "extends", {} },    .{ "false", {} },      .{ "finally", {} },
            .{ "for", {} },         .{ "function", {} },   .{ "if", {} },         .{ "import", {} },
            .{ "in", {} },          .{ "instanceof", {} }, .{ "new", {} },        .{ "null", {} },
            .{ "return", {} },      .{ "super", {} },      .{ "switch", {} },     .{ "this", {} },
            .{ "throw", {} },       .{ "true", {} },       .{ "try", {} },        .{ "typeof", {} },
            .{ "var", {} },         .{ "void", {} },       .{ "while", {} },      .{ "with", {} },
            .{ "yield", {} },       .{ "let", {} },        .{ "static", {} },     .{ "implements", {} },
            .{ "interface", {} },   .{ "package", {} },    .{ "private", {} },    .{ "protected", {} },
            .{ "public", {} },      .{ "await", {} },
            // ECMAScript 특수 식별자 (키워드는 아니지만 변수명으로 사용하면 문제)
                 .{ "undefined", {} },  .{ "NaN", {} },
            .{ "Infinity", {} },    .{ "arguments", {} },  .{ "eval", {} },
            // CJS 런타임 식별자 — 번들러가 합성하는 __commonJS/__require에서 사용.
            // semantic analyzer의 unresolved에 잡히지 않으므로 항상 예약.
                  .{ "require", {} },
            .{ "module", {} },      .{ "exports", {} },    .{ "__filename", {} }, .{ "__dirname", {} },
            // 브라우저/Node 공통 글로벌 — scope hoisting에서 재선언 방지.
            // unresolved_references에 잡히지 않는 경우를 대비한 안전망.
            .{ "window", {} },      .{ "document", {} },   .{ "self", {} },       .{ "globalThis", {} },
            .{ "location", {} },    .{ "navigator", {} },  .{ "console", {} },    .{ "setTimeout", {} },
            .{ "setInterval", {} }, .{ "fetch", {} },      .{ "process", {} },    .{ "global", {} },
        });
        return map.has(name);
    }

    /// JS 예약어이거나 자동 수집된 글로벌 이름인지 확인.
    /// scope hoisting 시 이름 충돌 판별에 사용. isReservedName(키워드) + reserved_globals(미해결 참조).
    fn isReservedOrGlobal(self: *const Linker, name: []const u8) bool {
        return isReservedName(name) or self.reserved_globals.contains(name);
    }

    /// export의 실제 local_name을 조회. default export에서 "default" → "greet" 등.
    /// #1338 Phase 4c-1: linker.export_map 해시 대신 Module 레지스트리 사용.
    /// 모듈당 export 선형 스캔 (< 20개 수준).
    pub fn getExportLocalName(self: *const Linker, module_index: u32, exported_name: []const u8) ?[]const u8 {
        const m = self.getModule(module_index) orelse return null;
        const eb = m.findExportBinding(exported_name) orelse return null;
        return m.exportBindingLocalName(eb.*);
    }

    /// #4535: 한 모듈의 **local** emit-영향 상태를 해시한다(자기 자신만; 전이성은 아래 deep-fold 가
    /// 담당). `computeEmitFingerprints` 가 완성된 SCC dependency table 로 합성하고, 그 값을
    /// `compiled_cache.computeInputHash` 가 각 resolved import 대상마다 접어, provider 의 wrap_kind
    /// flip / 인라인 상수값 변경 / canonical 이름 변경이 **re-export barrel 을 통해서도** 소비자
    /// 캐시 키에 반영되게 한다(증분 emit 캐시 stale 방지).
    ///
    /// ⚠️ **non-dev 전용** — dev 는 모듈을 registry(path-id)로 래핑해 provider 변경이 소비자
    /// 바이트를 안 바꾸므로 stale 재사용이 정답이다. folding 은 emitter 가 `!dev_mode` 에서만 건넨다.
    pub fn emitFingerprint(self: *const Linker, m: *const Module) u64 {
        var h: u64 = 0x4535;
        // 1. Module-level emit-영향 사실 (interop/wrap/reachability/TLA).
        h = h *% 31 +% @as(u64, @backingInt(m.wrap_kind));
        h = h *% 31 +% @as(u64, @intFromBool(m.plain));
        h = h *% 31 +% @as(u64, @backingInt(m.exports_kind));
        h = h *% 31 +% @as(u64, @intFromBool(m.has_cjs_export_signal));
        h = h *% 31 +% @as(u64, @intFromBool(m.can_skip_cjs_default_interop));
        // ⚠️ is_included(tree-shaking)는 증분 경로에서 빌드 간 비결정적(store 재사용 시 stale)이라
        // fingerprint 에서 제외 — provider dead/alive 는 소비자의 used_export_names(computeInputHash
        // 가 이미 해시) + path-set clear(incremental.zig)로 커버된다.
        h = h *% 31 +% @as(u64, @intFromBool(m.uses_top_level_await));
        h = h *% 31 +% @as(u64, @intFromBool(m.isInCycle()));
        // #4545 (hole 2): CJS provider 가 다른 청크에 넘기는 값의 interop 모드(node `__toESM(...,1)` vs babel
        // `__toESM(...)`)와, 값을 넘길 수 있는지는 importer **모두**가 정한다(`sharedCjsInterop`). 이건
        // **importer 방향** 의존이라 dep-방향 Merkle deep-fold 가 못 잡는다: 한 importer 의 def_format
        // (esm↔cjs) 이 flip 되면 이 CJS provider 를 소비하는 **다른 소비자**의 식이 바뀌는데 그 소비자
        // source/fp 는 그대로라 stale-hit. provider 의 local fp 에 접으면 own-index fold 가 provider 자기
        // 청크의 materialize(writeCjsInteropMaterialize)를, per-record/deep fold 가 소비자를 invalidation 한다.
        // importers 는 emit 前 확정이라 fp 시점 호출 안전.
        if (m.wrap_kind == .cjs) {
            const importers = self.cjsImporters(m);
            h = h *% 31 +% @as(u64, @backingInt(importers.static)) * 4 + @backingInt(importers.dynamic);
        }
        // #4545 code-review [1]: 소비자 **자기** def_format 기반 interop(`cjsInteropMode`, metadata.zig
        // — `__toESM(require_P(),1)`↔`__toESM(require_P())`)는 per-module preamble 에 박혀 compiled_cache
        // 로 캐시된다. `.js` 소비자의 def_format 은 package.json "type" 에서 파생되므로 source/mtime 이
        // 불변인 채 "type"(module↔commonjs)만 바뀌면 interop 모드가 flip → default import 오바인딩
        // (`module.exports` 전체 vs `.default`). def_format 을 자기 fp 에 접어 own-index fold 로 re-emit.
        // (provider 쪽 `cjsImporters` 는 cross-chunk/entry 경로용으로 위에서 별도 접음.) 단조 안전.
        h = h *% 31 +% @as(u64, @backingInt(m.def_format));
        // 2. 래퍼명(cross-chunk deconflict 결과 — 소비자 preamble 이 이 이름을 호출/참조).
        if (m.getRequireName(&self.rename_table)) |n| h ^= std.hash.Wyhash.hash(0x11, n);
        if (m.getInitName(&self.rename_table)) |n| h ^= std.hash.Wyhash.hash(0x12, n);
        if (m.getExportsName(&self.rename_table)) |n| h ^= std.hash.Wyhash.hash(0x13, n);
        for (self.cjs_member_locals.items) |local| {
            if (local.exporter == m.index.toU32()) h = h *% 31 +% std.hash.Wyhash.hash(0x14, local.name);
        }
        for (m.import_bindings) |binding| {
            const symbol = binding.local_symbol.semanticIndex() orelse continue;
            const id = bundler_symbol.SymbolID.make(m.index, symbol);
            if (self.shared_cjs_imports.readers.contains(id)) h = h *% 31 +% std.hash.Wyhash.hash(0x15, self.rename_table.get(id) orelse "");
        }
        // 3. export 별: exported_name + 자기 canonical local + 자기 인라인 const 값.
        //    ⚠️ **order-dependent 누산**(`h*31 +% eh`) — export 순서가 소비자의 inline namespace
        //    object 속성 순서(`{a,b}` vs `{b,a}`)를 바꾸므로 재정렬도 감지해야 한다. export_bindings
        //    는 파싱(binding_scanner) 소스 순서라 빌드 간 결정적. (re-export 의 origin 상태는 여기서
        //    chain-resolve 하지 않는다 — deep-fold 가 origin.deep 을 접어 전이성을 담당.)
        const mi: u32 = m.index.toU32();
        for (m.export_bindings) |eb| {
            var eh: u64 = std.hash.Wyhash.hash(0x21, eb.exported_name);
            if (self.getCanonicalForExport(eb, mi)) |canonical| eh ^= std.hash.Wyhash.hash(0x22, canonical);
            // 소비자가 인라인하는 const 값 — buildCrossModuleConstValues 의 provider-side read 와 동일.
            if (m.semantic) |sem| {
                if (self.getCanonicalForExport(eb, mi) != null) {
                    if (m.exportBindingSemanticIndex(eb)) |sidx| {
                        const sym = sem.symbols.items[sidx];
                        eh ^= (@as(u64, @backingInt(sym.const_kind)) +% 1) *% 0x9e3779b1;
                        eh ^= @as(u64, sym.write_count) *% 0x100000001b3;
                        if (sym.const_kind == .number) {
                            eh ^= std.hash.Wyhash.hash(0x24, sem.numericConstText(@intCast(sidx)));
                        }
                    }
                }
            }
            h = h *% 31 +% eh;
        }
        // #4545 (hole 3): 이 모듈이 `import * as ns` 의 target 이면 합성 shared-ns var 이름
        // (`t_ns`/`t_ns_2` …)이 소비자 body 의 `ns.member` 재작성에 박힌다. 그 이름은 전-모듈
        // 동명-base 충돌 rank 로 결정되는데(makeUniqueSharedNsVarNameLocked) 이는 dep 방향이
        // 아니라 **전역 collision 구성**(다른 모듈 추가/삭제)에 의존해 deep-fold 가 못 잡는다.
        // build-variable 입력(rank)만 target 의 local fp 에 접어 deep-fold 로 소비자 invalidation.
        // ns-target 게이트·rank-only·단조안전 근거는 `shared_namespace.sharedNsRankHash` 참조.
        h = h *% 31 +% shared_namespace.sharedNsRankHash(self, mi);
        return h;
    }

    /// Caller-owned complete ModuleIndex table. Acyclic folds retain their
    /// existing values; cyclic members consume a complete SCC digest, never
    /// an on-stack local fallback. Allocation failure publishes no table.
    pub fn computeEmitFingerprints(self: *const Linker, allocator: std.mem.Allocator) ![]u64 {
        return @import("emit_fingerprints.zig").compute(self, allocator);
    }

    /// For every module a digest of the names that the bundle gives to its own variables. The set
    /// of all names does not show it when two files trade theirs. Caller-owned.
    pub fn ownNameHashes(self: *const Linker, allocator: std.mem.Allocator) ![]u64 {
        const hashes = try allocator.alloc(u64, self.graph.moduleCount());
        @memset(hashes, 0);
        var renames = self.rename_table.map.iterator();
        while (renames.next()) |entry| {
            const id = entry.key_ptr.*;
            hashes[id.module.toUsize()] +%= std.hash.Wyhash.hash(@backingInt(id.inner), entry.value_ptr.*);
        }
        if (self.unified_result) |*result| {
            var mangled = result.renames.iterator();
            while (mangled.next()) |entry| {
                const key = entry.key_ptr.*;
                hashes[key.module_index] +%= std.hash.Wyhash.hash(key.symbol_id, entry.value_ptr.*);
            }
            for (0..hashes.len) |module| {
                const place = result.placeOf(@intCast(module)) orelse continue;
                for (0..result.nested[place].len) |symbol| {
                    if (result.nestedName(place, symbol)) |name| hashes[module] +%= std.hash.Wyhash.hash(symbol, name);
                }
            }
        }
        return hashes;
    }

    /// `Module.findExportBinding` without looking at every export of a large file.
    pub fn findExport(self: *const Linker, m: *const Module, name: []const u8) ?*const ExportBinding {
        const exports = m.export_bindings;
        const index = m.index.toUsize();
        const is_mapped = exports.len > 8 and index < self.mapped_exports.items.len and
            self.mapped_exports.items[index].ptr == exports.ptr and self.mapped_exports.items[index].len == exports.len;
        if (!is_mapped or std.mem.eql(u8, name, "*")) return m.findExportBinding(name);
        const entry = self.export_map.get(.{ .module_index = m.index.toU32(), .name = name }) orelse return null;
        return &exports[entry.position];
    }

    /// Consume the export-map producer's actual source binding or alias receipt.
    /// The public key selects an ExportBinding, never a lexical SymbolId.
    /// Late canonical names remain owned by the known SID or original AliasId.
    pub fn getCanonicalForExport(self: *const Linker, eb: ExportBinding, module_index: u32) ?[]const u8 {
        const owner = self.getModule(module_index) orelse return null;
        const actual = self.findExport(owner, eb.exported_name) orelse return null;
        if (!std.meta.eql(actual.*, eb)) return null;
        return self.canonicalOfExport(owner, actual);
    }

    fn canonicalOfExport(self: *const Linker, owner: *const Module, actual: *const ExportBinding) ?[]const u8 {
        const receipt = self.canonical_export_receipts.get(@intFromPtr(actual)) orelse {
            // Split-entry guards are installed after the source export map.
            // Their registered AST producer already owns an exact binding
            // receipt; absence from this earlier map is not lexical authority.
            if (self.graph.entry_guard_ast_provider) |provider| if (provider.module_index == owner.index) {
                const known = @import("../symbol/canonical_export.zig").Receipt.capture(self, owner, actual) catch return null;
                return known.localName(self) catch null;
            };
            // This compatibility branch has no analyzer or source AST and
            // performs no lexical lookup, even when a spelling is reserved.
            if (owner.ast == null and owner.semantic == null) return materializedPublicName(actual.local_name);
            return null;
        };
        return receipt.localName(self) catch null;
    }

    /// SymbolRef 기반 canonical name 조회 facade. #1328 Phase 4c-3.
    /// - alias: AliasTable이 canonical_name 소유 → 직접 반환 (별도 모델).
    /// - semantic: build-scope `rename_table` 조회 (RFC #3940 — `Symbol.canonical_name` field 는
    ///   L.5c 에서 제거됨). bounds 밖이면 null.
    /// 리네임 안 됐으면 null — caller가 원본 이름으로 fallback.
    pub fn getCanonicalByRef(self: *const Linker, ref: bundler_symbol.SymbolRef) ?[]const u8 {
        if (!ref.isValid()) return null;
        const m = self.graph.getModule(ref.moduleIndex()) orelse return null;
        return switch (ref) {
            .alias => |a| blk: {
                const t = if (m.alias_table) |*at| at else break :blk null;
                break :blk if (t.hasCanonicalName(a.symbol)) t.getCanonicalName(a.symbol) else null;
            },
            .semantic => |s| blk: {
                const sem = m.semantic orelse break :blk null;
                const idx: u32 = @backingInt(s.symbol);
                if (idx >= sem.symbols.items.len) break :blk null;
                break :blk self.rename_table.get(bundler_symbol.SymbolID.make(s.module, idx));
            },
        };
    }

    // ================================================================
    // Metadata 빌드 — linker/metadata.zig로 위임
    // ================================================================
    const metadata_mod = @import("metadata.zig");
    pub const buildSkipNodes = metadata_mod.buildSkipNodes;
    pub const buildMetadataForAst = metadata_mod.buildMetadataForAst;
    pub const buildMetadataForAstWithHolderReservations = metadata_mod.buildMetadataForAstWithHolderReservations;
    pub const buildRequireRewrites = metadata_mod.buildRequireRewrites;
    pub const buildFinalExports = metadata_mod.buildFinalExports;
    pub const selectedFinalImportLocal = metadata_mod.selectedFinalImportLocal;
    pub const ConstValuesProfile = metadata_mod.ConstValuesProfile;
    pub const ConstProviderCollector = metadata_mod.ConstProviderCollector;
    pub const buildCrossModuleConstValues = metadata_mod.buildCrossModuleConstValues;
    pub const buildCrossModuleConstValuesProfiled = metadata_mod.buildCrossModuleConstValuesProfiled;
    pub const finalizeNamespaceData = metadata_mod.finalizeNamespaceData;
    pub const buildDevMetadataForAst = metadata_mod.buildDevMetadataForAst;
    pub const buildMetadata = metadata_mod.buildMetadata;

    fn buildExportMap(self: *Linker) !void {
        var scope = profile.begin(.link_build_export_map);
        defer scope.end();
        const receipts = &self.canonical_export_receipts;
        receipts.clearRetainingCapacity();

        // Count the immutable inputs before taking any pointers into the
        // table. A star contributes no public name and a type has no receipt.
        const module_count = self.graph.moduleCount();
        const starts = try self.allocator.alloc(ExportCapture.Start, module_count);
        defer self.allocator.free(starts);
        var counts: ExportCapture.Start = .{ .entry = 0, .receipt = 0 };
        self.mapped_exports.clearRetainingCapacity();
        try self.mapped_exports.appendNTimes(self.allocator, &.{}, module_count);
        for (starts, 0..) |*start, i| {
            start.* = counts;
            const m = self.getModule(@intCast(i)) orelse continue;
            const actual = self.moduleAtMut(@intCast(i)) orelse return error.InvalidCrossChunkExport;
            if (actual != m) return error.InvalidCrossChunkExport;
            if (actual.semantic) |*sem| _ = sem.captureOwnerToken();
            self.mapped_exports.items[i] = m.export_bindings;
            for (m.export_bindings) |*binding| {
                if (std.mem.eql(u8, binding.exported_name, "*")) continue;
                counts.entry = std.math.add(u32, counts.entry, 1) catch return error.OutOfMemory;
                if (ExportReceipt.required(m, binding)) counts.receipt += 1;
            }
        }
        if (receipts.entries.capacity < counts.receipt)
            try receipts.entries.setCapacity(self.canonical_export_allocator, counts.receipt);
        const hashes = try self.allocator.alloc(u64, counts.entry);
        defer self.allocator.free(hashes);
        const entries = try self.export_map.prepare(self.allocator, counts.entry);

        // Both tables get their rows from the threads of the build, and then the index over them.
        errdefer receipts.clearRetainingCapacity();
        receipts.entries.len = counts.receipt;
        const rows = receipts.entries.slice();
        var capture: ExportCapture = .{
            .linker = self,
            .starts = starts,
            .entries = entries,
            .hashes = hashes,
            .receipt_keys = rows.items(.key),
            .receipts = rows.items(.value),
        };
        module_workers.forEach(self.moduleWorkerIo(), self.graph.runtime.parallelism(self.graph.max_threads), module_count, &capture, ExportCapture.step);
        self.export_map.index(hashes);
        try capture.failed.check();
        try receipts.reIndex(self.canonical_export_allocator);
    }

    /// Describes the exports of one file after the other. Checking who owns an export reads only its
    /// own file, and the places of the rows are known before.
    const ExportCapture = struct {
        const Start = struct { entry: u32, receipt: u32 };

        linker: *const Linker,
        /// By module, the first rows of its exports.
        starts: []const Start,
        entries: []ExportEntry,
        hashes: []u64,
        receipt_keys: []usize,
        receipts: []ExportReceipt,
        failed: module_workers.FirstError(@import("../symbol/canonical_export.zig").Error) = .{},

        fn step(self: *ExportCapture, index: usize) void {
            const module = self.linker.getModule(@intCast(index)) orelse return;
            const start = self.starts[index];
            var row = start.entry;
            for (module.export_bindings, 0..) |binding, position| {
                if (std.mem.eql(u8, binding.exported_name, "*")) continue;
                self.entries[row] = .{ .binding = binding, .module_index = .fromUsize(index), .position = @intCast(position) };
                self.hashes[row] = @import("export_map.zig").ExportMap.hashOf(&self.entries[row]);
                row += 1;
            }
            const end = if (index + 1 < self.starts.len) self.starts[index + 1].receipt else self.receipts.len;
            ExportReceipt.captureModule(self.linker, module, self.receipt_keys[start.receipt..end], self.receipts[start.receipt..end]) catch |err|
                self.failed.set(index, err);
        }
    };

    pub const PreparedCanonicalExports = struct {
        const Receipt = @import("../symbol/canonical_export.zig").Receipt;
        const Update = struct { old_key: usize, source: Receipt, candidate_before: ExportBinding, value: Receipt };
        linker: *Linker,
        source: *const Module,
        candidate: *const Module,
        source_bindings: []const ExportBinding,
        storage: []Update,
        count: usize,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *PreparedCanonicalExports) void {
            self.allocator.free(self.storage);
        }
        pub fn isCurrent(self: *const PreparedCanonicalExports) bool {
            if (self.linker.getModule(self.source.index.toU32()) != self.source or
                self.source.export_bindings.ptr != self.source_bindings.ptr or self.source.export_bindings.len != self.source_bindings.len) return false;
            for (self.storage[0..self.count]) |update| {
                const actual = self.linker.canonical_export_receipts.get(update.old_key) orelse return false;
                if (!std.meta.eql(actual, update.source) or !std.meta.eql(update.source.binding.*, update.source.before) or
                    !std.meta.eql(update.value.binding.*, update.candidate_before)) return false;
                if (self.source.semantic == null or self.source.semantic.?.owner_token != update.source.owner_token or
                    self.candidate.semantic == null or self.candidate.semantic.?.owner_token != update.value.owner_token or
                    self.candidate.index != self.source.index or self.candidate.codegen_output_owner != self.source.codegen_output_owner) return false;
            }
            return true;
        }
        /// Module publication has installed these exact prepared target rows.
        pub fn publishAssumePrepared(self: *const PreparedCanonicalExports) void {
            for (self.storage[0..self.count]) |update| std.debug.assert(self.linker.canonical_export_receipts.swapRemove(update.old_key));
            for (self.storage[0..self.count]) |update| {
                std.debug.assert(@import("../chunk/cross_chunk_export.zig").registered(self.source, update.value.binding));
                self.linker.canonical_export_receipts.putAssumeCapacity(@intFromPtr(update.value.binding), update.value);
            }
        }
    };

    /// Preserve export-map authority across the producer's detached COW rows.
    /// Each target is paired by its original row position and exact carrier/SID;
    /// public spelling is only compared, never used to rediscover an identity.
    pub fn prepareCanonicalModulePublication(self: *Linker, source: *const Module, candidate: *const Module) !PreparedCanonicalExports {
        if (self.getModule(source.index.toU32()) != source or source == candidate or candidate.index != source.index or
            source.export_bindings.len != candidate.export_bindings.len or source.ast == null or candidate.ast == null or
            source.ast.?.source.ptr != candidate.ast.?.source.ptr or source.ast.?.source.len != candidate.ast.?.source.len) return error.InvalidCrossChunkExport;
        const allocator = self.canonical_export_allocator;
        const storage = try allocator.alloc(PreparedCanonicalExports.Update, source.export_bindings.len);
        errdefer allocator.free(storage);
        var count: usize = 0;
        for (source.export_bindings, candidate.export_bindings) |*before, *after| {
            const key = @intFromPtr(before);
            const receipt = self.canonical_export_receipts.get(key) orelse {
                if (!ExportReceipt.required(source, before)) continue;
                return error.InvalidCrossChunkExport;
            };
            if (receipt.owner != source or receipt.binding != before) return error.InvalidCrossChunkExport;
            // A target row cannot take another registered carrier's address.
            if (@intFromPtr(after) != key and self.canonical_export_receipts.contains(@intFromPtr(after))) return error.InvalidCrossChunkExport;
            storage[count] = .{ .old_key = key, .source = receipt, .candidate_before = after.*, .value = try receipt.preparePublication(self, candidate, after, allocator) };
            count += 1;
        }
        // Publication first removes these exact old keys, then inserts the
        // same number of distinct target rows. Existing capacity is sufficient;
        // preparation never reallocates or mutates the live receipt cache.
        return .{ .linker = self, .source = source, .candidate = candidate, .source_bindings = source.export_bindings, .storage = storage, .count = count, .allocator = allocator };
    }

    /// Strict output lowering happens after the initial link. Publish only
    /// its validated actual-role mutation into already captured source receipts.
    pub fn publishCanonicalStrictFunctionReceipts(self: *Linker) !void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const Receipt = @import("../symbol/canonical_export.zig").Receipt;
        const Update = struct { target: *Receipt, value: Receipt };
        var pending: std.ArrayList(Update) = .empty;
        var modules = self.graph.modulesIterator();
        while (modules.next()) |owner| {
            const sem = owner.semantic orelse continue;
            if (sem.strict_output_context.functions.len == 0) continue;
            const ast = if (owner.ast) |*value| value else return error.InvalidCrossChunkExport;
            if (std.debug.runtime_safety) try @import("strict_function_context.zig").validateContext(ast, sem, scratch.allocator());
            var roles: std.AutoHashMapUnmanaged(@import("../../../semantic/symbol.zig").SymbolId, *const @import("strict_function_context.zig").Role) = .empty;
            for (sem.strict_output_context.functions) |*role| {
                const slot = try roles.getOrPut(scratch.allocator(), role.symbol);
                if (slot.found_existing) return error.InvalidStrictFunctionRole;
                slot.value_ptr.* = role;
            }
            for (owner.export_bindings) |*binding| {
                if (binding.symbol.moduleIndex() != owner.index) continue;
                const sid = binding.symbol.semanticIndex() orelse continue;
                const role = roles.get(@fromBackingInt(sid)) orelse continue;
                const receipt = self.canonical_export_receipts.getPtr(@intFromPtr(binding)) orelse continue;
                if (receipt.owner != owner or receipt.binding != binding) return error.InvalidCrossChunkExport;
                var prepared = receipt.*;
                switch (receipt.role) {
                    .local => |provider| {
                        const original = switch (provider.role) {
                            .semantic, .entry_guard => |known| known.original,
                            else => return error.InvalidCrossChunkExport,
                        };
                        if (!std.meta.eql(receipt.before, original)) return error.InvalidCrossChunkExport;
                        prepared.role = .{ .local = try provider.prepareStrictOutputFunction(self, role, scratch.allocator()) };
                    },
                    else => return error.InvalidCrossChunkExport,
                }
                prepared.before = binding.*;
                try pending.append(scratch.allocator(), .{ .target = receipt, .value = prepared });
            }
        }
        // All role/source checks and allocations precede the no-fail publish.
        for (pending.items) |update| update.target.* = update.value;
    }

    /// The bundled file of which `ib` reads one export. A namespace is linked member by member.
    fn namedImportSource(m: *const Module, ib: ImportBinding) ?ModuleIndex {
        if (ib.callsite_target != null or ib.kind == .namespace or ib.import_record_index >= m.import_records.len) return null;
        const source = m.import_records[ib.import_record_index].resolved;
        return if (source.isNone()) null else source; // external 또는 미해석
    }

    /// Where the imports and the passed on exports of each file lead. No file stores anything that
    /// another one reads here, so the threads of the build share them.
    const ImportEnds = struct {
        const Row = struct {
            provided: ?SymbolRef = null,
            /// Whether an external module can have the value.
            outside: bool = false,
            /// See `importTargetHash`.
            hash: u64 = 0,
        };

        linker: *const Linker,
        /// The path of each file as a hash.
        paths: []u64,
        /// By module, where its rows begin.
        starts: []const u32,
        rows: []Row,
        /// By module, the sum of the hashes of what it passes on.
        passed_on: []u64,
        /// Results of files with more imports than `ResolvedBindings` keeps in a short list.
        wide: std.atomic.Value(u32) = .init(0),

        fn hashPath(self: *ImportEnds, index: usize) void {
            self.paths[index] = if (self.linker.getModule(@intCast(index))) |module| modulePathHash(module.path) else 0;
        }

        fn step(self: *ImportEnds, index: usize) void {
            const l = self.linker;
            self.passed_on[index] = 0;
            const m = l.getModule(@intCast(index)) orelse return;
            var found: u32 = 0;
            for (m.import_bindings, self.rows[self.starts[index]..][0..m.import_bindings.len]) |ib, *row| {
                row.* = .{};
                const source = namedImportSource(m, ib) orelse continue;
                // re-export 체인을 따라가서 canonical export 찾기. synthetic_named_exports(직접 import
                // 또는 barrel re-export forwarding)는 resolveExportChain 이 canonical.synthetic_member 로
                // 전달한다(한 곳 통합).
                row.provided = l.resolveExportChain(source, ib.imported_name, 0);
                if (row.provided) |end| {
                    found += 1;
                    row.outside = external_reexport.isNamespace(l, end.module_index, end.export_name);
                    row.hash = importTargetHash(types.spanKey(ib.local_span), end, self.paths);
                } else {
                    // An error is met again, and reported, where the result is stored.
                    row.outside = if (external_reexport.find(l, source, ib.imported_name)) |origin| origin != null else |_| true;
                }
            }
            if (m.import_bindings.len > ResolvedBindings.max_small) _ = self.wide.fetchAdd(found, .monotonic);
            for (m.export_bindings, 0..) |binding, position| {
                if (binding.kind != .re_export) continue;
                const end = l.resolveExportChain(m.index, binding.exported_name, 0) orelse continue;
                self.passed_on[index] +%= importTargetHash(position, end, self.paths);
            }
        }
    };

    /// 모든 모듈의 import 바인딩을 해석하여 canonical export에 연결.
    fn resolveImports(self: *Linker) !void {
        var scope = profile.begin(.link_resolve_imports);
        defer scope.end();

        const count = self.graph.moduleCount();
        const paths = try self.allocator.alloc(u64, count);
        defer self.allocator.free(paths);
        const targets = try self.allocator.alloc(u64, count);
        defer self.allocator.free(targets);
        @memset(targets, 0);
        const starts = try self.allocator.alloc(u32, count);
        defer self.allocator.free(starts);
        const fresh = self.resolved_bindings.count() == 0;
        var small_capacity: usize = 0;
        var row_count: u32 = 0;
        for (starts, 0..) |*start, i| {
            start.* = row_count;
            const module = self.getModule(@intCast(i)) orelse continue;
            row_count = std.math.add(u32, row_count, @intCast(module.import_bindings.len)) catch return error.OutOfMemory;
            if (fresh and module.import_bindings.len <= ResolvedBindings.max_small) small_capacity +|= module.import_bindings.len;
        }
        const rows = try self.allocator.alloc(ImportEnds.Row, row_count);
        defer self.allocator.free(rows);
        const passed_on = try self.allocator.alloc(u64, count);
        defer self.allocator.free(passed_on);
        var ends: ImportEnds = .{ .linker = self, .paths = paths, .starts = starts, .rows = rows, .passed_on = passed_on };
        const threads = self.moduleWorkerIo();
        const parallelism = self.graph.runtime.parallelism(self.graph.max_threads);
        module_workers.forEach(threads, parallelism, count, &ends, ImportEnds.hashPath);
        module_workers.forEach(threads, parallelism, count, &ends, ImportEnds.step);
        if (fresh) try self.resolved_bindings.other.ensureTotalCapacity(self.allocator, ends.wide.raw);

        // Accumulate each destination while its binding is hot. A reused
        // table can retain entries, so reduce its final contents as before.
        for (0..count) |i| {
            const m = self.getModule(@intCast(i)) orelse continue;
            const append_small = fresh and m.import_bindings.len <= ResolvedBindings.max_small;
            for (m.import_bindings, rows[starts[i]..][0..m.import_bindings.len]) |ib, row| {
                const source = namedImportSource(m, ib) orelse continue;
                const bk = BindingKey{
                    .module_index = @intCast(i),
                    .span_key = types.spanKey(ib.local_span),
                };
                if (row.outside) {
                    if (try external_reexport.find(self, source, ib.imported_name)) |origin| {
                        try self.external_imports.put(self.allocator, bk, origin);
                        continue;
                    }
                }
                const canonical = row.provided orelse {
                    try self.reportUnresolvedImport(m, ib, source);
                    continue;
                };

                // Namespace-only or external-only graphs need no rows. Allocate
                // on the first successful short import list and pack just its
                // resolved bindings, leaving the unused tail untouched.
                if (append_small and small_capacity != 0) {
                    try self.resolved_bindings.prepare(self.allocator, count, small_capacity);
                    small_capacity = 0;
                }
                const slot = try self.resolved_bindings.getOrPut(self.allocator, bk, append_small);
                // The table is keyed by local span. A repeated key contributes
                // only its last destination to the module fingerprint.
                if (fresh and slot.found_existing) targets[i] -%= importTargetHash(bk.span_key, slot.value_ptr.canonical, paths);
                slot.value_ptr.* = .{
                    .local_name = ib.local_name,
                    .local_span = ib.local_span,
                    .canonical = canonical,
                };
                if (fresh) targets[i] +%= row.hash;
            }
            // In TypeScript such a name is a type (`exportIsTsType`).
            if (!m.module_type.isTypeScript()) try self.checkPassedOnNames(m);
        }
        if (!fresh) {
            const small = self.resolved_bindings.rows.slice();
            for (self.resolved_bindings.ranges.items, 0..) |range, i| {
                for (range.start..range.start + range.len) |index|
                    targets[i] +%= importTargetHash(small.items(.span_key)[index], small.items(.value)[index].canonical, paths);
            }
            var bindings = self.resolved_bindings.other.iterator();
            while (bindings.next()) |binding|
                targets[binding.key_ptr.module_index] +%= importTargetHash(binding.key_ptr.span_key, binding.value_ptr.canonical, paths);
        }
        for (targets, passed_on) |*target, more| target.* +%= more;
        try self.findRedirectedImports(targets);
    }

    /// No bundled file has the export that `ib` reads.
    fn reportUnresolvedImport(self: *Linker, m: *const Module, ib: ImportBinding, source: ModuleIndex) !void {
        // export를 찾을 수 없음 — 내부 진단(self.diagnostics, 테스트/디버그용) 유지.
        self.addDiag(
            .missing_export,
            .@"error",
            m.path,
            ib.local_span,
            .link,
            "Imported name not found in module",
            ib.imported_name,
        );
        // (#3978) 사용자 노출(BundleResult)은 *진짜 누락*만. resolveExportChain
        // null 은 CJS 동적 exports / TS namespace·interface·const-enum / default-fn /
        // handled-elsewhere 등 false-null 이 대부분(계측: unit 137 중 ~133 false).
        // semantic.exported_names(analyzer 가 type-space 포함 *모든* export 이름 기록)를
        // chain-aware 로 조회해 진짜 누락만 가려낸다. CJS/helper/type-only/shim 은 제외.
        // esbuild/rolldown parity. (export_bindings 는 TS 구문 미기록이라 사용 불가.)
        if (ib.is_helper) return;
        // (#3982) ambiguous export*: 같은 이름이 2+ distinct star 소스에서
        // 도달하면 resolveExportChain 이 null 을 주지만 이는 *누락*이 아니라
        // *모호*다(ESM spec). named import 는 esbuild/rolldown/Node 처럼 build
        // error 로 surface. 값으로 쓰는 import 만(미사용/type-only 제외).
        const ambiguous = self.resolveStarExport(source, ib.imported_name, 0) == .ambiguous;
        if (!ambiguous) {
            const provider = self.graph.getModule(source) orelse return;
            if (provider.wrap_kind == .cjs or self.shim_missing_exports or self.moduleHasExportName(source, ib.imported_name, 0)) return;
        }
        var type_only = false;
        // Unknown/malformed exact identity cannot prove this import is
        // unused. Keep diagnostics conservative; never repair an analyzed
        // binding from its spelling or from a stale local_symbol.
        if (m.semantic) |*sem| {
            const local = m.checkedSourceImportLocalSymbol(ib) catch bundler_symbol.SymbolRef.invalid;
            if (local.semanticIndex()) |sym_idx| {
                var exact_binding = ib;
                exact_binding.local_symbol = local;
                type_only = metadata_mod.isImportBindingTypeOnly(m, sem, exact_binding);
                for (sem.references) |r| {
                    if (@backingInt(r.symbol_id) == sym_idx and r.isValueUse()) break;
                } else return;
            }
        }
        if (!ambiguous) {
            if (!type_only) try self.reportMissingExport(m, ib.imported_name, ib.local_span);
            return;
        }
        const msg = std.fmt.allocPrint(self.allocator, "Ambiguous import \"{s}\" — exported by multiple modules via \"export *\"", .{ib.imported_name}) catch return;
        self.fatal_diagnostics.append(self.allocator, .{
            .code = .ambiguous_export,
            .severity = .@"error",
            .message = msg,
            .file_path = m.path,
            .span = ib.local_span,
            .step = .link,
            .suggestion = ib.imported_name,
        }) catch self.allocator.free(msg);
    }

    /// A barrel can send an import somewhere else while the importing file stays as it is. Such a
    /// file has to be linked and printed again: its code names the export where the import ends.
    fn findRedirectedImports(self: *Linker, targets: []const u64) !void {
        for (targets, 0..) |target, i| {
            const module = self.moduleAtMut(@intCast(i)) orelse continue;
            if (module.import_targets == target) continue;
            module.import_targets = target;
            if (self.graph.changed_emit_paths != null) try self.redirected.put(self.allocator, @intCast(i), {});
        }
    }

    fn importTargetHash(position: u64, target: SymbolRef, paths: []const u64) u64 {
        var hash = std.hash.Wyhash.init(position);
        hash.update(std.mem.asBytes(&paths[target.module_index.toUsize()]));
        hash.update(target.export_name);
        hash.update(&.{0});
        if (target.synthetic_member) |member| hash.update(member);
        return hash.final();
    }

    // Reject unrelated imports by comparing the two scanner-owned anchors
    // first. This avoids re-reading identifier text and checking declaration
    // ownership for every import of an ordinary local. A matching node SID
    // still needs all of sameImportedSourceLocal's source and role checks.
    fn sourceImportForExport(owner: *const Module, exported: ExportBinding, comptime named_only: bool) ?*const ImportBinding {
        if (owner.import_bindings.len == 0) return null;
        const anchor = exported.local_symbol_node orelse return null;
        const ids = (owner.semantic orelse return null).symbol_ids;
        if (anchor.isNone() or @backingInt(anchor) >= ids.len) return null;
        const sid = ids[@backingInt(anchor)] orelse return null;
        for (owner.import_bindings) |*imported| {
            if (named_only and imported.kind != .named) continue;
            const node = imported.local_symbol_node orelse continue;
            if (node.isNone() or @backingInt(node) >= ids.len or ids[@backingInt(node)] != sid) continue;
            if (@import("../symbol/canonical_export.zig").sameImportedSourceLocal(owner, exported, imported.*)) return imported;
        }
        return null;
    }

    /// What an entry or the target of an `import()` re-exports is used outside, where no import of
    /// the bundle asks for it. Others are checked at the file that reads the name.
    fn checkPassedOnNames(self: *Linker, m: *const Module) !void {
        if (!m.is_entry_point and m.dynamic_importers.items.len == 0 and !self.graph.preserve_modules) return;
        for (m.export_bindings) |binding| {
            if (binding.kind != .re_export or std.mem.eql(u8, binding.local_name, "*")) continue;
            // An imported name was checked as an import already.
            if (sourceImportForExport(m, binding, false) != null) continue;
            const source: ModuleIndex = @fromBackingInt(@intCast(resolvedRecordModule(m.import_records, binding.import_record_index) orelse continue));
            if (self.lacksExport(source, binding.local_name)) try self.reportMissingExport(m, binding.local_name, binding.local_span);
        }
    }

    /// No file, no plugin and no external module provides the name for certain.
    fn lacksExport(self: *const Linker, source: ModuleIndex, name: []const u8) bool {
        if (self.shim_missing_exports or self.resolveExportChain(source, name, 0) != null) return false;
        const outside = external_reexport.find(self, source, name) catch return false;
        return outside == null and !self.moduleHasExportName(source, name, 0);
    }

    fn reportMissingExport(self: *Linker, m: *const Module, name: []const u8, span: Span) !void {
        const message = try std.fmt.allocPrint(self.allocator, "No matching export \"{s}\" in module", .{name});
        errdefer self.allocator.free(message);
        try self.fatal_diagnostics.append(self.allocator, .{
            .code = .missing_export,
            .severity = .@"error",
            .message = message,
            .file_path = m.path,
            .span = span,
            .step = .link,
            .suggestion = name,
        });
    }

    /// What the import would be if the file named the external module itself. Null if it does not
    /// lead to one through other files.
    pub fn externalImport(self: *const Linker, m: *const Module, ib: ImportBinding) ?external_reexport.Direct {
        if (self.external_imports.count() == 0 or ib.callsite_target != null) return null;
        const origin = self.external_imports.get(.{
            .module_index = m.index.toU32(),
            .span_key = types.spanKey(ib.local_span),
        }) orelse return null;
        const provider = self.graph.getModule(origin.module) orelse return null;
        if (origin.record >= provider.import_records.len or ib.import_record_index >= m.import_records.len) return null;
        var direct: external_reexport.Direct = .{ .binding = ib, .record = provider.import_records[origin.record], .several = origin.several };
        direct.binding.kind = origin.kind;
        direct.binding.imported_name = origin.name;
        direct.record.span = m.import_records[ib.import_record_index].span;
        return direct;
    }

    /// re-export 체인을 따라가서 canonical export를 찾는다.
    /// 깊이 제한 100 (순환 re-export 방지).
    /// `(module, export_name)` → 그 export 가 궁극적으로 가리키는 declaring
    /// 모듈의 `.semantic` SymbolRef. resolveExportChain 으로 re-export chain 을
    /// 끝까지 따라간 뒤 declaring 모듈 export_bindings 에서 exported_name 매칭.
    /// chain 미해결 / 매칭 없음 / non-semantic(외부·shim) 은 null.
    /// `.alias` import 와 namespace member 접근이 공유하는 source 도출 (RFC #3288).
    pub fn resolveSemanticExportSource(self: *const Linker, module_idx: ModuleIndex, name: []const u8) ?bundler_symbol.SymbolRef {
        const chain = self.resolveExportChain(module_idx, name, 0) orelse return null;
        const cm = self.getModule(@backingInt(chain.module_index)) orelse return null;
        const eb = self.findExport(cm, chain.export_name) orelse return null;
        return if (eb.symbol == .semantic) eb.symbol else null;
    }

    /// (#5583) Whether `name` exported by `module_idx` ends at a TypeScript
    /// type (`export interface T`, `export type U`) — through `export { T }`
    /// of an imported name and `export { T } from`. Such an export has no
    /// runtime value: tsc and esbuild drop it, and keeping it leaves a
    /// dangling `export { T }` (SyntaxError).
    pub fn exportIsTsType(self: *const Linker, module_idx: ModuleIndex, name: []const u8, depth: u32) bool {
        if (depth > max_chain_depth) return false;
        const m = self.graph.getModule(module_idx) orelse return false;
        // A namespace can ask about every name. Retain the first binding
        // without scanning the entire barrel for each member.
        if (self.findExport(m, name)) |binding| {
            const eb = binding.*;
            switch (eb.kind) {
                .re_export => {
                    const target = resolvedRecordModule(m.import_records, eb.import_record_index) orelse return false;
                    const source: ModuleIndex = @fromBackingInt(@intCast(target));
                    // A type of a JavaScript package may be passed on without `type`: only its
                    // declaration file knows the name.
                    if (m.module_type.isTypeScript() and self.lacksExport(source, eb.local_name)) return true;
                    return self.exportIsTsType(source, eb.local_name, depth + 1);
                },
                .local => {
                    if (sourceImportForExport(m, eb, true)) |ib| {
                        const target = resolvedRecordModule(m.import_records, ib.import_record_index) orelse return false;
                        return self.exportIsTsType(@fromBackingInt(@intCast(target)), ib.imported_name, depth + 1);
                    }
                    return m.ts_type_export_names.contains(name);
                },
                else => return false,
            }
        }
        return m.ts_type_export_names.contains(name);
    }

    /// (#3978) scanner-level export 존재 여부(chain-aware). resolveExportChain 은
    /// 해석(rename/symbol) 까지 모델하느라 CJS 동적 exports·TS namespace/interface/
    /// const-enum·default-function 등을 false-null 로 떨군다. 이 함수는 semantic
    /// analyzer 가 기록한 *완전한* export-name 집합(exported_names — type-space 포함)을
    /// 조회해 "export 가 선언돼 있는가" 만 본다. missing_export 진단을 진짜 누락에만
    /// surface 하기 위한 보수적 게이트 — 불확실(모듈/semantic 부재·깊이초과·CJS)하면
    /// "있음"(true)으로 처리해 false-positive 진단을 피한다.
    pub fn moduleHasExportName(self: *const Linker, module_idx: ModuleIndex, name: []const u8, depth: u32) bool {
        if (depth > max_chain_depth) return true; // 불확실 → 보수적
        const m = self.graph.getModule(module_idx) orelse return true;
        if (m.wrap_kind == .cjs) return true; // CJS: 동적 exports, 정적 확인 불가 → 있다고 가정
        // A TypeScript type export is an export too (elided at the use, #5583).
        if (m.ts_type_export_names.contains(name)) return true;
        const sem = if (m.semantic) |*s| s else return true; // semantic 부재 → 보수적
        // exported_names: analyzer 가 기록한 named/default/re-export 이름 집합.
        if (sem.exported_names.contains(name)) {
            // `export { x } from "./y"` 는 y 에 x 가 있을 때만 있는 이름이다.
            const binding = m.findExportBinding(name) orelse return true;
            if (binding.kind != .re_export or std.mem.eql(u8, binding.local_name, "*")) return true;
            const source = resolvedRecordModule(m.import_records, binding.import_record_index) orelse return true;
            return self.moduleHasExportName(@fromBackingInt(@intCast(source)), binding.local_name, depth + 1);
        }
        // namespace / const-enum 등 exported_names 에 안 잡히는 export 는 module-scope
        // 심볼의 is_exported 플래그로 추가 확인.
        if (sem.scope_maps.len > 0) {
            if (sem.scope_maps[0].get(name)) |sym_idx| {
                // A map row is only a candidate owner. If it cannot prove the
                // requested root spelling and exact semantic scope, the export
                // inventory is uncertain; suppress a potentially false missing
                // export diagnostic instead of trusting a decoy's flag.
                _ = self.topLevelOwnerIdentity(m, sem, name, sym_idx) catch return true;
                if (sem.symbols.items[sym_idx].decl_flags.is_exported) return true;
            }
        }
        // export * from <src>: 구체 이름은 exported_names 에 없으므로 소스로 재귀
        // (ESM spec: export * 는 default 제외).
        for (m.export_bindings) |eb| {
            if (eb.kind.isReExportAll() and std.mem.eql(u8, eb.exported_name, "*")) {
                if (std.mem.eql(u8, name, "default")) return false;
                const rec_idx = eb.import_record_index orelse continue;
                if (rec_idx >= m.import_records.len) continue;
                const src = m.import_records[rec_idx].resolved;
                if (!src.isNone() and self.moduleHasExportName(src, name, depth + 1)) return true;
            }
        }
        // 여기 도달 = 이름 미발견. exported_names 가 *비어있으면* 이 모듈의 export 가
        // semantic 에 캡처되지 않은 형태(TS namespace/const-enum, ESM-wrap/scope-hoist 등)
        // → 모델 불완전이므로 보수적으로 "있음"(true) 처리해 false-positive 진단을 피한다.
        // 비어있지 않으면(실제 export 가 캡처됨) 진짜 미발견 → false(genuine missing).
        if (sem.exported_names.count() == 0) return true;
        return false;
    }

    pub fn staticRemoteCollector(self: *const Linker) ?*MfStaticRemotes {
        if (self.format != .iife or self.mf_remotes.len == 0) return null;
        return self.mf_static_remotes;
    }

    /// Call this before several threads read the linker. From then on lookups store nothing.
    pub fn freeze(self: *Linker) void {
        std.debug.assert(self.frozen_sizes == null);
        self.frozen_sizes = if (std.debug.runtime_safety) self.unlockedSizes() else 0;
        if (std.debug.runtime_safety) self.frozen_trees = self.sharedTrees();
    }

    pub fn thaw(self: *Linker) void {
        if (std.debug.runtime_safety) std.debug.assert(self.frozen_sizes.? == self.unlockedSizes());
        if (std.debug.runtime_safety) std.debug.assert(self.frozen_trees == self.sharedTrees());
        self.frozen_sizes = null;
    }

    fn sharedTrees(self: *const Linker) u64 {
        var hash = std.hash.Wyhash.init(0);
        var modules = self.graph.modulesIterator();
        while (modules.next()) |module| {
            const ast = if (module.ast) |*value| value else continue;
            hash.update(std.mem.sliceAsBytes(ast.nodes.items));
            hash.update(std.mem.sliceAsBytes(ast.extra_data.items));
            hash.update(ast.string_table.items);
        }
        return hash.final();
    }

    fn unlockedSizes(self: *const Linker) u64 {
        @setEvalBranchQuota(10000);
        var hash = std.hash.Wyhash.init(0);
        const info = @typeInfo(Linker).@"struct";
        inline for (info.field_names, info.field_types) |name, Field| {
            // The first two have `ns_cache_mutex` and `diagnostics_mutex`.
            if (comptime std.mem.startsWith(u8, name, "ns_") or std.mem.eql(u8, name, "fatal_diagnostics") or
                std.mem.eql(u8, name, "frozen_sizes")) continue;
            const value = &@field(self, name);
            const size: usize = switch (@typeInfo(Field)) {
                .@"struct" => if (@hasDecl(Field, "count"))
                    value.count()
                else if (@hasField(Field, "items"))
                    value.items.len
                else
                    continue,
                .optional => @intFromBool(value.* != null),
                else => continue,
            };
            hash.update(std.mem.asBytes(&size));
        }
        return hash.final();
    }

    /// Whether the linker puts the guard around a call that loads `target`. In split output only the files
    /// have the guard function that import it for a call in their source, and the call of the entry is
    /// guarded, which covers all that runs below it.
    pub fn writesGuard(self: *const Linker, target: *const Module) bool {
        if (self.graph.preserve_modules or (self.code_splitting and !self.dev_mode)) return false;
        return target.shouldGuard(self.entry_error_guard);
    }

    pub fn resolveExportChain(
        self: *const Linker,
        module_idx: ModuleIndex,
        name: []const u8,
        depth: u32,
    ) ?SymbolRef {
        if (depth > max_chain_depth) return null;
        if (namespace_path.split(name)) |path| {
            const object = self.exportedNamespace(module_idx, path.object) orelse return null;
            return self.resolveExportChain(object, path.member, depth + 1);
        }

        const mod_i = @backingInt(module_idx);
        if (mod_i >= self.graph.moduleCount()) return null;

        // re-export chain이 없는 단순 그래프에서는 캐시 오버헤드가 이득보다 커서 캐시가 없다.
        // depth=0에서만 캐시 (재귀 호출은 chain 내부라 캐시 불필요).
        if (depth == 0) if (self.chains) |chains| {
            const key: ExportKey = .{ .module_index = @intCast(mod_i), .name = name };
            if (chains.get(key)) |end| return end;
            const end = self.resolveExportChainInner(module_idx, name, depth, true);
            if (self.frozen_sizes == null) chains.put(key, end);
            return end;
        };

        return self.resolveExportChainInner(module_idx, name, depth, true);
    }

    /// resolveExportChain 내부 구현 (캐시 없이).
    /// `allow_synthetic`: synthetic_named_exports fallback(#3664 P2)을 적용할지. 직접 named import·
    /// named re-export forwarding 경로는 true, `export *`(re_export_all)는 false — Rollup 은 synthetic
    /// 이름을 non-enumerable 로 보아 star 로 전파하지 않으며, true 면 임의 이름이 synthetic.member 로
    /// 잘못 resolve 되어 missing_export 진단이 억제된다(code-review max 적발).
    fn resolveExportChainInner(
        self: *const Linker,
        module_idx: ModuleIndex,
        name: []const u8,
        depth: u32,
        allow_synthetic: bool,
    ) ?SymbolRef {
        if (depth > max_chain_depth) return null;

        const mod_i = @backingInt(module_idx);
        const m_any = self.graph.getModule(module_idx) orelse return null;

        // 1. 직접 export 확인 — struct 키 (조회마다 문자열 빌드/해싱 없음).
        if (self.export_map.get(.{ .module_index = @intCast(mod_i), .name = name })) |entry| {
            if (entry.binding.kind == .re_export_namespace) {
                if (self.cjsNamespaceOf(m_any, entry.binding.import_record_index)) |namespace| return namespace;
            }
            if (entry.binding.kind == .re_export) {
                // re-export: 소스 모듈로 재귀
                if (entry.binding.import_record_index) |rec_idx| {
                    const m = m_any;
                    if (rec_idx < m.import_records.len) {
                        const source_mod = m.import_records[rec_idx].resolved;
                        if (!source_mod.isNone()) {
                            // namespace re-export (import * as ns; export { ns }):
                            // local_name이 "*"이면 소스 모듈에서 named export를 찾을 수 없으므로
                            // 현재 모듈의 바인딩을 반환 (namespace 객체는 linker가 생성)
                            if (std.mem.eql(u8, entry.binding.local_name, "*")) {
                                return self.cjsNamespaceOf(m, rec_idx) orelse .{
                                    .module_index = module_idx,
                                    .export_name = name,
                                };
                            }
                            // named re-export forwarding 은 synthetic 허용(barrel `export {foo} from synth`).
                            if (self.resolveOrCjsFallback(source_mod, entry.binding.local_name, depth + 1, true)) |result| {
                                return result;
                            }
                        }
                    }
                }
                return null;
            }
            // .local export: binding_scanner가 named barrel re-export는 .re_export로
            // 분류하지만, namespace barrel re-export는 .local로 유지한다.
            // namespace import인 경우 현재 모듈의 바인딩을 반환.
            const m_local = m_any;
            if (sourceImportForExport(m_local, entry.binding, false)) |ib| {
                if (ib.kind == .namespace) {
                    return self.cjsNamespaceOf(m_local, ib.import_record_index) orelse .{
                        .module_index = module_idx,
                        .export_name = name,
                    };
                }
                // binding_scanner의 re_export 분류를 우회한 named barrel re-export fallback
                if (ib.import_record_index < m_local.import_records.len) {
                    const source_mod = m_local.import_records[ib.import_record_index].resolved;
                    if (!source_mod.isNone()) {
                        const forwarded = self.resolveExportChainInner(source_mod, ib.imported_name, depth + 1, true);
                        // `export default x` keeps a copy of `x`. Reading `x` itself is the same
                        // only while nothing assigns it again.
                        if (!entry.binding.has_default_export_facade or self.neverReassigned(forwarded)) return forwarded;
                    }
                }
            }
            return .{
                .module_index = module_idx,
                .export_name = name,
            };
        }

        // 2. export * 확인 (re_export_all). 모든 star 소스를 스캔해 동일 이름이
        // 2개 이상의 서로 다른 canonical 에서 도달하면 ESM spec 상 ambiguous(접근 불가)
        // → null 반환(#3982). diamond(같은 underlying 2경로)는 ambiguous 아님.
        const m = m_any;
        switch (self.resolveStarExport(module_idx, name, depth)) {
            .resolved => |result| return result,
            .ambiguous => return null,
            .none => {},
        }

        // 3. #3664 P2: synthetic_named_exports — 정적/re-export/export* 어디서도 못 찾으면 fallback
        // 대상(default/named) export 의 member 로 해석한다. target export 를 resolve 하고 synthetic_member
        // 에 원래 이름을 담아 codegen 이 `{target local}.{member}` 로 rename 하게 한다. 이 한 곳에서
        // 처리하므로 직접 named import 와 barrel re-export forwarding 이 통합되고 tree_shaker 도
        // resolveExportChain 으로 자동 따라온다. target 자기 참조(default→default)는 가드 + depth 로
        // bounded(무한 재귀 방지).
        if (allow_synthetic) {
            if (m.synthetic_named_exports) |target| {
                if (!std.mem.eql(u8, target, name)) {
                    if (self.resolveExportChainInner(module_idx, target, depth + 1, true)) |result| {
                        // nested synthetic(target 자체가 또 synthetic 의 member)은 단일 member access
                        // 로 표현 불가 → bail(missing). 단일 hop synthetic 만 지원.
                        if (result.synthetic_member != null) return null;
                        return .{
                            .module_index = result.module_index,
                            .export_name = result.export_name,
                            .synthetic_member = name,
                        };
                    }
                }
            }
        }

        return null;
    }

    /// The namespace of a CommonJS module has no variable that a file could export. Whoever reads
    /// it makes it from the module.
    fn cjsNamespaceOf(self: *const Linker, m: *const Module, record_index: ?u32) ?SymbolRef {
        const source = resolvedRecordModule(m.import_records, record_index) orelse return null;
        const provider = self.graph.getModule(@fromBackingInt(source)) orelse return null;
        if (provider.wrap_kind != .cjs) return null;
        return .{ .module_index = provider.index, .export_name = CJS_NS_EXPORT_NAME };
    }

    /// The export is a binding of an ES module that keeps its first value. A CommonJS member is
    /// not a binding at all.
    fn neverReassigned(self: *const Linker, target: ?SymbolRef) bool {
        const ref = target orelse return false;
        if (ref.synthetic_member != null) return false;
        const owner = self.graph.getModule(ref.module_index) orelse return false;
        if (owner.wrap_kind == .cjs) return false;
        const binding = owner.findExportBinding(ref.export_name) orelse return true;
        const index = owner.exportBindingSemanticIndex(binding.*) orelse return true;
        const semantic = owner.semantic orelse return true;
        if (index >= semantic.symbols.items.len) return true;
        const symbol = &semantic.symbols.items[index];
        const own_writes: u32 = if (symbol.lexical_initialization.state == .lowered_module) 1 else 0;
        return symbol.write_count <= own_writes;
    }

    /// resolveExportChain + CJS fallback. CJS 모듈은 정적 export가 없으므로
    /// resolve 실패 시 CJS 모듈 자체를 반환하여 소비자가 require_xxx()로 접근.
    fn resolveOrCjsFallback(self: *const Linker, source_mod: ModuleIndex, name: []const u8, depth: u32, allow_synthetic: bool) ?SymbolRef {
        if (self.resolveExportChainInner(source_mod, name, depth, allow_synthetic)) |result| return result;
        if (self.graph.getModule(source_mod)) |sm| {
            // The default is `module.exports`, which every such module has, an asset as well.
            if (sm.wrap_kind == .cjs and (sm.has_cjs_export_signal or std.mem.eql(u8, name, "default")))
                return .{ .module_index = source_mod, .export_name = name };
        }
        return null;
    }

    /// 두 SymbolRef 가 같은 canonical(동일 정의)을 가리키는지. diamond(같은 underlying
    /// 모듈이 여러 경로로 re-export)는 ambiguous 가 아니므로 이 비교로 구별한다. #3982
    fn sameCanonical(a: SymbolRef, b: SymbolRef) bool {
        if (@backingInt(a.module_index) != @backingInt(b.module_index)) return false;
        if (!std.mem.eql(u8, a.export_name, b.export_name)) return false;
        const am = a.synthetic_member;
        const bm = b.synthetic_member;
        if (am == null and bm == null) return true;
        if (am == null or bm == null) return false;
        return std.mem.eql(u8, am.?, bm.?);
    }

    const StarResolve = union(enum) {
        /// star 소스 어디에서도 못 찾음
        none,
        /// 정확히 하나의 canonical 로 해석(또는 diamond — 모두 같은 canonical)
        resolved: SymbolRef,
        /// 2개 이상의 서로 다른 canonical 에서 도달 — ESM spec ambiguous
        ambiguous,
    };

    /// 모듈이 직접 export 하지 않으면서 2+ distinct `export *` 소스에서 같은 이름이
    /// 도달하는지(ESM ambiguous). namespace 멤버 rewrite(shared_namespace.zig)가
    /// ambiguous 멤버를 `void 0` 으로 매핑하기 위해 호출 — named 경로와 동일한
    /// resolveStarExport 판정을 공유해 drift 를 막는다. #3982
    /// 직접 export(또는 named re-export)면 그 정의가 우선이라 ambiguous 아님.
    pub fn isAmbiguousStarExport(self: *const Linker, module_idx: ModuleIndex, name: []const u8) bool {
        if (self.export_map.contains(.{ .module_index = module_idx.toU32(), .name = name })) return false;
        return self.resolveStarExport(module_idx, name, 0) == .ambiguous;
    }

    /// `export * from` (exported_name=="*") re-export 개수. ambiguity 는 2+ star
    /// 소스에서만 가능하므로, 흔한 0~1 star 모듈에서 ambiguity 스캔을 건너뛰는 게이트.
    pub fn starReExportCount(self: *const Linker, module_idx: ModuleIndex) usize {
        const m = self.graph.getModule(module_idx) orelse return 0;
        var n: usize = 0;
        for (m.export_bindings) |eb| {
            if (eb.kind.isReExportAll() and std.mem.eql(u8, eb.exported_name, "*")) n += 1;
        }
        return n;
    }

    /// 모듈의 모든 `export *` 소스를 스캔해 `name` 의 해석 결과를 반환(#3982).
    /// 첫 매칭에서 멈추지 않고 전 소스를 확인 — 2+ distinct canonical 이면 ambiguous.
    /// resolveExportChainInner step2(named/re-export/tree-shake 경로)와 ambiguity
    /// 진단(resolveImports)이 공유해 스캔 로직 drift 를 방지한다.
    ///
    /// plain `export * from`(exported_name=="*")만 따른다. `export * as ns from`
    /// (re_export_namespace)은 단일 named export `ns`만 기여하고 소스의 *임의* 이름을
    /// 현재 namespace 로 끌어오지 않는다 — 따라가면 그 inner 이름(예: coerce.string)이
    /// plain star 소스의 동명 export(schemas.string)와 false-ambiguous 충돌해 정상
    /// export 가 사라진다(zod `z.string`===undefined 회귀). isReExportAll() 단독은
    /// 두 종류를 모두 포함하므로 exported_name=="*" 게이트를 함께 적용한다.
    fn resolveStarExport(self: *const Linker, module_idx: ModuleIndex, name: []const u8, depth: u32) StarResolve {
        // `export *` 는 `default` 를 넘기지 않는다 (D092).
        if (std.mem.eql(u8, name, "default")) return .none;
        const m = self.graph.getModule(module_idx) orelse return .none;
        var found: ?SymbolRef = null;
        var found_is_cjs = false;
        for (m.export_bindings) |eb| {
            if (!(eb.kind.isReExportAll() and std.mem.eql(u8, eb.exported_name, "*"))) continue;
            const rec_idx = eb.import_record_index orelse continue;
            if (rec_idx >= m.import_records.len) continue;
            const source_mod = m.import_records[rec_idx].resolved;
            if (source_mod.isNone()) continue;
            // CJS fallback은 실제 `module.exports`/`exports.*` 소스에만 유효. synthetic 은
            // star 전파 금지(allow_synthetic=false) — Rollup 동일.
            const result = self.resolveOrCjsFallback(source_mod, name, depth + 1, false) orelse continue;
            // resolveOrCjsFallback 은 CJS 소스에 대해 *임의의* 이름을 매칭(동적 exports)으로
            // 반환한다. 따라서 CJS 결과는 그 이름을 정적으로 *정의한다고 증명할 수 없으므로*
            // ambiguity 판정에서 제외한다 — 2+ CJS star 가 모든 이름을 거짓-ambiguous 로
            // 만드는 것을 방지(#3975 다중 CJS star). 런타임에 __copyProps first-wins 로 병합.
            // ESM 정적 export 끼리의 충돌만 진짜 ambiguous(#3982).
            const result_is_cjs = if (self.graph.getModule(result.module_index)) |rm| rm.wrap_kind == .cjs else false;
            if (found) |f| {
                if (!result_is_cjs and !found_is_cjs and !sameCanonical(f, result)) return .ambiguous;
                // 정적(ESM) 결과를 CJS 동적 결과보다 우선.
                if (found_is_cjs and !result_is_cjs) {
                    found = result;
                    found_is_cjs = false;
                }
            } else {
                found = result;
                found_is_cjs = result_is_cjs;
            }
        }
        return if (found) |f| .{ .resolved = f } else .none;
    }

    /// namespace 식별자가 member access 이외의 위치에서 사용되는지 판별.
    /// `ns.prop`만 사용되면 false (직접 치환 가능), `console.log(ns)` 등이면 true (객체 필요).
    pub fn isNamespaceUsedAsValue(allocator: std.mem.Allocator, ast: *const Ast, symbol_ids: []const ?u32, ns_sym_id: u32) bool {
        return namespace_access.isNamespaceUsedAsValue(allocator, ast, symbol_ids, ns_sym_id);
    }

    /// namespace re-export (`import * as X; export { X };`) 가 cross-module 에서
    /// transitively 사용되는지. metadata.zig 의 force_inline 결정 (3 caller) 이
    /// 공유 — unused re-export 는 X_ns inline literal 생성 skip → effect 같은
    /// namespace-heavy 라이브러리에서 dead X_ns elide.
    /// tree_shaker 미활성 (단위 테스트) 이면 보수적 true (기존 동작 유지).
    pub fn isNamespaceExportConsumed(self: *const Linker, module_index: u32, local_name: []const u8) bool {
        const ts = self.reachability orelse return true;
        return ts.isExportUsed(module_index, local_name);
    }

    /// Adds the modules that `import 'target'` has to run, in order; the others it saw are
    /// false. A module without side effects of its own can be dropped while one that it
    /// imports, such as `index.js` with `import './setup.fx'`, is kept.
    pub fn addBareImportTargets(
        self: *const Linker,
        allocator: std.mem.Allocator,
        target: ModuleIndex,
        targets: *std.AutoArrayHashMapUnmanaged(ModuleIndex, bool),
    ) std.mem.Allocator.Error!void {
        const module = self.graph.getModule(target) orelse return;
        const entry = try targets.getOrPut(allocator, target);
        if (entry.found_existing) return;
        entry.value_ptr.* = !self.tree_shaker_active or module.is_included;
        if (entry.value_ptr.*) return;
        for (module.import_records) |rec| {
            if (rec.kind.isEagerEvalDependency() and !rec.resolved.isNone())
                try self.addBareImportTargets(allocator, rec.resolved, targets);
        }
    }

    pub const NamespaceAccess = namespace_access.NamespaceAccess;

    /// namespace 심볼의 모든 참조를 스캔해 member-only 접근 여부와 접근된 프로퍼티 집합을 수집.
    /// tree-shaker가 이 정보를 바탕으로 target 모듈의 `export` 중 실제 필요한 것만 live로 표시.
    pub fn analyzeNamespaceAccess(
        allocator: std.mem.Allocator,
        ast: *const Ast,
        symbol_ids: []const ?u32,
        ns_sym_id: u32,
        /// top-level statement의 source span. 전달하면 각 access의 owning stmt 인덱스를
        /// `members[prop]`에 기록 (#1626 dead-scope gating). null이면 기록하지 않는다.
        stmt_spans: ?[]const Span,
    ) std.mem.Allocator.Error!NamespaceAccess {
        return namespace_access.analyzeNamespaceAccess(allocator, ast, symbol_ids, ns_sym_id, stmt_spans);
    }

    /// SymbolRef를 scope hoisting 후 최종 로컬 이름으로 해결.
    /// local export는 이름을 다시 찾지 않고 ExportBinding의 exact SymbolRef를 사용한다.
    pub fn resolveToLocalName(self: *const Linker, ref: SymbolRef) ?[]const u8 {
        const cmod = ref.module_index.toU32();
        const m = self.getModule(cmod) orelse return null;
        if (self.findExport(m, ref.export_name)) |binding| return self.canonicalOfExport(m, binding);
        // A CJS member is materialized from the registered require runtime,
        // not from a private lexical binding with the same public spelling.
        if (m.wrap_kind == .cjs and m.getRequireName(&self.rename_table) != null)
            return materializedPublicName(ref.export_name);
        // Explicit graphless compatibility has no symbol authority to recover.
        if (m.ast == null and m.semantic == null) return materializedPublicName(ref.export_name);
        return null;
    }

    fn materializedPublicName(public_name: []const u8) []const u8 {
        return if (std.mem.eql(u8, public_name, "default")) "_default" else public_name;
    }

    /// #1328 Phase 3b: 각 모듈의 `re_export_alias` 합성 심볼에 대해 체인 resolve를
    /// 수행하고, 결과를 `canonical_name`에 저장한다. Phase 3c에서 emitter가 이 값을
    /// 직접 읽어 문자열 기반 `resolveExportChain` 호출을 제거한다.
    ///
    /// link() 이후에 호출되어야 한다 — export_map과 canonical_names가 준비된 상태를 전제.
    /// 보존-hit(carrier non-null = 위상 보존) 부분-skip 공용 recompute set =
    /// **변경 모듈 ∪ 그 직접/dynamic importer**. AST-resident sink(lNs/lImp/lReExp)는 unchanged
    /// 모듈의 직전 빌드 값이 보존되므로, 이 집합 밖 모듈은 재계산 skip 해도 byte-identical.
    /// carrier=null(보존-hit 아님) / path 키 미스 / module 미존재(graph 불일치) / OOM → null
    /// = 전량 재계산(fail-safe, false-skip 차단). 반환 set 은 caller 가 deinit.
    fn carrierRecomputeSet(self: *const Linker) ?std.AutoHashMapUnmanaged(u32, void) {
        const ch = self.graph.changed_emit_paths orelse return null;
        var set: std.AutoHashMapUnmanaged(u32, void) = .empty;
        const ok = blk: {
            var it = ch.iterator();
            while (it.next()) |e| {
                const idx = self.graph.path_to_module.get(e.key_ptr.*) orelse break :blk false;
                set.put(self.allocator, @backingInt(idx), {}) catch break :blk false;
                const m = self.getModule(@backingInt(idx)) orelse break :blk false;
                for (m.importers.items) |imp| set.put(self.allocator, @backingInt(imp), {}) catch break :blk false;
                for (m.dynamic_importers.items) |imp| set.put(self.allocator, @backingInt(imp), {}) catch break :blk false;
            }
            var redirected = self.redirected.keyIterator();
            while (redirected.next()) |index| set.put(self.allocator, index.*, {}) catch break :blk false;
            break :blk true;
        };
        if (ok) return set;
        set.deinit(self.allocator);
        return null;
    }

    pub fn populateReExportAliases(self: *const Linker) void {
        var scope = profile.begin(.link_populate_re_export_aliases);
        defer scope.end();

        // 보존-hit: lReExp 출력(m.alias_table canonical name)은 AST-resident 보존본. reuse-hit
        // 가드 G2(변경 모듈 top-level 이름 안정)가 resolveExportChain 의 체인-끝 이름을 안정화
        // → unchanged 모듈의 alias 는 직전 값 유효 → 변경 ∪ importer 만 재계산(byte-identical).
        var recompute: ?std.AutoHashMapUnmanaged(u32, void) =
            if (!self.graph.runtime.flags.reexport_alias_skip_disabled) self.carrierRecomputeSet() else null;
        defer if (recompute) |*r| r.deinit(self.allocator);

        const count = self.graph.moduleCount();
        for (0..count) |idx| {
            if (recompute) |r| if (!r.contains(@intCast(idx))) continue;
            const m = self.moduleAtMut(@intCast(idx)) orelse continue;
            const mod_idx: ModuleIndex = ModuleIndex.fromUsize(idx);
            const table_ptr = if (m.alias_table) |*t| t else continue;
            for (m.export_bindings) |eb| {
                if (eb.kind != .re_export) continue;
                const sym_id = switch (eb.symbol) {
                    .alias => |a| blk: {
                        if (a.module != mod_idx) break :blk null;
                        if (a.symbol.isNone()) break :blk null;
                        break :blk a.symbol;
                    },
                    else => null,
                } orelse continue;

                const ref = self.resolveExportChain(mod_idx, eb.exported_name, 0) orelse continue;
                const name = self.resolveToLocalName(ref) orelse continue;
                table_ptr.setCanonicalName(sym_id, name);
            }
        }
    }

    /// #1328 Phase 4d: 모든 모듈의 import_bindings를 훑어 source 모듈 export 심볼의
    /// import fanout을 집계한다. semantic local Reference count는 바꾸지 않고
    /// Linker 소유 SymbolID map에 기록한다. AliasTable의 별도 count 정책은 유지한다.
    ///
    /// 현재 tree_shaker가 statement-level reachability로 수행하는 분석과 별개로,
    /// symbol 기반 usage 데이터를 축적한다. Phase 4e 이후 tree-shaker가 이 값을
    /// 활용하도록 통합할 예정.
    ///
    /// link() + populateReExportAliases() 이후에 호출되어야 한다.
    /// #1338 Phase 4c-2: ib.symbol로 직접 전환 — export_map 해시 lookup 제거.
    pub fn populateSymbolRefCounts(self: *Linker) !void {
        const count = self.graph.moduleCount();
        // Reserve before clearing or incrementing either metric. Allocation
        // failure leaves the previous fanout and alias counters unchanged.
        var semantic_import_count: u32 = 0;
        for (0..count) |i| {
            const importer = self.getModule(@intCast(i)) orelse continue;
            for (importer.import_bindings) |*ib| {
                if (ib.symbol.semanticIndex() != null) semantic_import_count += 1;
            }
        }
        try self.semantic_import_fanout.ensureTotalCapacity(self.allocator, semantic_import_count);
        self.semantic_import_fanout.clearRetainingCapacity();
        for (0..count) |i| {
            const importer = self.getModule(@intCast(i)) orelse continue;
            for (importer.import_bindings) |*ib| {
                if (!ib.symbol.isValid()) continue;
                const source = self.graph.moduleAtMut(ib.symbol.moduleIndex()) orelse continue;
                switch (ib.symbol) {
                    .alias => |a| {
                        const table_ptr = if (source.alias_table) |*t| t else continue;
                        // Cached import_binding 이 rebuild 된 source 의 새 alias_table 보다
                        // 많은 alias id 를 가리킬 수 있어 (e.g. source 가 재파싱되며 re_export
                        // 엔트리가 줄어든 경우) 경계 검사. 벗어난 참조는 이번 build 에서
                        // stale — ref_count 증가 건너뜀.
                        if (@backingInt(a.symbol) >= table_ptr.count()) continue;
                        table_ptr.incRefCount(a.symbol);
                    },
                    .semantic => |s| {
                        const sem_ptr = source.semantic orelse continue;
                        const idx: u32 = @backingInt(s.symbol);
                        if (idx >= sem_ptr.symbols.items.len) continue;
                        const key = bundler_symbol.SymbolID.fromRef(ib.symbol).?;
                        const fanout = self.semantic_import_fanout.getOrPutAssumeCapacity(key);
                        if (!fanout.found_existing) fanout.value_ptr.* = 0;
                        fanout.value_ptr.* += 1;
                    },
                }
            }
        }
    }

    fn manglingReferenceCount(self: *const Linker, module: ModuleIndex, symbol_index: anytype, physical_local_count: u32) u32 {
        return physical_local_count + (self.semantic_import_fanout.get(bundler_symbol.SymbolID.make(module, symbol_index)) orelse 0);
    }

    /// Fills the symbols of the imports of one file from its own tree and the exports of others.
    /// A callsite can lead to another file's imports, so no worker follows one.
    const ImportSymbols = struct {
        linker: *const Linker,
        /// By module, whether it has such callsites.
        callsites: []bool,

        fn step(self: *const ImportSymbols, index: usize) void {
            self.callsites[index] = false;
            const importer = self.linker.moduleAtMut(@intCast(index)) orelse return;
            for (importer.import_bindings) |*ib| {
                ib.local_symbol = importer.checkedSourceImportLocalSymbol(ib.*) catch bundler_symbol.SymbolRef.invalid;
                ib.symbol = self.linker.importedSymbol(importer, ib);
                if (ib.callsite_target != null) self.callsites[index] = true;
            }
        }
    };

    /// The symbol behind an ordinary import. Cached bindings may lose their source/export or become
    /// namespace imports. Only a match in this graph can supply a current ref.
    fn importedSymbol(self: *const Linker, importer: *const Module, ib: *const ImportBinding) bundler_symbol.SymbolRef {
        // namespace import는 개별 심볼이 아닌 모듈 전체를 가리킴.
        if (ib.callsite_target != null or ib.kind == .namespace or ib.import_record_index >= importer.import_records.len) return .invalid;
        const source = self.graph.getModule(importer.import_records[ib.import_record_index].resolved) orelse return .invalid;
        return if (self.findExport(source, ib.imported_name)) |exported| exported.symbol else .invalid;
    }

    /// 모든 모듈의 ImportBinding 심볼 필드를 채운다:
    ///   - `symbol`: source 모듈의 export SymbolRef (cross-module redirect).
    ///     invalid 유지는 source 모듈이 해당 export를 갖지 않는 경우.
    ///   - `local_symbol`: 현재 모듈 semantic top-level 심볼 (current-side 조회용).
    /// `populateReExportAliases` 이후에 호출되어야 alias canonical이 반영됨.
    pub fn populateImportSymbols(self: *const Linker) void {
        var scope = profile.begin(.link_populate_import_symbols);
        defer scope.end();

        // 보존-hit: lImp 출력(ib.symbol/ib.local_symbol)은 importer.import_bindings(AST-resident)
        // 보존본. ib.symbol = *직접* source(import_record.resolved)의 export SymbolRef 복사라,
        // source 재파싱(symbol id 변동) 시 importer 의 ib.symbol 이 stale → 변경 ∪ 직접 importer
        // 만 재계산(이슈 #4176 위험#2). chain end 아닌 직접 source 만 읽어 직접 importer 로 충분.
        var recompute: ?std.AutoHashMapUnmanaged(u32, void) =
            if (!self.graph.runtime.flags.import_sym_skip_disabled) self.carrierRecomputeSet() else null;
        defer if (recompute) |*r| r.deinit(self.allocator);

        const count = self.graph.moduleCount();
        const workers = if (recompute == null) self.moduleWorkerIo() else null;
        const callsites: []bool = if (workers != null) self.allocator.alloc(bool, count) catch &.{} else &.{};
        defer self.allocator.free(callsites);
        if (callsites.len != 0) {
            const symbols: ImportSymbols = .{ .linker = self, .callsites = callsites };
            module_workers.forEach(workers, self.graph.runtime.parallelism(self.graph.max_threads), count, &symbols, ImportSymbols.step);
        }
        for (0..count) |i| {
            if (recompute) |r| if (!r.contains(@intCast(i))) continue;
            if (callsites.len != 0 and !callsites[i]) continue;
            const importer = self.moduleAtMut(@intCast(i)) orelse continue;

            for (importer.import_bindings) |*ib| {
                if (callsites.len == 0) {
                    ib.local_symbol = importer.checkedSourceImportLocalSymbol(ib.*) catch bundler_symbol.SymbolRef.invalid;
                    ib.symbol = self.importedSymbol(importer, ib);
                }
                const target = ib.callsite_target orelse continue;
                // Identity publication precedes output-name selection.
                // Validate the exact producer, not a not-yet-selected name.
                @import("../emission/runtime/runtime_callsite_targets.zig").validateTargetRole(self.graph, target) catch continue;
                ib.symbol = target.symbol.toRef();
            }
        }
    }

    /// `ib`가 특정 re-export의 consumer인지 판별 (#1603 공용 predicate).
    /// tree_shaker / emitter/chunks에서 "이 re-export를 통해 import한 .named 바인딩"을
    /// 찾는 순회에 공통 사용.
    pub fn isReExportNsConsumer(
        consumer: *const Module,
        ib: ImportBinding,
        reexporter_idx: u32,
        reexport_name: []const u8,
    ) bool {
        if (ib.kind != .named) return false;
        if (ib.import_record_index >= consumer.import_records.len) return false;
        const resolved = consumer.import_records[ib.import_record_index].resolved;
        if (resolved == .none) return false;
        if (@backingInt(resolved) != reexporter_idx) return false;
        return std.mem.eql(u8, ib.imported_name, reexport_name);
    }

    /// 두 가지 post-link 정밀화를 수행한다 (#1616):
    ///
    /// 1. `.named` + virtual namespace (`import { M } from './idx'`가
    ///    `export * as M from './src'`를 겨냥) — `collectNamespaceAccesses`가
    ///    `.named` 바인딩을 namespace로 보지 않아 null로 남는 것을 채움.
    ///
    /// 2. `.namespace` 재정밀화 — `collectNamespaceAccesses`는 text-based
    ///    identifier matching이라 함수 파라미터/로컬 선언에 의한 shadowing을
    ///    감지 못해 false-positive escape로 null을 설정하는 경우가 많다
    ///    (예: Effect `export const sort = dual(2, (self, O) => ...)` —
    ///    파라미터 O가 `import * as O`를 shadow해도 text match로는 탈출).
    ///    `analyzeNamespaceAccess`는 `semantic.symbol_ids` 기반이라 scope-aware.
    ///    `.namespace` 바인딩은 collectNamespaceAccesses 결과를 신뢰하지 않고
    ///    symbol-aware 판정으로 **덮어쓴다**.
    fn namespaceAccessSymbolIndex(
        module: *const Module,
        semantic: *const ModuleSemanticData,
        binding: ImportBinding,
    ) ?u32 {
        // Namespace analysis only runs for source-backed modules. Require its
        // exact scanner/declaration anchor even when a cached SID is present;
        // a same-module SID alone can belong to a sibling import.
        const anchored = module.checkedImportBindingSourceSymbol(binding) catch return null;
        if (!anchored.isValid() or anchored.moduleIndex() != module.index) return null;
        if (binding.local_symbol.isValid() and !binding.local_symbol.eql(anchored)) return null;
        const raw = anchored.semanticIndex() orelse return null;
        if (raw >= semantic.symbols.items.len) return null;
        return raw;
    }

    // Prove a negative only for genuinely local providers. A local export
    // can forward an imported binding via its source node, even when the
    // public name and the local spelling differ. Leave all such cases and
    // materialized bindings to the full resolver.
    fn mayExportNamespace(source: *const Module) bool {
        if (source.synthetic_named_exports != null) return true;
        if (source.export_bindings.len == 0) return false;
        for (source.export_bindings) |binding| {
            if (binding.kind != .local) return true;
            if (source.import_bindings.len == 0 or binding.local_symbol_node == null) continue;
            const id = source.exportBindingLocalNodeSemanticIndex(binding) orelse return true;
            if (source.semantic.?.symbols.items[id].kind == .import_binding) return true;
        }
        for (source.import_bindings) |binding| {
            if (binding.kind == .namespace or binding.local_role != .import_binding) return true;
        }
        return false;
    }

    pub fn populateNamespaceAccesses(self: *const Linker) void {
        var scope = profile.begin(.link_populate_namespace_accesses);
        defer scope.end();

        // 보존-hit(carrier non-null = 위상 보존): lNs 출력(ib.namespace_used_properties)은 모듈
        // parse_arena 소유(AST-resident)라 unchanged 모듈은 직전 빌드 값이 보존된다 → **변경 ∪
        // 직접 importer** 만 재계산하고 나머지는 skip(byte-identical). 변경 모듈=재파싱(fresh AST →
        // 값 null)이라 재계산 필수, 변경 모듈을 import 하는 모듈=직접 source 의 게이팅(wrap_kind /
        // default_export_named_local / re_export_namespace)이 바뀔 수 있어 재계산. per-importer
        // 분석은 importer 자신의 AST + *직접* source 게이팅만 읽고 re-export 체인 끝은 안 보므로
        // 직접 importer 로 충분(이슈 #4176 위험#4). carrier=null(fallback)/키 미스/OOM → 전량
        // (recompute=null, fail-safe). RN 같은 namespace-heavy 앱의 warm lNs 절감(web 은 ~0%).
        var recompute: ?std.AutoHashMapUnmanaged(u32, void) =
            if (!self.graph.runtime.flags.ns_access_skip_disabled) self.carrierRecomputeSet() else null;
        defer if (recompute) |*r| r.deinit(self.allocator);

        const mod_count = self.graph.moduleCount();
        // This table is valid for this pass only. An edit can change the
        // forwarding role of a source without changing its index.
        const mutable: *Linker = @constCast(self);
        mutable.findNamespaceExporters() catch {};
        defer mutable.forgetNamespaceExporters();
        const accesses: []NamespaceAccesses.Found = if (self.moduleWorkerIo() != null and recompute == null)
            self.allocator.alloc(NamespaceAccesses.Found, mod_count) catch &.{}
        else
            &.{};
        defer self.allocator.free(accesses);
        if (accesses.len != 0) {
            const work: NamespaceAccesses = .{ .linker = self, .files = accesses };
            module_workers.forEach(self.moduleWorkerIo(), self.graph.runtime.parallelism(self.graph.max_threads), mod_count, &work, NamespaceAccesses.step);
        }
        for (0..mod_count) |i| {
            const importer = self.moduleAtMut(@intCast(i)) orelse continue;
            if (accesses.len != 0) {
                const found = &accesses[i];
                defer found.changed.deinit(self.allocator);
                if (!found.is_incomplete) {
                    for (found.changed.items) |change| importer.import_bindings[change.row] = change.binding;
                    continue;
                }
            }
            if (recompute) |r| if (!r.contains(@intCast(i)) and !readsInnerNamespaces(importer)) continue;
            self.readNamespaceAccesses(importer, null);
        }
    }

    /// What the files read of namespaces. While the threads of the build find it out, a file can look
    /// at the imports of any other one, so the results are written into the files afterwards.
    const NamespaceAccesses = struct {
        const Change = struct { row: u32, binding: ImportBinding };
        /// By importing file.
        const Found = struct {
            changed: std.ArrayList(Change) = .empty,
            /// There was not enough memory for the changes. The calling thread does it again.
            is_incomplete: bool = false,
        };

        linker: *const Linker,
        files: []Found,

        fn step(self: *const NamespaceAccesses, index: usize) void {
            self.files[index] = .{};
            const importer = self.linker.moduleAtMut(@intCast(index)) orelse return;
            self.linker.readNamespaceAccesses(importer, &self.files[index]);
        }
    };

    /// `out` gets the changed imports. Without it they are written into the file itself.
    fn readNamespaceAccesses(self: *const Linker, importer: *Module, out: ?*NamespaceAccesses.Found) void {
        // Only the analysis reads these spans. A watch session keeps the
        // importer's arena across edits, so they stay out of it.
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(self.allocator);
        const sem = importer.semantic orelse return;
        const ast = if (importer.ast) |*a| a else return;
        // 결과 슬라이스는 module.parse_arena가 소유 — 모듈 수명 동안 유효하고
        // deinit 시 자동 해제. linker.allocator를 쓰면 누수 위험.
        const arena = if (importer.parse_arena) |pa| pa.allocator() else return;

        if (sem.scope_maps.len == 0) return;

        // A named import can only need analysis if it actually resolves to a namespace.
        // Defer both the AST index and statement spans until we have such a binding.
        var owned_ns_index: ?namespace_access.NamespaceAccessIndex = null;
        defer if (owned_ns_index) |*idx| idx.deinit(self.allocator);
        var ns_index: ?*const namespace_access.NamespaceAccessIndex = null;
        var stmt_spans_opt: ?[]const Span = null;
        var inner_names: ?std.StringHashMapUnmanaged(void) = null;
        defer if (inner_names) |*names| names.deinit(self.allocator);
        for (importer.import_bindings, 0..) |*original, row_index| {
            var ib = original;
            const is_namespace = ib.kind == .namespace;
            if (ib.import_record_index >= importer.import_records.len) continue;
            const source_mod_idx = importer.import_records[ib.import_record_index].resolved;
            if (source_mod_idx.isNone()) continue;
            const source = self.graph.getModule(source_mod_idx) orelse continue;
            const is_cjs_default_candidate = ib.kind == .default and source.wrap_kind == .cjs;
            const is_esm_wrapper_default_candidate = ib.kind == .default and
                !is_cjs_default_candidate and
                source.default_export_named_local;
            const is_named_candidate = !is_cjs_default_candidate and !is_esm_wrapper_default_candidate and
                (ib.kind == .named or ib.kind == .default) and ib.namespace_used_properties == null;
            const should_analyze_binding = is_namespace or is_named_candidate or
                is_cjs_default_candidate or is_esm_wrapper_default_candidate;
            if (!should_analyze_binding) continue;

            // `.named` 경로는 다른 파일이 내보낸 namespace 일 때만 처리.
            // `.namespace`/CJS default는 항상 scope-aware 재평가 대상 — member-only
            // 사용 패턴을 export pruning으로 연결.
            const named_namespace = if (is_named_candidate)
                self.exportedNamespace(source.index, ib.imported_name) orelse continue
            else
                null;

            if (out) |found| {
                const change = found.changed.addOne(self.allocator) catch {
                    found.is_incomplete = true;
                    return;
                };
                change.* = .{ .row = @intCast(row_index), .binding = original.* };
                ib = &change.binding;
            }

            // A missing SymbolRef can still use its retained scanner-owned
            // anchor. With neither exact identity carrier, clear the result
            // instead of reconstructing a SID from the source spelling.
            const sym_idx = namespaceAccessSymbolIndex(importer, &sem, ib.*) orelse {
                ib.namespace_used_properties = null;
                ib.namespace_used_property_stmts = null;
                continue;
            };

            if (ns_index == null) {
                if (importer.namespace_access_index) |*cached| {
                    ns_index = cached;
                } else {
                    var interest_set: std.StringHashMapUnmanaged(void) = .empty;
                    defer interest_set.deinit(self.allocator);
                    for (importer.import_bindings) |candidate| {
                        if (!self.isNamespaceAnalysisCandidate(importer, candidate)) continue;
                        if (candidate.local_name.len == 0) continue;
                        interest_set.put(self.allocator, candidate.local_name, {}) catch {};
                    }
                    owned_ns_index = namespace_access.NamespaceAccessIndex.buildOpt(self.allocator, ast, false, &interest_set) catch break;
                    ns_index = &owned_ns_index.?;
                }
                if (importer.prebuilt_stmt_info) |*infos| {
                    if (spans.resize(self.allocator, infos.stmts.len)) {
                        for (infos.stmts, spans.items) |stmt, *span| span.* = stmt.span;
                        stmt_spans_opt = spans.items;
                    } else |_| {}
                }
            }
            var plain: std.StringHashMapUnmanaged(void) = .empty;
            defer plain.deinit(self.allocator);
            // 분석은 linker.allocator에서 임시로 (내부 HashMap 용), 결과 슬라이스만 arena.
            var access = namespace_access.analyzeNamespaceAccessWithIndex(
                self.allocator,
                ast,
                sem.symbol_ids,
                sym_idx,
                stmt_spans_opt,
                sem.references,
                ns_index.?,
                ib.local_name,
                // Development modules and preserved files read the objects of other files.
                if (if (self.dev_mode or self.graph.dev_mode or self.graph.preserve_modules or is_cjs_default_candidate)
                    null
                else if (is_namespace) source.index else named_namespace orelse self.exportedNamespace(source.index, ib.imported_name)) |namespace|
                    .{
                        .linker = self,
                        .target = namespace,
                        .arena = arena,
                        .plain = &plain,
                        .hidden = if (self.nsMemberRewriteSafe()) null else blk: {
                            if (inner_names == null) {
                                inner_names = .empty;
                                for (sem.scope_maps[1..]) |scope_map| {
                                    var names = scope_map.keyIterator();
                                    while (names.next()) |name| inner_names.?.put(self.allocator, name.*, {}) catch continue;
                                }
                            }
                            break :blk &inner_names.?;
                        },
                    }
                else
                    null,
            ) catch continue;
            defer access.deinit(self.allocator);
            ib.addCalled(arena, access.called.keys()) catch continue;

            if (access.kind == .@"opaque") {
                // `.namespace`/CJS default/ESM wrapper default 는 opaque(동적
                // 접근·escape) 시 null 로 덮어써 전체 fallback — wrapper-barrel
                // 정밀 lazy 가 보수적(전체 링크)으로 떨어지는 안전 경로.
                // `.named` virtual ns 는 null 유지(기존 동작).
                if (is_namespace or is_cjs_default_candidate or is_esm_wrapper_default_candidate) {
                    ib.namespace_used_properties = null;
                    ib.namespace_used_property_stmts = null;
                }
                continue;
            }

            // 접근된 멤버를 namespace_used_properties에 복사.
            // 문자열은 source buffer 참조 (ast.getText 결과) — module.parse_arena 수명 동안 유효.
            // 슬라이스 자체도 arena로 할당해 deinit 시 자동 해제.
            //
            // counter$4 진짜 근본 fix: analyzer 가 *post-transform symbol_id* 로 namespace
            // local 추적. transformer 가 namespace local 의 symbol_id 를 rebind (e.g.
            // `metric` → `metric_ns` 같이 rename 후 다른 symbol) 하면 analyzer 가 access 못
            // 잡아 access.members.count()=0 (empty). 이 empty 결과로 binding_scanner 의
            // 1차 결과 (non-empty) 를 덮어쓰면 → tree-shake namespace import seed 0회 →
            // namespace getter dangling (effect-ts `counter$4 is not defined`).
            // 따라서 empty result 면 binding_scanner 결과 유지.
            // #4600: **부분** 집합이 union 을 덮어쓰지 않게 기존 결과와 합친다.
            //
            // `count == 0` 만 막던 예전 가드는 "전부 놓친 경우" 만 막았다. symbol-aware
            // 분석이 일부만 잡으면(예: `["other"]` 인데 `"counter"` 누락) union 에만 있던
            // 멤버의 export 가 tree-shake 돼 dangling 이 된다 — `counter$4` 와 같은 증상이
            // 부분 케이스에서 재발한다.
            var merged = std.StringArrayHashMapUnmanaged(void).empty;
            defer merged.deinit(self.allocator);
            {
                var mit = access.members.iterator();
                while (mit.next()) |e| merged.put(self.allocator, e.key_ptr.*, {}) catch {};
                if (ib.namespace_used_properties) |prev| {
                    // The scan of the text knows `inner` only, not what is read of it.
                    next: for (prev) |name| {
                        const known = namespace_path.first(name);
                        var found = access.members.keyIterator();
                        while (found.next()) |read| if (std.mem.eql(u8, namespace_path.first(read.*), known)) continue :next;
                        merged.put(self.allocator, known, {}) catch {};
                    }
                }
            }
            const count = merged.count();
            if (count == 0) continue;
            // Re-linking a cached importer often produces the same ordered
            // member list and the same per-member statement indices. Keep
            // the existing slices only if both projections still agree.
            if (ib.namespace_used_properties) |previous| same: {
                if (previous.len != count) break :same;
                const indices = ib.namespace_used_property_stmts;
                if ((stmt_spans_opt == null) != (indices == null)) break :same;
                if (indices) |rows| if (rows.len != count) break :same;
                for (merged.keys(), previous, 0..) |key, old, row| {
                    if (!std.mem.eql(u8, key, old)) break :same;
                    if (indices) |rows| {
                        const reads: []const u32 = if (access.members.get(key)) |v| v.items else &.{};
                        if (!std.mem.eql(u32, reads, rows[row])) break :same;
                    }
                }
                continue;
            }
            const props = arena.alloc([]const u8, count) catch continue;
            const prop_stmts: ?[][]const u32 = if (stmt_spans_opt != null)
                (arena.alloc([]const u32, count) catch null)
            else
                null;

            var prop_i: usize = 0;
            var it = merged.iterator();
            while (it.next()) |entry| : (prop_i += 1) {
                props[prop_i] = entry.key_ptr.*;
                if (prop_stmts) |ps| {
                    // stmt span 은 symbol-aware 결과에만 있다. union 에서만 온 멤버는
                    // span 이 없으므로 빈 슬라이스 — 소비자가 "이 멤버의 문장을 특정할 수
                    // 없다" 로 보수적으로 처리한다.
                    const src: []const u32 = if (access.members.get(entry.key_ptr.*)) |v| v.items else &.{};
                    const dst = arena.alloc(u32, src.len) catch {
                        ps[prop_i] = &.{};
                        continue;
                    };
                    @memcpy(dst, src);
                    ps[prop_i] = dst;
                }
            }
            ib.namespace_used_properties = props;
            ib.namespace_used_property_stmts = if (prop_stmts) |ps| ps else null;
        }
    }

    pub const registerNamespaceRewrites = shared_namespace.registerNamespaceRewrites;
    pub const ensureSharedNsVar = shared_namespace.ensureSharedNsVar;
    pub const sharedNamespaceOutputRef = shared_namespace.sharedNamespaceOutputRef;
    pub const sharedNamespaceOutputSymbol = shared_namespace.sharedNamespaceOutputSymbol;
    pub const sharedNamespaceInitialName = shared_namespace.sharedNamespaceInitialName;
    pub const sharedNamespaceEmittedName = shared_namespace.sharedNamespaceEmittedName;
    pub const isSharedNamespaceVar = shared_namespace.isSharedNamespaceVar;
    pub const isSharedNamespaceAssignment = shared_namespace.isSharedNamespaceAssignment;
    pub const reserveSharedNamespaceVarNames = shared_namespace.reserveSharedNamespaceVarNames;
    pub const assignSharedNamespaceGlobalName = shared_namespace.assignSharedNamespaceGlobalName;
    pub const getSharedNamespaceGlobalName = shared_namespace.getSharedNamespaceGlobalName;
    /// #4545 code-review [2]: OOM-latch 회귀 유닛(linker_test.zig) 전용 노출.
    pub const ensureNsBaseRank = shared_namespace.ensureNsBaseRank;
    /// (#3975) namespace 객체의 ESM-local getter literal 생성 (CJS star/inner 혼합 케이스의
    /// per-module 런타임 구성에서 사용). buildInlineObjectStr 노출.
    pub const buildNamespaceInlineObject = shared_namespace.buildInlineObjectStr;

    pub const NamespaceReader = struct { chunk: types.ChunkIndex, target: ModuleIndex };

    /// Only for `computeCrossChunkLinks`: everything that runs in parallel later just reads it.
    /// Returns false when the reader is known already.
    pub fn addNamespaceReader(self: *Linker, reader: NamespaceReader) std.mem.Allocator.Error!bool {
        return !(try self.ns_object_readers.getOrPut(self.allocator, reader)).found_existing;
    }

    /// Whether the code of `module_index` can use the variable that holds the namespace of
    /// `target`. One file has all of them; between chunks only what was linked can be read.
    pub fn readsNamespaceObject(self: *const Linker, module_index: u32, target: u32) bool {
        if (!self.use_shared_ns_preamble) return false;
        if (!self.ns_preamble_chunked) return true;
        return module_index < self.ns_chunks.len and
            self.ns_object_readers.contains(.{ .chunk = self.ns_chunks[module_index], .target = @fromBackingInt(target) });
    }

    /// Whether that object is in another chunk, so that its members are no variables here.
    pub fn readsObjectOfOtherChunk(self: *const Linker, module_index: u32, target: u32) bool {
        return self.ns_preamble_chunked and !self.dev_mode and !self.graph.preserve_modules and
            self.readsNamespaceObject(module_index, target) and self.ns_chunks[module_index] != self.ns_chunks[target];
    }

    /// dev 모듈 레지스트리(`__zntc_modules[dev_id].fn()`)로 모듈 참조를 lowering 할지.
    /// 레지스트리는 청크 경계를 넘어 모듈을 주소화하므로 크로스청크 해석이 가능하다.
    /// - 단일번들 dev(`dev and !splitting`): 레지스트리(기존 동작).
    /// - dev_split(`dev and splitting and lazy`): PR-2(#4088)가 글로벌 `__zntc_modules` 를
    ///   깔아 ESM(shared_namespace.zig:977)이 이미 쓰는 그 레지스트리로 CJS/require 도 통일 →
    ///   크로스청크 공유 CJS 의존(react/jsx-runtime 등) ReferenceError 해소.
    /// - 비-lazy splitting / production: lexical(`require_X`/`init_X`) 유지(레지스트리 substrate
    ///   부재 / dev_mode=false → byte-identical).
    ///
    /// 적용 범위: linker metadata 의 참조 lowering(`import` 바인딩 CJS 참조 + `require()` 호출
    /// rewrite). ⚠️ emitter 의 **re-export/`export *`/side-effect init** lowering
    /// (esm_wrap.zig:842/1203/1309 — `options.dev_mode and !options.code_splitting` 게이트, EmitOptions
    /// 에 lazy_compilation 부재라 미이전)은 아직 lexical 이라 dev_split 의 `export { x } from
    /// './cjsdep'` 같은 크로스청크 re-export-from-CJS 는 별도 follow-up. 새 dev-registry 게이트를
    /// 추가할 땐 이 predicate 를 쓸 것(raw `dev_mode and !code_splitting` 복사 금지).
    pub fn useDevModuleRegistry(self: *const Linker) bool {
        return self.dev_mode and (!self.code_splitting or self.graph.lazy_compilation);
    }
    pub const appendSharedNamespacePreamble = shared_namespace.appendSharedNamespacePreamble;
    pub const appendSharedNamespacesOf = shared_namespace.appendSharedNamespacesOf;
    pub const appendSharedNamespacePreambleFiltered = shared_namespace.appendSharedNamespacePreambleFiltered;
    pub const restoreSharedNamespaceDecls = shared_namespace.restoreSharedNamespaceDecls;
    pub const collectSharedNamespaceDecls = shared_namespace.collectSharedNamespaceDecls;

    /// "default"는 JS 예약어 — 값 위치에 식별자로 사용 불가.
    /// codegen 합성 변수명(_default)의 canonical name으로 대체.
    fn safeIdentifierName(_: *const Linker, name: []const u8, _: u32) []const u8 {
        return materializedPublicName(name);
    }

    /// How `exporter` hands out its export `name`, which is `ref` of a CommonJS module.
    fn cjsNamespaceExportAccess(self: *const Linker, exporter: *const Module, name: []const u8, ref: SymbolRef) WrapperNameError!?[]const u8 {
        const target = self.graph.getModule(ref.module_index) orelse return null;
        if (target.wrap_kind != .cjs) return null;
        if (std.mem.eql(u8, ref.export_name, "default")) return null;
        if (std.mem.eql(u8, ref.export_name, CJS_NS_EXPORT_NAME))
            return self.cjsInteropAccessExpr(self.allocator, target, ref.export_name, self.interopBehindExport(exporter, name, target)) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.MissingWrapperSymbol;

        const req_var = try target.allocRequireName(self.allocator, &self.rename_table);
        defer self.allocator.free(req_var);
        const access = try preamble_writer.allocMemberAccess(self.allocator, ref.export_name);
        defer self.allocator.free(access);
        return try std.fmt.allocPrint(self.allocator, "{s}(){s}", .{ req_var, access });
    }

    /// How another preserved file reads `name` of `module_index`, if that is the namespace of a
    /// CommonJS module. Null for everything else; chunks have a shared name for it. The caller
    /// owns the text.
    pub fn cjsNamespaceValue(self: *const Linker, module_index: u32, name: []const u8) WrapperNameError!?[]const u8 {
        if (self.module_to_chunk != null) return null;
        const target = self.resolveExportChain(@fromBackingInt(module_index), name, 0) orelse return null;
        if (!std.mem.eql(u8, target.export_name, CJS_NS_EXPORT_NAME)) return null;
        return self.cjsNamespaceExportAccess(self.getModule(module_index) orelse return null, name, target);
    }

    /// (#4120) CJS interop 멤버의 materialize RHS(`var <syn> = <RHS>`). cross-chunk(provider 청크,
    /// chunks.zig) 와 entry/dynamic(buildFinalExports) 양쪽이 동일 형태를 써 단일번들 출력과 동형화.
    ///   - `CJS_NS_EXPORT_NAME`("*", #4510 namespace): `__toESM(require_X()[, 1])`
    ///   - "default" + `module.exports = X` shape(can_skip): `require_X()`
    ///   - "default" 일반: `__toESM(require_X())[, 1)].default`
    ///   - named: `require_X().<member>` (비-식별자 멤버명은 `require_X()["a-b"]`, #4510)
    /// `interop` is that of the file whose import asks for the member (D090).
    /// caller-owned 반환. allocator 는 caller 가 정한 수명(metadata=self.allocator, emit=청크 alloc).
    pub fn cjsInteropAccessExpr(
        self: *const Linker,
        allocator: std.mem.Allocator,
        cjs_mod: *const Module,
        member: []const u8,
        interop: types.Interop,
    ) ![]const u8 {
        const req_var = try cjs_mod.allocRequireName(allocator, &self.rename_table);
        defer allocator.free(req_var);
        const toesm = try self.esmInteropRuntimeHelperName(.to_esm);
        const suffix: []const u8 = if (interop == .node) "(), 1)" else "())";
        // (#4510) namespace: `import * as ns from './x.cjs'` 의 ns 객체 = `__toESM(require_X())`.
        // preamble writer 의 namespace 분기(writeCjsImportInner)와 **같은 식** — provider 가
        // materialize 한 값을 소비자가 그대로 쓰므로 어긋나면 same-chunk/cross-chunk 동작이 갈린다.
        if (std.mem.eql(u8, member, CJS_NS_EXPORT_NAME)) {
            return std.fmt.allocPrint(allocator, "{s}({s}{s}", .{ toesm, req_var, suffix });
        }
        if (preamble_writer.isDefaultExportName(member)) {
            if (cjs_mod.can_skip_cjs_default_interop) {
                return std.fmt.allocPrint(allocator, "{s}()", .{req_var});
            }
            return std.fmt.allocPrint(allocator, "{s}({s}{s}.default", .{ toesm, req_var, suffix });
        }
        const access = try preamble_writer.allocMemberAccess(allocator, member);
        defer allocator.free(access);
        return std.fmt.allocPrint(allocator, "{s}(){s}", .{ req_var, access });
    }

    /// How the importers of a CommonJS file read `member` of it, when they agree. Null: some take
    /// `module.exports` for the default and others `exports.default`. That is up to the file with
    /// the import (D090), so then no value can stand for the member in all of them.
    pub fn sharedCjsInterop(self: *const Linker, cjs_mod: *const Module, member: []const u8) ?types.Interop {
        const importers = self.cjsImporters(cjs_mod);
        if (importers.static != .mixed) return if (importers.static == .node) .node else .babel;
        const is_same = cjs_mod.can_skip_cjs_default_interop or
            (!preamble_writer.isDefaultExportName(member) and !std.mem.eql(u8, member, CJS_NS_EXPORT_NAME));
        return if (is_same) .babel else null;
    }

    /// The same for the files that open it with `import()`.
    pub fn importCallInterop(self: *const Linker, cjs_mod: *const Module) ?types.Interop {
        return switch (self.cjsImporters(cjs_mod).dynamic) {
            .none, .babel => .babel,
            .node => .node,
            .mixed => if (cjs_mod.can_skip_cjs_default_interop) .babel else null,
        };
    }

    /// How the CommonJS file behind the export `name` of `exporter` is read.
    pub fn interopBehindExport(self: *const Linker, exporter: *const Module, name: []const u8, cjs_mod: *const Module) types.Interop {
        return metadata_mod.cjsInteropMode(self, self.findCjsImportOwner(exporter.index, name, cjs_mod.index.toU32(), 0) orelse exporter);
    }

    const CjsImporters = struct {
        /// The files that read the default or all of the exports, by `import` and by `import()`.
        static: Kind = .none,
        dynamic: Kind = .none,

        const Kind = enum(u8) {
            none,
            node,
            babel,
            mixed,

            fn add(self: *Kind, interop: types.Interop) void {
                const one: Kind = if (interop == .node) .node else .babel;
                self.* = if (self.* == .none or self.* == one) one else .mixed;
            }
        };
    };

    /// Once per build, when the graph is final. A file like React has thousands of importers.
    pub fn collectCjsImporters(self: *Linker) !void {
        self.cjs_importers.clearRetainingCapacity();
        var modules = self.graph.modulesIterator();
        while (modules.next()) |module| {
            if (module.wrap_kind == .cjs) try self.cjs_importers.put(self.allocator, module.index, self.readCjsImporters(module));
        }
    }

    fn cjsImporters(self: *const Linker, cjs_mod: *const Module) CjsImporters {
        return self.cjs_importers.get(cjs_mod.index) orelse self.readCjsImporters(cjs_mod);
    }

    fn readCjsImporters(self: *const Linker, cjs_mod: *const Module) CjsImporters {
        var result: CjsImporters = .{};
        for (cjs_mod.importers.items) |index| {
            const importer = self.graph.getModule(index) orelse continue;
            if (readsCjsDefault(importer, cjs_mod.index)) result.static.add(metadata_mod.cjsInteropMode(self, importer));
        }
        for (cjs_mod.dynamic_importers.items) |index| {
            const importer = self.graph.getModule(index) orelse continue;
            result.dynamic.add(metadata_mod.cjsInteropMode(self, importer));
        }
        return result;
    }

    fn readsCjsDefault(importer: *const Module, cjs_mod: ModuleIndex) bool {
        for (importer.import_bindings) |binding| {
            if (binding.kind != .namespace and !binding.importsDefault()) continue;
            if (binding.import_record_index < importer.import_records.len and importer.import_records[binding.import_record_index].resolved == cjs_mod) return true;
        }
        for (importer.export_bindings) |binding| {
            if (binding.kind == .local or binding.kind == .re_export_star) continue;
            if (binding.kind == .re_export and !preamble_writer.isDefaultExportName(binding.local_name)) continue;
            const record = binding.import_record_index orelse continue;
            if (record < importer.import_records.len and importer.import_records[record].resolved == cjs_mod) return true;
        }
        return false;
    }

    /// re-export 간선을 따라가 `cjs_mod_idx` 를 **직접 import 한 모듈**을 찾는다 (#4659 파생).
    ///
    /// `resolveExportChainInner` 는 체인 끝의 canonical 만 돌려주고 중간 모듈을 버린다.
    /// 그런데 CJS interop 모드는 "그 import 문을 누가 썼는가" 가 정하므로 마지막 홉이 필요하다.
    /// 여기서는 그 한 가지만 좁게 답한다 — 찾지 못하면 null 을 돌려 호출자가 기존 근사로
    /// 폴백하게 한다(정확도는 올리되 새로 틀릴 여지는 만들지 않는다).
    fn findCjsImportOwner(
        self: *const Linker,
        module_idx: ModuleIndex,
        name: []const u8,
        cjs_mod_idx: u32,
        depth: u32,
    ) ?*const Module {
        if (depth > max_chain_depth) return null;
        const m = self.graph.getModule(module_idx) orelse return null;
        const entry = self.export_map.get(.{
            .module_index = @intCast(@backingInt(module_idx)),
            .name = name,
        }) orelse {
            for (m.export_bindings) |binding| {
                if (binding.kind != .re_export_star) continue;
                const source: ModuleIndex = @fromBackingInt(resolvedRecordModule(m.import_records, binding.import_record_index) orelse continue);
                const target = self.resolveExportChain(source, name, 0) orelse continue;
                if (target.module_index.toU32() == cjs_mod_idx) return self.findCjsImportOwner(source, name, cjs_mod_idx, depth + 1);
            }
            return null;
        };
        if (entry.binding.kind == .re_export_namespace)
            return if (resolvedRecordModule(m.import_records, entry.binding.import_record_index) == cjs_mod_idx) m else null;

        // re-export (`export { x as y } from './src'`) — 소스가 CJS 면 이 모듈이 주인이다.
        if (entry.binding.kind == .re_export) {
            const rec_idx = entry.binding.import_record_index orelse return null;
            if (rec_idx >= m.import_records.len) return null;
            const src = m.import_records[rec_idx].resolved;
            if (src.isNone()) return null;
            if (@backingInt(src) == cjs_mod_idx) return m;
            return self.findCjsImportOwner(src, entry.binding.local_name, cjs_mod_idx, depth + 1);
        }

        // `import x from './src'; export { x }` — binding_scanner 가 .local 로 두는 형태.
        if (sourceImportForExport(m, entry.binding, false)) |ib| {
            if (ib.import_record_index >= m.import_records.len) return null;
            const src = m.import_records[ib.import_record_index].resolved;
            if (src.isNone()) return null;
            if (@backingInt(src) == cjs_mod_idx) return m;
            return self.findCjsImportOwner(src, ib.imported_name, cjs_mod_idx, depth + 1);
        }
        return null;
    }

    /// re-export 체인을 거쳐 온 CJS 바인딩의 interop 모드 (#4659 파생).
    ///
    /// `export { default as x } from '<CJS>'` 의 값은 **그 문장을 쓴 모듈**의 형식이 정한다.
    /// 소비자는 이미 정해진 값을 읽을 뿐이다. 그런데 체인이 평탄화되면서 소비자 모듈이
    /// 판정 주체로 들어가 있었다 — `.mjs` entry 가 `"module"` 필드 패키지의 re-export 를
    /// 소비하면 Babel 이어야 할 자리에 Node 모드가 박혔다.
    ///
    /// importer 들이 갈리는 경우(같은 CJS 를 서로 다른 형식이 import)는 이 자리에서 고를 근거가
    /// 없으므로 기존대로 소비자 기준으로 둔다 — 정확도를 올리되 새 모호함은 만들지 않는다.
    pub fn reexportCjsInteropIsNode(
        self: *const Linker,
        cjs_mod: *const Module,
        cjs_mod_idx: u32,
        consumer: *const Module,
        /// 소비자가 **직접** import 한 모듈 — 체인 탐색의 출발점. 소비자 자신에서 시작하면
        /// 그 이름은 소비자의 export 가 아니라 import 라 `export_map` 에서 안 잡힌다.
        chain_start: ModuleIndex,
        imported_name: []const u8,
    ) bool {
        if (self.graph.resolve_cache.platform == .react_native) return false;
        // ① 체인을 따라가 import 문의 주인을 정확히 찾는다.
        if (self.findCjsImportOwner(chain_start, imported_name, cjs_mod_idx, 0)) |owner| {
            return owner.def_format.isNodeEsm();
        }
        // ② 못 찾으면 importer 만장일치 — provider 를 한 형식만 소비하면 그게 답이다.
        switch (self.cjsImporters(cjs_mod).static) {
            .node => return true,
            .babel => return false,
            .none, .mixed => {},
        }
        // ③ 그래도 모호하면 기존 동작(소비자 기준) 유지.
        return consumer.def_format.isNodeEsm();
    }

    /// `import_records[idx].resolved` 가 valid 면 모듈 인덱스 반환, 아니면 null.
    /// `collectExportsRecursive` 의 3개 분기에서 공유.
    inline fn resolvedRecordModule(records: anytype, rec_idx_opt: ?u32) ?u32 {
        const rec_idx = rec_idx_opt orelse return null;
        if (rec_idx >= records.len) return null;
        const src = records[rec_idx].resolved;
        if (src.isNone()) return null;
        return @backingInt(src);
    }

    /// 모듈의 모든 export를 재귀적으로 수집 (export * 체인 포함).
    /// seen: export 이름 dedup, visited: 모듈 수준 dedup (diamond export * 방지).
    pub fn ordinaryCanonicalImportTarget(self: *const Linker, canonical: SymbolRef) ?CanonicalImportTarget {
        if (canonical.synthetic_member != null) return null;
        const provider = self.graph.getModule(canonical.module_index) orelse return null;
        if (provider.wrap_kind == .cjs) return null;
        const binding = provider.findExportBinding(canonical.export_name) orelse return null;
        if (binding.kind != .local or provider.exportBindingSemanticIndex(binding.*) == null) return null;
        const sid = provider.exportBindingSemanticIndex(binding.*) orelse return null;
        if (provider.semantic.?.symbols.items[sid].decl_flags.is_namespace_import) return null;
        const synthetic_default = binding.hasSyntheticDefault(provider.semanticSymbols());
        const witness = if (synthetic_default) facade: {
            if (!self.graph.preserve_modules or !binding.has_default_export_facade or binding.default_export_node == null) return null;
            // Local output publication accepts the actual Source facade, not
            // the namespace-storage admission of an ordinary export.
            const actual = @import("../chunk/cross_chunk_export.zig").Provider.captureLocal(self, provider, binding) catch return null;
            actual.validate(self) catch return null;
            break :facade actual;
        } else @import("../chunk/cross_chunk_export.zig").Provider.capture(self, provider.index.toU32(), binding.exported_name, .ordinary_export) catch return null;
        if (witness.role != .semantic and witness.role != .entry_guard) return null;
        return .{ .canonical = canonical, .provider_symbol = binding.symbol, .provider = witness };
    }

    pub fn collectExportsRecursive(
        self: *const Linker,
        exports: *std.ArrayList(NsExportPair),
        seen: *std.StringHashMapUnmanaged(void),
        visited: *std.AutoHashMapUnmanaged(u32, void),
        module_idx: ModuleIndex,
        depth: u32,
    ) WrapperNameError!void {
        return self.collectExports(true, exports, seen, visited, module_idx, depth);
    }

    pub fn collectNamespaceMembers(
        self: *const Linker,
        exports: *std.ArrayList(NamespaceMember),
        module_idx: ModuleIndex,
    ) WrapperNameError!void {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(self.allocator);
        var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer visited.deinit(self.allocator);
        return self.collectExports(false, exports, &seen, &visited, module_idx, 0);
    }

    fn collectExports(
        self: *const Linker,
        comptime final: bool,
        exports: *std.ArrayList(ExportPair(final)),
        seen: *std.StringHashMapUnmanaged(void),
        visited: *std.AutoHashMapUnmanaged(u32, void),
        module_idx: ModuleIndex,
        depth: u32,
    ) WrapperNameError!void {
        if (depth > max_chain_depth) return;
        const mod_i = @backingInt(module_idx);
        const m = self.graph.getModule(module_idx) orelse return;
        // diamond export * 패턴에서 동일 모듈 재방문 방지
        if ((try visited.getOrPut(self.allocator, mod_i)).found_existing) return;

        // namespace import를 O(1) 조회용 맵으로 수집 (local_name → import_record_index)
        var ns_imports: std.StringHashMapUnmanaged(u32) = .empty;
        defer ns_imports.deinit(self.allocator);
        for (m.import_bindings) |mib| {
            if (mib.kind == .namespace) {
                try ns_imports.put(self.allocator, mib.local_name, mib.import_record_index);
            }
        }

        for (m.export_bindings) |eb| {
            // 일반 export * from (exported_name == "*") → 재귀로 처리 (skip)
            // export * as ns (exported_name != "*") → named export로 포함
            if (eb.kind == .re_export_star) continue;
            if ((try seen.getOrPut(self.allocator, eb.exported_name)).found_existing) continue;
            if (eb.kind != .re_export_namespace and self.exportIsTsType(module_idx, eb.exported_name, 0)) continue;

            const eb_local = m.exportBindingLocalName(eb);
            // ns_target_mod: hoisted ns_var 가 필요한 source 모듈 (registerNamespaceRewrites
            // 가 처리). inline literal 을 직접 만들어 inner_map 에 넣으면 emitStaticMember
            // 가 access site 마다 객체 literal 을 inline emit (#1928). 대신 source mod_idx
            // 만 기록하고 ns_var 등록은 호출 site 가 일임.
            var ns_target_mod: ?u32 = null;
            var owns_actual_local = false;
            var cjs_interop: ?SymbolRef = null;
            var binding_symbol: bundler_symbol.SymbolRef = .invalid;
            var canonical_import: ?CanonicalImportTarget = null;
            var external: ?ExternalExport = null;
            if (eb.kind == .re_export or eb.kind == .re_export_namespace) if (eb.import_record_index) |record_index| {
                if (record_index < m.import_records.len and m.import_records[record_index].is_external) external = .{
                    .record = &m.import_records[record_index],
                    .namespace = eb.kind == .re_export_namespace or std.mem.eql(u8, eb.local_name, "*"),
                    .name = eb.local_name,
                    .file = m.index,
                };
            };
            if (external == null and eb.kind == .re_export and self.external_namespaces.count() > 0) {
                const provided = self.resolveExportChain(module_idx, eb.exported_name, 0);
                if (provided == null or external_reexport.isNamespace(self, provided.?.module_index, provided.?.export_name)) {
                    if (try external_reexport.find(self, module_idx, eb.exported_name)) |origin| external = .{
                        .record = &self.graph.getModule(origin.module).?.import_records[origin.record],
                        .namespace = origin.kind == .namespace,
                        .name = origin.name,
                        .file = origin.module,
                        .several = origin.several,
                    };
                }
            }
            if (external) |value| if (if (value.several) |hub|
                try external_reexport.readSeveral(self, hub, value.name)
            else if (value.namespace)
                try external_reexport.readNamespace(self, value.record, value.file)
            else
                try external_reexport.read(self, value.record, value.name, value.file)) |expression|
            {
                errdefer self.allocator.free(expression);
                try exports.append(self.allocator, .{
                    .exported = eb.exported_name,
                    .local = expression,
                    .owned = true,
                    .init_mod = null,
                    .ns_target_mod = null,
                    .external = if (final) external else {},
                });
                continue;
            };
            var init_mod: ?u32 = if (m.wrap_kind == .esm) mod_i else null;
            if (eb.kind == .local and m.exportBindingSemanticIndex(eb) != null) {
                binding_symbol = eb.symbol;
            }
            const actual_local = if (try @import("../symbol/binding_scanner.zig").eagerNamespaceForExport(self.graph, m, eb)) |namespace| blk: {
                const owner = self.graph.getModule(namespace.module) orelse return error.MissingWrapperSymbol;
                binding_symbol = namespace.toRef();
                init_mod = null;
                break :blk owner.getExportsName(null) orelse return error.MissingWrapperSymbol;
            } else if (eb.kind == .re_export_namespace) blk: {
                if (self.cjsNamespaceOf(m, eb.import_record_index)) |namespace| {
                    cjs_interop = namespace;
                    owns_actual_local = true;
                    init_mod = null;
                    break :blk (try self.cjsNamespaceExportAccess(m, eb.exported_name, namespace)) orelse return error.MissingWrapperSymbol;
                }
                ns_target_mod = resolvedRecordModule(m.import_records, eb.import_record_index);
                break :blk eb_local;
            } else if (eb.kind == .re_export) blk: {
                if (self.resolveExportChain(module_idx, eb.exported_name, 0)) |canonical| {
                    init_mod = if (self.graph.getModule(canonical.module_index)) |cmod|
                        if (cmod.wrap_kind == .esm) @backingInt(canonical.module_index) else null
                    else
                        null;
                    if (self.graph.getModule(canonical.module_index)) |cmod| {
                        // `canonical.export_name` selects an export record, not a local spelling.
                        // Carry its exact local SID only for ordinary semantic local exports;
                        // synthetic members and interop expressions have no such binding.
                        if (canonical.synthetic_member == null) {
                            if (cmod.findExportBinding(canonical.export_name)) |canonical_binding| {
                                if (canonical_binding.kind == .local and
                                    cmod.exportBindingSemanticIndex(canonical_binding.*) != null)
                                {
                                    binding_symbol = canonical_binding.symbol;
                                }
                            }
                        }
                        for (cmod.export_bindings) |ceb| {
                            if (ceb.kind.isReExportAll() and
                                std.mem.eql(u8, ceb.exported_name, canonical.export_name) and
                                !std.mem.eql(u8, ceb.exported_name, "*"))
                            {
                                if (resolvedRecordModule(cmod.import_records, ceb.import_record_index)) |src_mod| {
                                    ns_target_mod = src_mod;
                                }
                            }
                        }
                        // `import * as ns from "./a.js"; export { ns }` in the file behind it.
                        if (ns_target_mod == null) {
                            if (@import("../chunk/chunk.zig").nsReExportTarget(self.graph, canonical.module_index, canonical.export_name)) |target|
                                ns_target_mod = target.toU32();
                        }
                    }
                    if (ns_target_mod == null) {
                        if (final) canonical_import = self.ordinaryCanonicalImportTarget(canonical);
                        // (#4120) canonical 이 CJS 모듈이면 default/named 모두 런타임 interop 멤버라
                        // 진짜 로컬 바인딩이 없다. cjs_interop 에 ref 만 *additive* 기록 →
                        // buildFinalExports(entry/dynamic)가 ESM 은 `var <syn> = <interop>;` materialize +
                        // 식별자 export, CJS/iife 는 expr 를 RHS 로 직접 사용(표현식 specifier·미정의
                        // _default 회피, #4120 Bug A). `local` 자체는 기존대로 — shared ns / fan-out
                        // caller 가 expr(named)/`_default`(default)를 그대로 쓰기 때문(회귀 방지).
                        if (self.graph.getModule(canonical.module_index)) |cm| {
                            if (cm.wrap_kind == .cjs) cjs_interop = canonical;
                        }
                        if (try self.cjsNamespaceExportAccess(m, eb.exported_name, canonical)) |expr| {
                            owns_actual_local = true;
                            init_mod = null;
                            break :blk expr;
                        }
                        break :blk self.resolveToLocalName(canonical) orelse continue;
                    }
                    break :blk eb_local;
                }
                break :blk eb_local;
            } else blk: {
                // `import local; export {local}` owns an import SymbolId, not
                // the provider's output spelling. Carry its exact direct edge.
                if (self.graph.preserve_modules and eb.kind == .local) {
                    if (m.exportBindingSemanticIndex(eb)) |local_sid| {
                        const sem = m.semantic orelse return error.MissingWrapperSymbol;
                        if (sem.symbols.items[local_sid].kind == .import_binding) {
                            for (m.import_bindings) |imported| {
                                if (!imported.local_symbol.eql(eb.symbol) or imported.kind == .namespace) continue;
                                const tree = if (m.ast) |*value| value else return error.MissingWrapperSymbol;
                                if (!m.importBindingOwnsSource(imported, tree) or imported.import_record_index >= m.import_records.len)
                                    return error.MissingWrapperSymbol;
                                const record = m.import_records[imported.import_record_index];
                                if (record.is_external or record.resolved.isNone()) continue;
                                const canonical = self.resolveExportChain(record.resolved, imported.imported_name, 0) orelse continue;
                                if (final) canonical_import = self.ordinaryCanonicalImportTarget(canonical);
                                break;
                            }
                        }
                    }
                }
                ns_target_mod = resolvedRecordModule(m.import_records, ns_imports.get(eb_local));
                // The variable that the file has for it may be gone, when only other files read it.
                if (self.cjsNamespaceOf(m, ns_imports.get(eb_local))) |namespace| {
                    ns_target_mod = null;
                    cjs_interop = namespace;
                    owns_actual_local = true;
                    init_mod = null;
                    break :blk (try self.cjsNamespaceExportAccess(m, eb.exported_name, namespace)) orelse return error.MissingWrapperSymbol;
                }
                if (ns_target_mod == null) break :blk self.getCanonicalByRef(eb.symbol) orelse eb_local;
                break :blk eb_local;
            };

            errdefer if (owns_actual_local) self.allocator.free(actual_local);
            const safe_local = if (owns_actual_local)
                actual_local
            else
                self.safeIdentifierName(actual_local, @intCast(mod_i));

            try exports.append(self.allocator, .{
                .exported = eb.exported_name,
                .local = safe_local,
                .binding_symbol = binding_symbol,
                .canonical_import = if (final) canonical_import else {},
                .owned = owns_actual_local,
                .init_mod = init_mod,
                .ns_target_mod = ns_target_mod,
                .cjs_interop = cjs_interop,
                .external = if (final) external else {},
            });
        }

        // export * 재귀 — export * as ns는 이미 첫 루프에서 인라인 객체로 처리됨.
        // ESM 스펙: export *는 "default"를 제외 (ECMAScript 15.2.3.5).
        // seen에 "default"를 추가하여 하위 모듈의 default export가 수집되지 않도록 함.
        // 직접 선언된 export { default }는 위 첫 루프에서 이미 수집됨.
        try seen.put(self.allocator, "default", {});
        for (m.export_bindings) |eb| {
            if (!eb.kind.isReExportAll()) continue;
            if (!std.mem.eql(u8, eb.exported_name, "*")) continue; // export * as ns는 skip
            if (eb.import_record_index) |rec_idx| {
                if (rec_idx < m.import_records.len) {
                    const source_mod = m.import_records[rec_idx].resolved;
                    if (!source_mod.isNone()) {
                        try self.collectExports(final, exports, seen, visited, source_mod, depth + 1);
                    }
                }
            }
        }
    }

    /// 특정 모듈+import에 대한 resolved binding 조회.
    pub fn getResolvedBinding(self: *const Linker, module_index: u32, span: Span) ?ResolvedBinding {
        const bk = BindingKey{
            .module_index = module_index,
            .span_key = types.spanKey(span),
        };
        return (self.resolved_bindings.getPtr(bk) orelse return null).*;
    }

    /// (#4494) **직접** import(`import x from './a.cjs'`)의 CJS canonical. CJS 가 아니면 null.
    ///
    /// CJS 는 정적 export 가 없어 `resolveExportChain` 이 null → `resolveImports` 가 resolved
    /// binding 을 **등록하지 못한다**(re-export 포워딩만 `resolveOrCjsFallback` 로 등록됨).
    /// 그래서 직접 import 는 import_record 의 target 이 곧 canonical 이고 export 이름은
    /// `ib.imported_name`("default" 또는 멤버명)이다.
    ///
    /// 판정은 `wrap_kind == .cjs` 하나 — `resolveOrCjsFallback` 의 `has_cjs_export_signal` 는
    /// 붙이지 않는다. 여기서 묻는 건 "이 import 가 `require_X()` 썽크를 거치는가"이고, 그 답은
    /// 래핑 여부(=wrap_kind)로 결정된다. metadata 의 preamble 조건(`canonical.wrap_kind == .cjs`)
    /// 과 정확히 같은 집합이어야 억제/등록이 lockstep 을 유지한다.
    pub fn cjsDirectCanonical(self: *const Linker, m: *const Module, ib: ImportBinding) ?SymbolRef {
        if (ib.import_record_index >= m.import_records.len) return null;
        const target = m.import_records[ib.import_record_index].resolved;
        if (target.isNone()) return null;
        const tm = self.graph.getModule(target) orelse return null;
        if (tm.wrap_kind != .cjs) return null;
        return .{ .module_index = target, .export_name = ib.imported_name };
    }

    /// A classic checked read may install the existing typed guard provider.
    /// Its exact final binding also owns every raw bootstrap call in this output.
    pub fn classicEntryGuardRuntimeName(self: *const Linker) error{InvalidEntryGuardProvider}!?[]const u8 {
        if (!self.inline_requires or self.code_splitting or self.graph.preserve_modules) return null;
        const provider = self.graph.entry_guard_ast_provider orelse return null;
        if (!provider.active) return null;
        const target = try @import("../emission/runtime/runtime_entry_guard_ast.zig").exactBinding(self.graph);
        const module = self.graph.getModule(target.module) orelse return error.InvalidEntryGuardProvider;
        if (!module.is_included or module.semantic.?.owner_token != provider.owner) return error.InvalidEntryGuardProvider;
        return self.getCrossChunkGlobalName(target.module.toU32(), module.export_bindings[0].exported_name) orelse
            self.rename_table.get(target) orelse module.symbolName(target.inner) orelse error.InvalidEntryGuardProvider;
    }

    pub fn callsiteTargetName(self: *const Linker, target: anytype) ![]const u8 {
        const module = self.graph.getModule(target.symbol.module) orelse return error.InvalidCallsiteTarget;
        const sem = module.semantic orelse return error.InvalidCallsiteTarget;
        const raw = @backingInt(target.symbol.inner);
        if (target.owner == .unassigned or target.owner != sem.owner_token or raw >= sem.symbols.items.len) return error.InvalidCallsiteTarget;
        try @import("../emission/runtime/runtime_callsite_targets.zig").validateTargetRole(self.graph, target);
        if (target.role == .lexical_initialization_flag)
            return self.rename_table.get(target.symbol) orelse error.MissingLexicalInitializationOutputName;
        if (target.role == .entry_guard) {
            if (self.getCrossChunkGlobalName(target.symbol.module.toU32(), module.export_bindings[0].exported_name)) |name| return name;
        }
        return self.rename_table.get(target.symbol) orelse module.symbolName(target.symbol.inner) orelse error.InvalidCallsiteTarget;
    }

    /// (#4510) **namespace** import(`import * as ns from './x.cjs'`)가 가리키는 CJS canonical.
    /// CJS 가 아니면 null. export 키는 항상 `CJS_NS_EXPORT_NAME`("*") — ns 객체 전체를 뜻한다.
    ///
    /// CJS namespace 는 정적 멤버 해석이 불가능해 `var ns = __toESM(require_X())` preamble 로
    /// 만들어진다. 그 `require_X` 는 CJS 모듈이 속한 청크에만 있으므로, 소비자가 *다른 청크* 면
    /// provider 가 ns 객체를 전역명으로 materialize+export 하고 소비자는 그걸 import 해야 한다
    /// (#4494 의 default/named 와 같은 기계, 키만 "*").
    ///
    /// metadata 의 `pureCjsStarTarget` redirect(단일 `export * from <CJS>` 만 있는 ESM 을 통한
    /// 간접 ns import → underlying CJS 로 canonical 재지정, #3975)까지 동일하게 따라간다 —
    /// chunk.zig(등록)와 metadata.zig(억제)가 **같은 canonical** 을 봐야 lockstep 이 유지된다.
    pub fn cjsNamespaceCanonical(self: *const Linker, m: *const Module, ib: ImportBinding) ?SymbolRef {
        if (ib.kind != .namespace) return null;
        if (ib.import_record_index >= m.import_records.len) return null;
        const target = m.import_records[ib.import_record_index].resolved;
        if (target.isNone()) return null;
        const tm = self.graph.getModule(target) orelse return null;
        if (tm.wrap_kind == .cjs) return .{ .module_index = target, .export_name = CJS_NS_EXPORT_NAME };
        if (@import("star_sources.zig").seesExactNames(ib)) return null;
        const redirected = metadata_mod.pureCjsStarTarget(self, target.toU32()) orelse return null;
        return .{ .module_index = @fromBackingInt(@intCast(redirected)), .export_name = CJS_NS_EXPORT_NAME };
    }

    /// (#4494) import 바인딩이 최종적으로 가리키는 **CJS canonical**(re-export 포워딩 + 직접
    /// import 통합). CJS 가 아니면 null.
    ///
    /// chunk.zig 의 cross-chunk 심볼 등록과 metadata.zig 의 #4120 interop 억제 게이트가 *같은
    /// 판정*을 써야 한다 — 어긋나면 한쪽만 발화해 `require_X is not defined` / 중복선언이 된다.
    /// namespace(별도 ns 합성 경로)·helper 바인딩은 호출부에서 제외한다.
    pub fn cjsCanonicalForBinding(
        self: *const Linker,
        module_index: u32,
        m: *const Module,
        ib: ImportBinding,
    ) ?SymbolRef {
        if (self.getResolvedBinding(module_index, ib.local_span)) |rb| {
            const cm = self.graph.getModule(rb.canonical.module_index) orelse return null;
            if (cm.wrap_kind != .cjs) return null;
            return rb.canonical;
        }
        return self.cjsDirectCanonical(m, ib);
    }

    fn addDiag(
        self: *Linker,
        code: BundlerDiagnostic.ErrorCode,
        severity: BundlerDiagnostic.Severity,
        file_path: []const u8,
        span: Span,
        step: BundlerDiagnostic.Step,
        message: []const u8,
        suggestion: ?[]const u8,
    ) void {
        self.diagnostics.append(self.allocator, .{
            .code = code,
            .severity = severity,
            .message = message,
            .file_path = file_path,
            .span = span,
            .step = step,
            .suggestion = suggestion,
        }) catch {};
    }

    /// rename 결과를 초기화한다. canonical_strings 값을 해제하고 used set / rename_table 을 비운다.
    /// per-chunk rename에서 이전 청크의 결과를 제거할 때 사용.
    pub fn clearCanonicalNames(self: *Linker) void {
        for (self.canonical_strings.items) |s| self.allocator.free(s);
        self.canonical_strings.clearRetainingCapacity();
        self.canonical_names_used.clearRetainingCapacity();
        self.names_restored = false;
        // 값이 방금 free 된 stale slice 를 가리키지 않도록 rename_table 도 함께 clear.
        self.rename_table.clear();
        // ns_export_cache 의 non-owned local 도 rename_table → canonical_strings 를 borrow 하므로
        // (collectExportsRecursive "default" 경로) canonical_strings free 뒤엔 stale → 함께 무효화. #4297
        self.freeNsExportCacheEntries();
        self.ns_export_cache.clearRetainingCapacity();
    }

    /// ns_export_cache 의 모든 엔트리 해제(owned local + 슬라이스). 컨테이너 정리
    /// (deinit vs clearRetainingCapacity)는 호출자가 한다. deinit/clearCanonicalNames 공용.
    fn freeNsExportCacheEntries(self: *Linker) void {
        var nec_it = self.ns_export_cache.iterator();
        while (nec_it.next()) |entry| {
            for (entry.value_ptr.entries) |exp| {
                if (exp.owned) self.allocator.free(exp.local);
            }
            self.allocator.free(entry.value_ptr.entries);
        }
    }

    /// RFC #3940 Sub-PR-L.5a — graph carry-over 가 `module.legacy_rename_oracle.renames` 에 stash 한 rename
    /// (SymbolID→name) 을 build-scope `rename_table` 에 반영한다.
    ///
    /// tree-shake 단계 (link 후, `minify_identifiers=false` + const-materialization AST mutation)
    /// 의 semantic resync 가 symbol idx 를 재배정하면, `transform_prepass.captureRenamesToPending`
    /// 가 (tree_shaker 의 *const linker.rename_table 에서 읽어) new idx 로 module.legacy_rename_oracle.renames 에
    /// 모았다. 여기서 mutable linker 가 적용 — mutated module 의 resync-전 stale entry 를 prune 후
    /// pending 으로 완전 재선언 (구 `syncRenameTableFromCanonical` 의 clear-rebuild 시맨틱 보존).
    /// 소비 후 pending 을 비운다 (value 는 canonical_strings borrow — build-scope, store round-trip 전 clear).
    pub fn applyPendingRenamesForTest(self: *Linker) !void {
        if (!@import("builtin").is_test) @compileError("rename correspondence is a test-only fresh-analysis oracle");
        var mit = self.graph.modules.iterator(0);
        while (mit.next()) |m| {
            if (m.legacy_rename_oracle.renames.count() == 0) {
                m.legacy_rename_oracle.capture_seen = false;
                continue;
            }
            try self.rename_table.removeModule(self.allocator, m.index);
            var it = m.legacy_rename_oracle.renames.map.iterator();
            while (it.next()) |e| {
                try self.rename_table.put(self.allocator, e.key_ptr.*, e.value_ptr.*);
            }
            m.legacy_rename_oracle.renames.clear();
            m.legacy_rename_oracle.capture_seen = false;
        }
    }

    /// unified mangling 산출물을 초기화한다. AST mutation 후 semantic을 재생성한 경우
    /// old symbol id 기준 mangling 결과를 emit에 재사용하면 잘못된 rename이 적용된다.
    pub fn clearMangling(self: *Linker) void {
        if (self.unified_result) |*ur| {
            ur.deinit();
            self.unified_result = null;
        }
        if (self.unified_module_scopes) |masks| masks.deinit();
        self.unified_module_scopes = null;
    }

    /// link() 이후 호출 — rename / mangling / populate* 시퀀스를 한 번에 실행.
    /// bundler 본 path / worker 청크 / tree-shake post-recompute 가 같은 시퀀스를
    /// 호출하므로 단일 엔트리로 묶어 drift 방지.
    pub fn finalize(self: *Linker, opts: struct {
        compute_renames: bool,
        compute_mangling: bool,
        clear_first: bool = false,
        populate_namespace_accesses: bool = true,
        /// dev HMR reuse-hit 전용 — ref_count(populateSymbolRefCounts) populate 를 skip.
        /// reuse-hit 는 computeRenames 도 skip 하고 capture_eligible 이 minify/splitting 을
        /// 제외하므로 ref_count 가 어디서도 소비되지 않는다(아래 populate 가드 주석 참조).
        skip_ref_counts: bool = false,
    }) !void {
        if (opts.clear_first) {
            self.clearCanonicalNames();
            self.clearMangling();
        }
        if (opts.compute_renames) {
            try self.computeRenames();
            if (opts.compute_mangling) try self.computeMangling();
        }
        if (self.cjs_factory_runtime_symbol_id != null or !opts.compute_renames) {
            try self.prepareCjsRuntimeInternalNames();
        }
        try self.prepareEsmRuntimeInternalNames();
        // Keep legacy whitespace-only aliases, and also give virtual
        // parameters a collision-free exact name when a source lexical/import
        // binding owns `exports` or `module` in the body scope.
        try self.assignCjsWrapperParameterAliases(null);
        self.populateReExportAliases();
        self.populateImportSymbols();
        if (opts.populate_namespace_accesses) self.populateNamespaceAccesses();
        self.findNamespaceReceivers();
        // ref_count(populateSymbolRefCounts)는 mangle candidate 우선순위(collectUnifiedInput)에서
        // 소비된다 — 전역 computeMangling 뿐 아니라 code-splitting 의 per-chunk computeChunkMangling
        // (computeRenamesForModules)도 소비하므로 `compute_renames=false` 라고 무조건 skip 하면
        // splitting minified 출력의 짧은-이름 배정이 갈린다. 따라서 dev HMR reuse-hit
        // (skip_ref_counts=true)만 안전하게 skip한다: reuse-hit 는 computeRenames 를 skip 하고
        // capture_eligible 이 minify_identifiers/code_splitting 을 제외하므로 ref_count 가 어디서도
        // 소비되지 않는다. 전체 모듈 import_bindings O(N) 순회 절약(lnk). 첫빌드/fallback/splitting
        // (skip_ref_counts=false)은 종전대로 populate.
        if (!opts.skip_ref_counts) try self.populateSymbolRefCounts();
    }

    fn assignCjsWrapperParameterAliases(self: *Linker, module_indices: ?[]const ModuleIndex) !void {
        if (module_indices) |indices| {
            for (indices) |module_index| {
                const module = self.graph.getModule(module_index) orelse continue;
                try self.assignCjsWrapperParameterAliasesForModule(module);
            }
            return;
        }

        var modules = self.graph.modules.iterator(0);
        while (modules.next()) |module| try self.assignCjsWrapperParameterAliasesForModule(module);
    }

    fn assignCjsWrapperParameterAliasesForModule(self: *Linker, module: *const Module) !void {
        const normal_aliasing = self.minify_whitespace and !self.graph.minify_identifiers and
            self.graph.resolve_cache.platform != .react_native and !self.graph.runtime.flags.cjs_wrap_mangle_disabled;
        if (module.wrap_kind != .cjs) return;
        const sem = module.semantic orelse return;
        const exports_preferred = rt_names.NAMES.CJS_WRAPPER_EXPORTS_MIN;
        const module_preferred = rt_names.NAMES.CJS_WRAPPER_MODULE_MIN;
        const blocks_mangling = sem.scopes.len == 0 or sem.scopes[0].blocksMangling();
        const exports_id = module.cjs_wrapper_exports_parameter_symbol;
        const module_id = module.cjs_wrapper_module_parameter_symbol;
        const exports_sid = if (exports_id) |id| bundler_symbol.SymbolID.make(module.index, @backingInt(id)) else null;
        const module_sid = if (module_id) |id| bundler_symbol.SymbolID.make(module.index, @backingInt(id)) else null;
        var exports_name: ?[]const u8 = null;

        if (exports_id) |id| {
            const raw: usize = @backingInt(id);
            if (raw >= sem.symbols.items.len) return error.InvalidCjsWrapperParameterSymbol;
            const source_binding_conflict = cjsWrapperParameterConflictsWithRoot(module, raw, "exports");
            const needs_alias = source_binding_conflict or (normal_aliasing and !blocks_mangling);
            const sid = exports_sid.?;
            if (needs_alias) {
                const other = if (module_sid) |other_sid|
                    try self.cjsWrapperParameterCurrentName(module, other_sid, @backingInt(module_id.?))
                else
                    null;
                const selected = if (self.rename_table.get(sid)) |existing|
                    (if (isCjsWrapperAlias(existing, exports_preferred) and
                        (other == null or !std.mem.eql(u8, existing, other.?))) existing else try self.allocateCjsWrapperParamAlias(module, sid, exports_preferred, other))
                else
                    try self.allocateCjsWrapperParamAlias(module, sid, exports_preferred, other);
                if (self.rename_table.get(sid) == null or !std.mem.eql(u8, self.rename_table.get(sid).?, selected))
                    try self.assignCjsWrapperAlias(sid, selected);
                exports_name = selected;
            } else {
                exports_name = try self.cjsWrapperParameterCurrentName(module, sid, raw);
            }
        }

        if (module_id) |id| {
            const raw: usize = @backingInt(id);
            if (raw >= sem.symbols.items.len) return error.InvalidCjsWrapperParameterSymbol;
            const source_binding_conflict = cjsWrapperParameterConflictsWithRoot(module, raw, "module");
            const needs_alias = source_binding_conflict or (normal_aliasing and !blocks_mangling);
            if (!needs_alias) return;

            const sid = module_sid.?;
            const selected = if (self.rename_table.get(sid)) |existing|
                (if (isCjsWrapperAlias(existing, module_preferred) and
                    (exports_name == null or !std.mem.eql(u8, existing, exports_name.?))) existing else try self.allocateCjsWrapperParamAlias(module, sid, module_preferred, exports_name))
            else
                try self.allocateCjsWrapperParamAlias(module, sid, module_preferred, exports_name);
            if (self.rename_table.get(sid) == null or !std.mem.eql(u8, self.rename_table.get(sid).?, selected))
                try self.assignCjsWrapperAlias(sid, selected);
        }
    }

    fn cjsWrapperParameterConflictsWithRoot(module: *const Module, raw_symbol_id: usize, name: []const u8) bool {
        if (module.ast == null) return false;
        const sem = module.semantic orelse return true;
        if (sem.scopes.len == 0 or sem.scope_maps.len == 0) return true;
        if (sem.scope_maps[0].get(name) != raw_symbol_id) return true;

        // A poisoned root row can point back to the wrapper parameter itself,
        // hiding a distinct lexical declaration that still owns scope zero.
        // Scan semantic owners only for this ambiguous equal-SID case so a
        // genuine `var exports` redeclaration (which shares the wrapper SID)
        // does not acquire an unnecessary alias.
        for (sem.symbols.items, 0..) |symbol, symbol_index| {
            if (symbol_index == raw_symbol_id) continue;
            if (!symbol.scope_id.isNone()) {
                const scope_index = symbol.scope_id.toIndex();
                if (scope_index != 0 and scope_index < sem.scopes.len and scope_index < sem.scope_maps.len) continue;
            }
            if (symbolMayHaveSpelling(module, symbol_index, name)) return true;
        }
        return false;
    }

    fn symbolMayHaveSpelling(module: *const Module, symbol_index: usize, name: []const u8) bool {
        const sem = module.semantic orelse return true;
        if (symbol_index >= sem.symbols.items.len) return true;
        const symbol = sem.symbols.items[symbol_index];
        const actual_name = if (symbol.synthetic_name.len > 0) symbol.synthetic_name else blk: {
            const span = symbol.name;
            if ((span.start & ast_mod.Ast.STRING_TABLE_BIT) != 0 or span.end <= span.start)
                return true;
            const start: usize = @intCast(span.start);
            const end: usize = @intCast(span.end);
            if (end > module.source.len) return true;
            break :blk module.source[start..end];
        };
        return Scanner.identifierNamesEqual(actual_name, name);
    }

    fn cjsWrapperParameterCurrentName(
        self: *const Linker,
        module: *const Module,
        symbol_id: bundler_symbol.SymbolID,
        raw_symbol_id: usize,
    ) ![]const u8 {
        if (self.rename_table.get(symbol_id)) |name| return name;
        const sem = module.semantic orelse return error.MissingSemantic;
        if (raw_symbol_id >= sem.symbols.items.len) return error.InvalidCjsWrapperParameterSymbol;
        const symbol = sem.symbols.items[raw_symbol_id];
        return symbol.preferredOutputName(module.source);
    }

    fn assignCjsWrapperAlias(self: *Linker, id: bundler_symbol.SymbolID, name: []const u8) !void {
        if (self.rename_table.get(id)) |prior| _ = self.canonical_names_used.fetchRemove(prior);
        try self.canonical_strings.append(self.allocator, name);
        try self.rename_table.put(self.allocator, id, name);
    }

    fn allocateCjsWrapperParamAlias(
        self: *Linker,
        module: *const Module,
        symbol_id: bundler_symbol.SymbolID,
        preferred: []const u8,
        other_param: ?[]const u8,
    ) ![]const u8 {
        if (!(try self.cjsWrapperParamAliasIsUsed(module, symbol_id, preferred)) and
            (other_param == null or !std.mem.eql(u8, preferred, other_param.?)))
        {
            return try self.allocator.dupe(u8, preferred);
        }

        var suffix: usize = 2;
        while (true) : (suffix += 1) {
            const candidate = try std.fmt.allocPrint(self.allocator, "{s}{d}", .{ preferred, suffix });
            if (!(try self.cjsWrapperParamAliasIsUsed(module, symbol_id, candidate)) and
                (other_param == null or !std.mem.eql(u8, candidate, other_param.?)))
            {
                return candidate;
            }
            self.allocator.free(candidate);
        }
    }

    fn cjsWrapperParamAliasIsUsed(
        self: *const Linker,
        module: *const Module,
        ignored_id: bundler_symbol.SymbolID,
        candidate: []const u8,
    ) !bool {
        const sem = module.semantic orelse return true;
        const decode_scratch = try self.allocator.alloc(u8, candidate.len);
        defer self.allocator.free(decode_scratch);
        for (sem.symbols.items, 0..) |symbol, index| {
            if (Scanner.identifierTextEqualsAscii(symbol.nameText(module.source), candidate, decode_scratch)) return true;
            const id = bundler_symbol.SymbolID.make(module.index, @as(u32, @intCast(index)));
            if (id != ignored_id) {
                if (self.rename_table.get(id)) |renamed| {
                    if (std.mem.eql(u8, renamed, candidate)) return true;
                }
            }
        }

        var unresolved = sem.unresolved_references.keyIterator();
        while (unresolved.next()) |name| {
            if (std.mem.eql(u8, name.*, candidate)) return true;
        }

        if (module.ast) |ast| {
            for (ast.nodes.items) |node| {
                const raw_name = switch (node.tag) {
                    .binding_identifier, .identifier_reference, .assignment_target_identifier => ast.getText(node.data.string_ref),
                    else => continue,
                };
                if (Scanner.identifierTextEqualsAscii(raw_name, candidate, decode_scratch)) return true;
            }
        }

        for (rt_names.ALL_SHORT_NAMES) |name| {
            if (std.mem.eql(u8, name, candidate) and
                !std.mem.eql(u8, candidate, rt_names.NAMES.CJS_WRAPPER_EXPORTS_MIN) and
                !std.mem.eql(u8, candidate, rt_names.NAMES.CJS_WRAPPER_MODULE_MIN)) return true;
        }
        return false;
    }

    fn isCjsWrapperAlias(name: []const u8, preferred: []const u8) bool {
        if (!std.mem.startsWith(u8, name, preferred) or name.len <= preferred.len) return std.mem.eql(u8, name, preferred);
        for (name[preferred.len..]) |c| {
            if (!std.ascii.isDigit(c)) return false;
        }
        return true;
    }

    /// pre-shake AST mutation (cross-module const materialize) 직후, 후속 BFS 가
    /// 읽는 populate* 만 좁게 재실행한다. rename/mangling/symbol_ref_counts 는
    /// 의도적으로 제외:
    ///   - rename/mangling: emit 단계 입력. 직후 numeric post-pass 가 또 mutation 할
    ///     수 있어 bundler 가 모든 mutation 이 settle 된 뒤 한 번만 계산해야 한다
    ///     (#2502: 두 번 호출되면 inner 결과가 outer `clear_first` 로 폐기 → 낭비).
    ///   - populateSymbolRefCounts: semantic fanout은 재집계하지만 기존 alias
    ///     증분 정책은 멱등하지 않음. inner에서 빼고 outer에서 한 번만 집계한다.
    /// `*const Linker` 시그니처 — populate* 모두 const-self interior mutation 만 함.
    pub fn refreshAfterAstMutation(self: *const Linker) void {
        self.populateReExportAliases();
        self.populateImportSymbols();
        self.populateNamespaceAccesses();
    }

    /// 특정 모듈들만 대상으로 이름 충돌을 감지하고 리네임을 계산한다.
    /// code splitting에서 사용 — 각 청크는 독립된 네임스페이스이므로
    /// 같은 이름이 다른 청크에 있어도 충돌하지 않는다.
    ///
    /// 기존 canonical_names를 초기화한 뒤, module_indices에 포함된
    /// 모듈의 top-level 심볼만 대상으로 충돌을 감지한다.
    /// cross-chunk import 이름을 점유로 등록하면서 이름 충돌을 해결한다.
    /// occupied_names: cross-chunk import로 이 청크에 도입되는 이름 목록.
    /// 이 이름들은 import 문으로 유지되므로 로컬 심볼과 충돌하면 로컬을 rename해야 함.
    /// The caller must own these bytes independently of canonical_strings:
    /// this pass clears prior canonical names before reading the reservations.
    pub fn computeRenamesForModules(
        self: *Linker,
        module_indices: []const ModuleIndex,
        occupied_names: []const []const u8,
    ) !void {
        var facts: ChunkRenameFacts = .{};
        return self.computeChunkRenames(module_indices, occupied_names, &facts);
    }

    /// One instance per emission. Provider ownership and source scopes stay
    /// fixed across chunks. Each chunk still checks the producer's exact IDs
    /// and restores its own rename table after clearCanonicalNames().
    pub const ChunkRenameFacts = struct {
        no_class_provider: bool = false,
        interop_shadow: ?bool = null,
        raw_interop_owner: ?ModuleIndex = null,

        fn shadowsInteropHelper(facts: *ChunkRenameFacts, linker: *const Linker) bool {
            if (facts.interop_shadow == null) facts.interop_shadow = linker.interopHelperIsShadowedForGood();
            return facts.interop_shadow.?;
        }
    };

    pub fn computeChunkRenames(
        self: *Linker,
        module_indices: []const ModuleIndex,
        occupied_names: []const []const u8,
        facts: *ChunkRenameFacts,
    ) !void {
        // 이전 청크의 리네임 결과 제거
        self.clearCanonicalNames();
        // Clearing the previous chunk removed the HMR runtime rows as well.
        // Restore them before parallel metadata readers can race to do so.
        try self.ensureHmrRuntimeInternalNames();
        const shared_cjs_imports = @import("shared_cjs_imports.zig");
        try shared_cjs_imports.collect(self, module_indices);

        // 미해결 참조 수집 (해당 청크의 모듈만)
        self.reserved_globals.clearRetainingCapacity();
        try self.reserveSplitLexicalGetterGlobal();
        var needs_cjs_runtime = false;
        var needs_esm_runtime = false;
        var needs_to_binary_runtime = false;
        for (module_indices) |mod_idx| {
            const m = self.graph.getModule(mod_idx) orelse continue;
            if ((!self.tree_shaker_active or m.is_included) and m.wrap_kind == .cjs)
                needs_cjs_runtime = true;
            if ((!self.tree_shaker_active or m.is_included) and m.wrap_kind == .esm)
                needs_esm_runtime = true;
            if ((!self.tree_shaker_active or m.is_included) and m.loader == .binary and m.source.len > 0)
                needs_to_binary_runtime = true;
            const sem = m.semantic orelse continue;
            var urit = sem.unresolved_references.iterator();
            while (urit.next()) |entry| {
                try self.reserved_globals.put(self.allocator, entry.key_ptr.*, {});
            }
        }
        // (#4533) global-identifier + 래퍼 이름을 예약한다. 두 갈래를 모두 예약해야 한다:
        //   (a) **선언측** — 이 청크에 놓이는 wrapped 모듈의 래퍼(`var require_X = __commonJS`)와
        //       동명인 **사용자 top-level 심볼**이 이 청크에 있으면 중복 선언 SyntaxError(#4530).
        //   (b) **참조측** — 이 청크의 소비자가 import 하는 래퍼. `pickConsumerShadowName` 후보가
        //       형제 래퍼(`require_x$1`) 이름과 겹치면 오컴파일(#4533).
        //
        // ⚠️ **전 모듈 래퍼를 예약하면 안 된다**: reserved_globals 는 calculateRenames 도 쓰므로,
        // 이 청크와 무관한 래퍼 이름까지 예약하면 그 이름과 동명인 **다른 청크의 사용자 심볼**이
        // 불필요하게 리네임돼 content-hash 파일명이 흔들린다. (a)+(b) 로 청크 범위에 한정한다.
        for (self.global_identifiers) |name| try self.reserved_globals.put(self.allocator, name, {});
        // Nearly every file imports the same few wrapped modules, for example the JSX runtime.
        var has_wrapper_names = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, self.graph.moduleCount());
        defer has_wrapper_names.deinit(self.allocator);
        for (module_indices) |mod_idx| {
            const cm = self.graph.getModule(mod_idx) orelse continue;
            try self.reserveWrapperNames(cm); // (a) 선언측
            // (b) 참조측 — 이 청크가 참조하는 래퍼(일반 import + require.context)를 예약해
            // pickConsumerShadowName 후보가 형제 래퍼와 안 겹치게. 단일 iterator 로 shadow/게이트와 정합.
            const C = struct {
                linker: *Linker,
                done: *std.DynamicBitSetUnmanaged,

                fn cb(c: @This(), w: *const Module, _: bool) !bool {
                    if (c.done.isSet(w.index.toUsize())) return false;
                    c.done.set(w.index.toUsize());
                    try c.linker.reserveWrapperNames(w);
                    return false;
                }
            };
            try self.forEachWrapperImportTarget(cm, C{ .linker = self, .done = &has_wrapper_names }, C.cb);
        }
        if (needs_cjs_runtime) try self.reserveCjsRuntimeName();
        if (needs_esm_runtime) try self.reserveEsmRuntimeName();
        if (needs_to_binary_runtime) try self.reserveToBinaryRuntimeName();
        if ((self.graph.interop_ast_provider != null and self.esm_interop_runtime_names != null) or self.chunkMayNeedEsmInteropRuntime(module_indices)) try self.reserveEsmInteropRuntimeNames(facts);
        self.clearCjsMemberLocals();
        for (module_indices) |mod_idx| {
            const m = self.graph.getModule(mod_idx) orelse continue;
            if (m.is_entry_point or m.dynamic_importers.items.len > 0 or self.graph.preserve_modules)
                try self.reserveCjsMemberLocals(m, occupied_names);
        }

        // 1. 지정된 모듈의 top-level 심볼 이름 수집
        var name_to_owners: NameToOwnersMap = .empty;
        defer {
            var vit = name_to_owners.valueIterator();
            while (vit.next()) |list| list.deinit(self.allocator);
            name_to_owners.deinit(self.allocator);
        }

        // cross-chunk import 이름을 "점유"로 등록 — exec_index=0 (가장 낮음)으로
        // 등록하여 충돌 시 로컬 심볼이 rename됨 (import 이름이 우선 유지)
        for (occupied_names) |name| {
            if (std.mem.eql(u8, name, "default")) continue;
            const entry = try name_to_owners.getOrPut(self.allocator, name);
            if (!entry.found_existing) {
                entry.value_ptr.* = .empty;
            }
            try entry.value_ptr.append(self.allocator, .{
                .module_index = std.math.maxInt(u32), // 특수 마커 — 실제 모듈 아님
                .exec_index = 0, // 가장 낮은 exec_index → 원본 이름 유지
                .path = "", // marker — 항상 정렬 우선 (사전순 최상)
            });
        }

        try self.collectNamesOfModules(module_indices, &name_to_owners);
        try self.addCjsRuntimeNameOwner(&name_to_owners);

        // (#4563) nested-binding 캐시 — calculateRenames/resolveNestedShadowConflicts/
        // resolveWrapperConsumerShadows 3 소비처 공용(글로벌 computeRenames 와 동일 위치). hasNestedBinding
        // O(1). defer 로 에러 경로에서도 해제(code-review: non-defer clear 는 에러 시 populated 잔존).
        try self.buildNestedBindingCache(&name_to_owners);
        defer self.clearNestedBindingCache();

        try self.resolvePostGraphOutputHintNames(&name_to_owners, module_indices);

        // 2. 충돌하는 이름에 대해 리네임 계산 (cross-chunk 점유 마커는 skip)
        try self.calculateRenames(&name_to_owners, true);

        // The same generated-global deconflict must run for each chunk's own
        // nested scopes before cross-chunk import shadow resolution.
        try self.resolveExplicitGlobalShadows(&name_to_owners, module_indices);

        // 2.05 (#4563/#4566) import binding 의 canonical(hoisted module-level)이 그 모듈의 nested 스코프
        // 바인딩과 충돌하면(`const channels = channels.set(...)` self-TDZ = khroma rgba) 해소한다. 전역
        // computeRenames(비-splitting)는 resolveNestedShadowConflicts 로 하는데 이 per-chunk 경로엔 빠져
        // splitting/preserve-modules 서만 깨졌다. target 이 **같은 청크**면 target canonical 을 rename
        // (#4563), **다른 청크/파일경계**(cross-chunk splitting·preserve-modules)면 target 을 못 건드리므로
        // **consumer 의 nested 바인딩**을 rename(#4566) — resolveNestedShadowForModule 이 분기.
        try self.resolveNestedShadowConflicts(&name_to_owners, module_indices);

        // 2.1 주입된 래퍼 참조가 소비자 스코프 바인딩에 가려지는 것 방지 (#4533). code-splitting 은
        // 이 per-chunk 경로만 타므로 여기서도 불러야 한다(전역 computeRenames 는 안 탄다). 소비자
        // 바인딩을 리네임하는 방식이라 그 소비자가 이 청크에 있어야 반영된다 → module_indices 대상.
        try self.resolveWrapperConsumerShadows(&name_to_owners, module_indices);
        try self.renameStrictReservedBindings(&name_to_owners, module_indices);
        try self.preparePinnedClassDescriptorHelperNames(facts);

        // Lazy entry exports have their own property keys. Forcing such a key
        // back onto a local here can undo calculateRenames and replace another
        // module's variable with the same spelling. Retain the legacy local-key
        // convention only for providers without a separately planned key.
        if (self.graph.lazy_compilation) {
            for (module_indices) |mod_idx| {
                const inner = self.cross_chunk_global_names.get(mod_idx.toU32()) orelse continue;
                // (#4494) CJS-wrapped owner 는 제외. CJS 전역명은 semantic local이 아니라 emitter가
                // materialize하므로, export spelling으로 CJS 클로저 안의 동명 private SID를 찾지 않는다.
                if (self.graph.getModule(mod_idx)) |om| {
                    if (om.wrap_kind == .cjs) continue;
                }
                var git = inner.iterator();
                while (git.next()) |e| {
                    // `linkNamespaceCrossChunk` registers the generated namespace object under
                    // its exact target module and local name. It has no source ExportBinding or
                    // semantic SymbolId; its global alias was handed to the shared namespace
                    // owner when cross-chunk names were assigned.
                    if (self.isSharedNamespaceAssignment(mod_idx.toU32(), e.key_ptr.*, e.value_ptr.*)) continue;
                    if (self.graph.getModule(mod_idx)) |owner| {
                        if (owner.findLocalExportSemanticIndex(e.key_ptr.*)) |sid| {
                            if (self.lazy_entry_keys.contains(bundler_symbol.SymbolID.make(mod_idx, sid))) continue;
                        }
                    }
                    const dup = try self.allocator.dupe(u8, e.value_ptr.*);
                    if (!try self.putCanonicalNameForLocalExport(mod_idx.toU32(), e.key_ptr.*, dup)) {
                        // A re-export key is a public alias, not a lexical binding in this
                        // module. Its canonical provider or generated namespace owner carries
                        // the rename; using the public spelling in findSymbolIdx can select an
                        // unrelated private local (for example `const math` beside
                        // `export * as math`).
                        self.allocator.free(dup);
                    }
                }
            }
        }

        // 3. #4045: production code splitting + minify 시 deconflict 이후 청크 *내부*
        // 로컬 식별자를 축약(mangle)한다. deconflict(calculateRenames)를 먼저 돌려
        // 단일 번들의 computeRenames→computeMangling 순서를 그대로 재현 — 1-char
        // cross-module 충돌 등 mangleAll 이 skip 하는 케이스가 먼저 해소된다.
        // cross-chunk export 이름은 emit 의 `export { local as public }` 브리지가
        // 보존하므로 별도 예약 불필요. import 경계 이름만 occupied_names 로 보호.
        //
        // (#4532 증상1 minify) preserve-modules 도 포함한다. preserve-modules 는 각 모듈이
        // 별도 청크(파일)라, 전역명은 mangle **이후** chunk phase 에 negotiate 된다. 여기서
        // per-chunk mangle 을 돌리면 occupied_names(= imports_from 의 crossChunkBindingName =
        // 전역명 + 별칭)가 예약돼, mangled nested 로컬이 소비 전역명(예 `te`)을 shadow 하지
        // 않는다(splitting 과 동일 메커니즘으로 통일). provider 는 `export { local as global }`
        // (ESM)·forwarding read(CJS)로 브리지하므로 top-level 을 mangle 해도 파일 경계 참조가
        // 유지된다. splitting+preserve 조합도 code_splitting 항으로 이미 포함됐다.
        if (self.graph.minify_identifiers and (self.graph.code_splitting or self.graph.preserve_modules)) {
            try self.computeChunkMangling(module_indices, occupied_names);
        }
        try shared_cjs_imports.assignNames(self);

        // clearCanonicalNames above also drops the graph-wide CJS callback
        // aliases. Reassign the aliases for this chunk after its final rename
        // and mangling pass so the emitter can resolve each callback parameter
        // from its exact SymbolId, including when a root lexical binding owns
        // the source spelling.
        try self.assignCjsWrapperParameterAliases(module_indices);
    }

    /// 단일 청크(`module_indices`)의 top-level + nested 식별자를 mangle 한다.
    /// `computeMangling`(전역)의 per-chunk 대응 — `collectUnifiedInput` 을 청크 필터로
    /// 호출하고 결과 Phase A 를 `rename_table` 에, Phase B 를 `unified_result` 에 보관한다.
    /// emit 루프는 청크 단위로 순차 실행되므로 청크마다 `unified_result` 를 덮어써도 안전
    /// (metadata 가 Phase B 값을 dupe 해 소유 — borrowed slice UAF 없음).
    fn computeChunkMangling(
        self: *Linker,
        module_indices: []const ModuleIndex,
        occupied_names: []const []const u8,
    ) !void {
        // 이전 청크의 Phase B 산출물 해제 (다음 emit 전 fresh). 첫 청크는 null → no-op.
        self.clearMangling();

        // In the order of the graph, as for one file: the names depend on it.
        const files = try self.allocator.alloc(u32, module_indices.len);
        defer self.allocator.free(files);
        for (files, module_indices) |*number, index| number.* = index.toU32();
        std.mem.sortUnstable(u32, files, {}, std.sort.asc(u32));

        // deconflict 가 먼저 넣은 rename_table stale entry 는 injectPhaseARenames 의
        // assignSymbolCanonical 이 used set 에서 제거 후 덮어쓴다. occupied_names 는
        // cross-chunk import 경계 → collectUnifiedInput 이 reserved 로 보호.
        try self.runUnifiedMangle(files, occupied_names);
    }
};

const HoistedBlockMapMutation = enum {
    wrong_spelling_same_scope,
    same_spelling_other_scope,
    out_of_range_symbol,
    max_symbol_index,
    alias_only,
    duplicate_alias,
    root_shadow_hides_bad_row,
    missing_symbol_scope,
    invalid_symbol_scope,
    invalid_symbol_span,
};

fn expectHoistedBlockMapMutationRejected(mutation: HoistedBlockMapMutation) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    graph.transform_options_base.unsupported.block_scoping = true;
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();

    const spans = [_]Span{
        .{ .start = 0, .end = 4 },
        .{ .start = 5, .end = 9 },
        .{ .start = 10, .end = 14 },
        .{ .start = 15, .end = 19 },
    };
    var symbols: std.ArrayList(semantic_symbol.Symbol) = .empty;
    try symbols.append(arena_allocator, .{ .name = spans[0], .scope_id = @fromBackingInt(1), .kind = .variable_const, .declaration_span = spans[0] });
    try symbols.append(arena_allocator, .{ .name = spans[1], .scope_id = @fromBackingInt(1), .kind = .variable_const, .declaration_span = spans[1] });
    try symbols.append(arena_allocator, .{ .name = spans[2], .scope_id = @fromBackingInt(2), .kind = .variable_const, .declaration_span = spans[2] });
    try symbols.append(arena_allocator, .{ .name = spans[3], .scope_id = @fromBackingInt(0), .kind = .variable_const, .declaration_span = spans[3] });

    var root_map: std.StringHashMapUnmanaged(usize) = .empty;
    var first_block_map: std.StringHashMapUnmanaged(usize) = .empty;
    try first_block_map.put(arena_allocator, "real", 0);
    var second_block_map: std.StringHashMapUnmanaged(usize) = .empty;
    try second_block_map.put(arena_allocator, "real", 2);
    var scope_maps = [_]std.StringHashMapUnmanaged(usize){ root_map, first_block_map, second_block_map };
    const scopes = [_]SemanticScope{
        .{ .parent = .none, .kind = .module, .is_strict = true },
        .{ .parent = @fromBackingInt(0), .kind = .block, .is_strict = true },
        .{ .parent = @fromBackingInt(0), .kind = .block, .is_strict = true },
    };
    const semantic = ModuleSemanticData{
        .symbols = symbols,
        .scopes = &scopes,
        .scope_maps = &scope_maps,
        .exported_names = .empty,
        .symbol_ids = &.{},
        .unresolved_references = .empty,
    };
    var module = Module.init(@fromBackingInt(@as(u32, 0)), "entry.ts");
    module.source = "real evil real real";
    module.semantic = semantic;

    switch (mutation) {
        .wrong_spelling_same_scope => try scope_maps[1].put(arena_allocator, "real", 1),
        .same_spelling_other_scope => try scope_maps[1].put(arena_allocator, "real", 2),
        .out_of_range_symbol => try scope_maps[1].put(arena_allocator, "real", symbols.items.len),
        .max_symbol_index => try scope_maps[1].put(arena_allocator, "real", std.math.maxInt(usize)),
        .alias_only => {
            _ = scope_maps[1].remove("real");
            try scope_maps[1].put(arena_allocator, "alias", 0);
        },
        .duplicate_alias => try scope_maps[1].put(arena_allocator, "alias", 0),
        .root_shadow_hides_bad_row => {
            try root_map.put(arena_allocator, "real", 3);
            scope_maps[0] = root_map;
            try scope_maps[1].put(arena_allocator, "real", 1);
        },
        .missing_symbol_scope => symbols.items[0].scope_id = .none,
        .invalid_symbol_scope => symbols.items[0].scope_id = @fromBackingInt(@intCast(scopes.len + 1)),
        .invalid_symbol_span => symbols.items[0].name.end = @intCast(module.source.len + 1),
    }

    const Ctx = struct {
        fn add(_: @This(), _: []const u8, _: u32) anyerror!void {}
    };
    try std.testing.expectError(
        error.InvalidTopLevelOwnerSymbolIdentity,
        linker.forEachHoistedBlockOwner(&module, Ctx, .{}, Ctx.add),
    );
}

test "ES5 hoisted-block owner collection rejects ten hostile scope-map mutations" {
    inline for (@typeInfo(HoistedBlockMapMutation).@"enum".field_values) |value| {
        try expectHoistedBlockMapMutationRejected(@fromBackingInt(@intCast(value)));
    }
}

test "ES5 hoisted-block owner keeps its exact SID in a cross-module collision" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "entry.mjs",
        .data = "import './provider.mjs'; { const collision = 1; console.log(collision); }",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "provider.mjs",
        .data = "export const collision = 2;",
    });
    const entry_path = try @import("../../tests/test_helpers.zig").absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry_path);

    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    graph.transform_options_base.unsupported = @import("../../../transformer/compat.zig").fromESTarget(.es5);
    try graph.build(std.testing.io, &.{entry_path});

    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    try linker.computeRenames();

    const entry_index = graph.path_to_module.get(entry_path) orelse return error.MissingEntryModule;
    const provider = blk: {
        var it = graph.modulesIterator();
        while (it.next()) |module| {
            if (std.mem.endsWith(u8, module.path, "/provider.mjs")) break :blk module;
        }
        return error.MissingProviderModule;
    };
    const entry = graph.getModule(entry_index) orelse return error.MissingEntryModule;
    const entry_semantic = entry.semantic orelse return error.MissingEntrySemantic;
    var block_owner: ?bundler_symbol.SymbolID = null;
    for (entry_semantic.scopes, 0..) |scope, scope_index| {
        if (scope_index == 0 or scope.kind != .block or scope_index >= entry_semantic.scope_maps.len) continue;
        const symbol_index = entry_semantic.scope_maps[scope_index].get("collision") orelse continue;
        if (symbol_index >= entry_semantic.symbols.items.len) return error.InvalidTopLevelOwnerSymbolIdentity;
        const symbol = entry_semantic.symbols.items[symbol_index];
        if (symbol.scope_id.toIndex() != scope_index or symbol.kind != .variable_const) continue;
        if (block_owner != null) return error.AmbiguousHoistedBlockOwner;
        block_owner = bundler_symbol.SymbolID.make(entry_index, @as(u32, @intCast(symbol_index)));
    }
    const block_id = block_owner orelse return error.MissingHoistedBlockOwner;
    const provider_semantic = provider.semantic orelse return error.MissingProviderSemantic;
    const provider_symbol = provider_semantic.scope_maps[0].get("collision") orelse return error.MissingProviderOwner;
    const provider_id = bundler_symbol.SymbolID.make(provider.index, @as(u32, @intCast(provider_symbol)));
    var name_to_owners: Linker.NameToOwnersMap = .empty;
    defer {
        var owners_it = name_to_owners.valueIterator();
        while (owners_it.next()) |owners| owners.deinit(std.testing.allocator);
        name_to_owners.deinit(std.testing.allocator);
    }
    try linker.collectModuleNames(entry, entry_index.toU32(), &name_to_owners);
    try linker.collectModuleNames(provider, provider.index.toU32(), &name_to_owners);
    const owners = (name_to_owners.get("collision") orelse return error.MissingCollisionOwners).items;
    try std.testing.expectEqual(@as(usize, 2), owners.len);
    var saw_block_owner = false;
    var saw_provider_owner = false;
    for (owners) |owner| {
        const owner_id = owner.symbol_id orelse return error.MissingCollisionOwnerSymbolId;
        saw_block_owner = saw_block_owner or bundler_symbol.SymbolID.eql(owner_id, block_id);
        saw_provider_owner = saw_provider_owner or bundler_symbol.SymbolID.eql(owner_id, provider_id);
    }
    try std.testing.expect(saw_block_owner and saw_provider_owner);
}

test "consumer shadow renaming rejects a same-name SID from another scope" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "entry.mjs",
        .data = "const target = 1; function nested() { const target = 2; return target; }",
    });
    const entry_path = try @import("../../tests/test_helpers.zig").absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry_path);

    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{entry_path});

    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();
    const module_index = graph.path_to_module.get(entry_path) orelse return error.MissingEntryModule;
    const module = graph.getModule(module_index) orelse return error.MissingEntryModule;
    const semantic = &(module.semantic orelse return error.MissingEntrySemantic);
    if (semantic.scope_maps.len < 2) return error.MissingNestedTargetScope;
    const root_symbol = semantic.scope_maps[0].get("target") orelse return error.MissingRootTarget;
    var nested_symbol: ?usize = null;
    for (semantic.scope_maps[1..]) |scope_map| {
        const candidate = scope_map.get("target") orelse continue;
        if (candidate < semantic.symbols.items.len and
            semantic.symbols.items[candidate].scope_id.toIndex() > 0)
        {
            nested_symbol = candidate;
            break;
        }
    }
    const wrong_owner = nested_symbol orelse return error.MissingNestedTarget;
    try std.testing.expect(root_symbol != wrong_owner);

    // The root spelling still reads "target", but the row now points to the
    // nested declaration's valid, same-spelling SymbolId.
    try @constCast(&semantic.scope_maps[0]).put(module.parse_arena.?.allocator(), "target", wrong_owner);
    var name_to_owners: Linker.NameToOwnersMap = .empty;
    try std.testing.expectError(
        error.InvalidTopLevelOwnerSymbolIdentity,
        linker.renameConsumerScopeBindings(
            module_index.toU32(),
            module,
            semantic,
            "target",
            &name_to_owners,
            0,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), linker.rename_table.count());
}

test "explicit-global shadow lookup rejects a same-name SID from another scope" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "entry.mjs",
        .data = "function run(Object) { function nested(Object) { return Object; } class C { static ['val' + 'ue']() { return 10; } } return [C.value(), Object, nested(3)]; }",
    });
    const entry_path = try @import("../../tests/test_helpers.zig").absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry_path);

    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    graph.transform_options_base.unsupported = @import("../../../transformer/compat.zig").fromESTarget(.es5);
    try graph.build(std.testing.io, &.{entry_path});

    const module_index = graph.path_to_module.get(entry_path) orelse return error.MissingEntryModule;
    const module = graph.moduleAtMut(module_index).?;
    const semantic = &(module.semantic orelse return error.MissingEntrySemantic);
    const ast = &(module.ast orelse return error.MissingEntryAst);
    const transform_cache = module.transform_cache orelse return error.MissingExplicitGlobalTransformCache;
    const root = ast.transformed_root orelse return error.MissingEntryRoot;
    const Frame = struct { node: NodeIndex, parent: ?u32 };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(std.testing.allocator);
    try stack.append(std.testing.allocator, .{ .node = root, .parent = null });
    var parents: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer parents.deinit(std.testing.allocator);
    var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer visited.deinit(std.testing.allocator);
    while (stack.pop()) |frame| {
        if (frame.node.isNone() or @backingInt(frame.node) >= ast.nodes.items.len) continue;
        const raw = @backingInt(frame.node);
        if (!visited.contains(raw)) {
            try visited.put(std.testing.allocator, raw, {});
            if (frame.parent) |parent| try parents.put(std.testing.allocator, raw, parent);
            var children = ast_walk.children(ast, ast.getNode(frame.node));
            while (children.next()) |child| {
                if (!child.isNone()) try stack.append(std.testing.allocator, .{ .node = child, .parent = raw });
            }
        }
    }
    var owner_scope: ?usize = null;
    var owner_symbol: ?usize = null;
    for (transform_cache.explicit_global_ref_nodes) |raw| {
        if (raw >= ast.nodes.items.len or ast.nodes.items[raw].tag != .identifier_reference) continue;
        if (!std.mem.eql(u8, ast.getText(ast.nodes.items[raw].data.string_ref), "Object")) continue;
        var node_cursor: ?u32 = raw;
        var scope_cursor: ?u32 = null;
        var node_hops: usize = 0;
        while (node_cursor) |node| : (node_hops += 1) {
            if (node_hops > ast.nodes.items.len) return error.CyclicExplicitGlobalParent;
            if (semantic.scope_owner_map.get(node)) |scope| {
                scope_cursor = scope;
                break;
            }
            node_cursor = parents.get(node);
        }
        var scope = scope_cursor orelse continue;
        var hops: usize = 0;
        while (true) : (hops += 1) {
            if (scope >= semantic.scopes.len or hops >= semantic.scopes.len) return error.InvalidExplicitGlobalScope;
            const scope_index: usize = @intCast(scope);
            if (scope_index < semantic.scope_maps.len) {
                if (semantic.scope_maps[scope_index].get("Object")) |symbol_index| {
                    owner_scope = scope_index;
                    owner_symbol = symbol_index;
                    break;
                }
            }
            const parent = semantic.scopes[scope_index].parent;
            if (parent.isNone()) break;
            scope = parent.toIndex();
        }
        if (owner_scope != null) break;
    }
    const actual_scope = owner_scope orelse return error.MissingExplicitGlobalOwnerScope;
    const actual_symbol = owner_symbol orelse return error.MissingExplicitGlobalOwnerSymbol;
    if (actual_symbol >= semantic.symbols.items.len) return error.InvalidExplicitGlobalBinding;

    var decoy_symbol: ?usize = null;
    for (semantic.scope_maps, 0..) |scope_map, scope_index| {
        if (scope_index == actual_scope) continue;
        const candidate = scope_map.get("Object") orelse continue;
        if (candidate >= semantic.symbols.items.len) continue;
        const symbol = semantic.symbols.items[candidate];
        if (symbol.scope_id.isNone() or symbol.scope_id.toIndex() != scope_index) continue;
        if (!bundler_symbol.SymbolID.eql(
            bundler_symbol.SymbolID.make(module_index, @as(u32, @intCast(candidate))),
            bundler_symbol.SymbolID.make(module_index, @as(u32, @intCast(actual_symbol))),
        )) {
            decoy_symbol = candidate;
            break;
        }
    }
    const wrong_owner = decoy_symbol orelse return error.MissingExplicitGlobalDecoy;
    try std.testing.expect(semantic.symbols.items[wrong_owner].scope_id.toIndex() != actual_scope);

    try @constCast(&semantic.scope_maps[actual_scope]).put(
        module.parse_arena.?.allocator(),
        "Object",
        wrong_owner,
    );
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();
    var name_to_owners: Linker.NameToOwnersMap = .empty;
    try std.testing.expectError(
        error.InvalidExplicitGlobalBinding,
        linker.resolveExplicitGlobalShadowsInModule(module_index.toU32(), &name_to_owners),
    );
    try std.testing.expectEqual(@as(usize, 0), linker.rename_table.count());
}

test "default-export compatibility owner rejects a missing SID beside a same-named synthetic decoy" {
    const local_module: ModuleIndex = @fromBackingInt(@as(u32, 0));
    const foreign_module: ModuleIndex = @fromBackingInt(@as(u32, 1));
    const invalid_export_refs = [_]bundler_symbol.SymbolRef{
        .invalid,
        .{ .alias = .{ .module = local_module, .symbol = @fromBackingInt(@as(u32, 1)) } },
        .makeSemantic(local_module, @as(u32, 0)), // points at the unrelated synthetic decoy
        .makeSemantic(foreign_module, @as(u32, 0)),
        .makeSemantic(local_module, @as(u32, 99)),
    };
    for (invalid_export_refs) |export_ref| {
        for ([_]bool{ false, true }) |has_root_map_row| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const arena_allocator = arena.allocator();

            var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
                .inputs = @import("../../tests/test_helpers.zig").inputs,
            });
            defer cache.deinit();
            var graph = ModuleGraph.init(std.testing.allocator, &cache);
            defer graph.deinit();
            var linker = Linker.init(std.testing.allocator, &graph, .esm);
            defer linker.deinit();

            const local_span = Span{ .start = 0, .end = 3 };
            var symbols: std.ArrayList(semantic_symbol.Symbol) = .empty;
            try symbols.append(arena_allocator, .{
                .name = Span.EMPTY,
                .scope_id = .none,
                .kind = .variable_var,
                .declaration_span = Span.EMPTY,
                .synthetic_kind = .standalone_generated_binding,
                .synthetic_name = "foo",
            });

            var root_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
            if (has_root_map_row) try root_scope_map.put(arena_allocator, "foo", 0);
            var scope_maps = [_]std.StringHashMapUnmanaged(usize){root_scope_map};
            const scopes = [_]SemanticScope{.{ .parent = .none, .kind = .module, .is_strict = true }};
            const semantic = ModuleSemanticData{
                .symbols = symbols,
                .scopes = &scopes,
                .scope_maps = &scope_maps,
                .exported_names = .empty,
                .symbol_ids = &.{},
                .unresolved_references = .empty,
            };
            const module_index = try graph.addModule(std.testing.io, "entry.ts");
            const module = graph.moduleAtMut(module_index) orelse return error.MissingGraphModule;
            module.source = "foo";
            module.semantic = semantic;
            var export_bindings = [_]ExportBinding{.{
                .exported_name = "default",
                .local_name = "foo",
                .local_span = local_span,
                .kind = .local,
                .symbol = export_ref,
            }};
            module.export_bindings = &export_bindings;

            var name_to_owners: Linker.NameToOwnersMap = .empty;
            defer {
                var owners_it = name_to_owners.valueIterator();
                while (owners_it.next()) |owners| owners.deinit(std.testing.allocator);
                name_to_owners.deinit(std.testing.allocator);
            }

            // The export spelling alone must not select the unrelated generated SID
            // through findSymbolIdx's synthetic-name fallback, with or without a map row.
            try std.testing.expectError(
                error.MissingDefaultExportCompatibilityOwnerSymbolId,
                linker.collectModuleNames(module, 0, &name_to_owners),
            );
            try std.testing.expect(name_to_owners.get("foo") == null);
            try std.testing.expect(linker.rename_table.count() == 0);
        }
    }
}

test "default-export owner rejects an escaped root-map name redirected to a same-named synthetic SID" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();

    const local_span = Span{ .start = 0, .end = 8 };
    var symbols: std.ArrayList(semantic_symbol.Symbol) = .empty;
    try symbols.append(arena_allocator, .{
        .name = Span.EMPTY,
        .scope_id = .none,
        .kind = .variable_var,
        .declaration_span = Span.EMPTY,
        .synthetic_kind = .standalone_generated_binding,
        .synthetic_name = "foo",
    });
    try symbols.append(arena_allocator, .{
        .name = local_span,
        .scope_id = @fromBackingInt(@as(u32, 0)),
        .kind = .function_decl,
        .declaration_span = local_span,
    });

    var root_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    try root_scope_map.put(arena_allocator, "foo", 0);
    var scope_maps = [_]std.StringHashMapUnmanaged(usize){root_scope_map};
    const scopes = [_]SemanticScope{.{ .parent = .none, .kind = .module, .is_strict = true }};
    const semantic = ModuleSemanticData{
        .symbols = symbols,
        .scopes = &scopes,
        .scope_maps = &scope_maps,
        .exported_names = .empty,
        .symbol_ids = &.{},
        .unresolved_references = .empty,
    };
    var module = Module.init(@fromBackingInt(@as(u32, 0)), "entry.ts");
    module.source = "f\\u006fo";
    module.ast = ast_mod.Ast.init(arena_allocator, module.source);
    module.semantic = semantic;
    var export_bindings = [_]ExportBinding{.{
        .exported_name = "default",
        .local_name = "f\\u006fo",
        .local_span = local_span,
        .kind = .local,
        .symbol = bundler_symbol.SymbolRef.makeSemantic(module.index, @as(u32, 1)),
    }};
    module.export_bindings = &export_bindings;

    var name_to_owners: Linker.NameToOwnersMap = .empty;
    defer {
        var owners_it = name_to_owners.valueIterator();
        while (owners_it.next()) |owners| owners.deinit(std.testing.allocator);
        name_to_owners.deinit(std.testing.allocator);
    }

    try std.testing.expectError(
        error.InvalidTopLevelOwnerSymbolIdentity,
        linker.collectModuleNames(&module, 0, &name_to_owners),
    );
    try std.testing.expect(name_to_owners.get("foo") == null);
    const export_id = bundler_symbol.SymbolID.make(module.index, @as(u32, 1));
    const decoy_id = bundler_symbol.SymbolID.make(module.index, @as(u32, 0));
    try std.testing.expect(linker.rename_table.get(export_id) == null);
    try std.testing.expect(linker.rename_table.get(decoy_id) == null);
}

test "default-export owner deduplicates equivalent root-map rows only for the exact export SID" {
    for ([_]usize{ 0, 1 }) |duplicate_target| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const arena_allocator = arena.allocator();

        var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
            .inputs = @import("../../tests/test_helpers.zig").inputs,
        });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var linker = Linker.init(std.testing.allocator, &graph, .esm);
        defer linker.deinit();

        const local_span = Span{ .start = 0, .end = 3 };
        var symbols: std.ArrayList(semantic_symbol.Symbol) = .empty;
        try symbols.append(arena_allocator, .{
            .name = local_span,
            .scope_id = @fromBackingInt(@as(u32, 0)),
            .kind = .function_decl,
            .declaration_span = local_span,
        });
        try symbols.append(arena_allocator, .{
            .name = Span.EMPTY,
            .scope_id = .none,
            .kind = .variable_var,
            .declaration_span = Span.EMPTY,
            .synthetic_kind = .standalone_generated_binding,
            .synthetic_name = "foo",
        });

        var root_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
        try root_scope_map.put(arena_allocator, "foo", 0);
        try root_scope_map.put(arena_allocator, "f\\u006fo", duplicate_target);
        var scope_maps = [_]std.StringHashMapUnmanaged(usize){root_scope_map};
        const scopes = [_]SemanticScope{.{ .parent = .none, .kind = .module, .is_strict = true }};
        const semantic = ModuleSemanticData{
            .symbols = symbols,
            .scopes = &scopes,
            .scope_maps = &scope_maps,
            .exported_names = .empty,
            .symbol_ids = &.{},
            .unresolved_references = .empty,
        };
        var module = Module.init(@fromBackingInt(@as(u32, 0)), "entry.ts");
        module.source = "foo";
        module.ast = ast_mod.Ast.init(arena_allocator, module.source);
        module.semantic = semantic;
        var export_bindings = [_]ExportBinding{.{
            .exported_name = "default",
            .local_name = "foo",
            .local_span = local_span,
            .kind = .local,
            .symbol = bundler_symbol.SymbolRef.makeSemantic(module.index, @as(u32, 0)),
        }};
        module.export_bindings = &export_bindings;

        var name_to_owners: Linker.NameToOwnersMap = .empty;
        defer {
            var owners_it = name_to_owners.valueIterator();
            while (owners_it.next()) |owners| owners.deinit(std.testing.allocator);
            name_to_owners.deinit(std.testing.allocator);
        }

        if (duplicate_target == 0) {
            try linker.collectModuleNames(&module, 0, &name_to_owners);
            var matching_owners: usize = 0;
            var exact_owner_found = false;
            var names_it = name_to_owners.iterator();
            while (names_it.next()) |entry| {
                if (!Scanner.identifierNamesEqual(entry.key_ptr.*, "foo")) continue;
                matching_owners += entry.value_ptr.items.len;
                for (entry.value_ptr.items) |owner| {
                    if (owner.symbol_id) |id| {
                        if (bundler_symbol.SymbolID.eql(
                            id,
                            bundler_symbol.SymbolID.make(module.index, @as(u32, 0)),
                        )) exact_owner_found = true;
                    }
                }
            }
            try std.testing.expectEqual(@as(usize, 1), matching_owners);
            try std.testing.expect(exact_owner_found);
        } else {
            try std.testing.expectError(
                error.InvalidTopLevelOwnerSymbolIdentity,
                linker.collectModuleNames(&module, 0, &name_to_owners),
            );
        }
        try std.testing.expect(linker.rename_table.count() == 0);
    }
}

test "canonical owner sink rejects missing identity and reserved cross-chunk markers stay nonsemantic" {
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();

    const spelling_only_owner: Linker.NameOwner = .{
        .module_index = 0,
        .exec_index = 0,
        .path = "entry.ts",
    };
    try std.testing.expectError(
        error.MissingCanonicalNameOwnerSymbolId,
        linker.putCanonicalNameForOwner(
            spelling_only_owner,
            try std.testing.allocator.dupe(u8, "entry$1"),
        ),
    );
    try std.testing.expect(linker.rename_table.count() == 0);

    var name_to_owners: Linker.NameToOwnersMap = .empty;
    defer {
        var owners_it = name_to_owners.valueIterator();
        while (owners_it.next()) |owners| owners.deinit(std.testing.allocator);
        name_to_owners.deinit(std.testing.allocator);
    }
    try linker.addNameOwner(&name_to_owners, "await", .{
        .module_index = std.math.maxInt(u32),
        .exec_index = 0,
        .path = "",
    });
    try linker.calculateRenames(&name_to_owners, true);
    try std.testing.expect(linker.rename_table.count() == 0);
}

/// CJS 모듈의 require_xxx 변수명을 캐시에서 가져오거나 새로 생성.
pub fn getOrCreateRequireVar(
    self: *const Linker,
    cache: *std.AutoHashMapUnmanaged(u32, []const u8),
    mod_idx: u32,
) ![]const u8 {
    if (cache.get(mod_idx)) |cached| return cached;
    const target_mod = self.getModule(mod_idx).?;
    const name = try target_mod.allocRequireName(self.allocator, &self.rename_table);
    try cache.put(self.allocator, mod_idx, name);
    return name;
}

test "materialized TLA default facade keeps its actual output owner and rejects foreign bindings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "entry.mjs", .data = "const _default='user';await 0;export default _default+'!';" });
    const path = try @import("../../tests/test_helpers.zig").absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    graph.transform_options_base.unsupported = @import("../../../transformer/compat.zig").fromESTarget(.es2016);
    graph.transform_options_base.tla_module_awaited = true;
    try graph.build(std.testing.io, &.{path});
    const index = graph.path_to_module.get(path).?;
    const module = graph.modules.at(@backingInt(index));
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    const binding = module.export_bindings[0];
    const raw = module.exportBindingSemanticIndex(binding).?;
    try std.testing.expectEqualStrings("_default2", materializedDefaultFacadeName(module, binding, raw).?);
    const semantic = &module.semantic.?;
    const original = semantic.symbols.items[raw];
    defer semantic.symbols.items[raw] = original;
    const user = semantic.scope_maps[0].get("_default").?;
    var wrong = binding;
    wrong.symbol = .{ .semantic = .{ .module = index, .symbol = @fromBackingInt(@intCast(user)) } };
    try std.testing.expect(materializedDefaultFacadeName(module, wrong, raw) == null);
    for (module.ast.?.nodes.items, 0..) |node, i| {
        if (node.tag != .binding_identifier or i >= semantic.symbol_ids.len or semantic.symbol_ids[i] != @as(?u32, @intCast(user))) continue;
        wrong = binding;
        wrong.local_symbol_node = @fromBackingInt(@intCast(i));
        try std.testing.expect(materializedDefaultFacadeName(module, wrong, raw) == null);
        break;
    }
    semantic.symbols.items[raw].scope_id = .none;
    try std.testing.expect(materializedDefaultFacadeName(module, binding, raw) == null);
    semantic.symbols.items[raw] = original;
    semantic.symbols.items[raw].decl_flags.is_default_export = false;
    try std.testing.expect(materializedDefaultFacadeName(module, binding, raw) == null);
    semantic.symbols.items[raw] = original;
    try std.testing.expectEqualStrings("_default2", materializedDefaultFacadeName(module, binding, raw).?);
}

test "callsite shadow resolver rejects a scope map redirected to another valid SID" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "provider.mjs", .data = "export const value=7;" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "entry.mjs", .data = "import*as value from './provider.mjs';import*as ns from './provider.mjs';console.log(Reflect.get(ns,'value'),value===ns);" });
    const entry = try @import("../../tests/test_helpers.zig").absPath(&tmp, "entry.mjs");
    defer a.free(entry);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{entry});
    try @import("../emission/runtime/self_namespace_ast.zig").lower(&graph, .{ .format = .esm, .scope_hoist = true, .minify_syntax = false });

    const importer = graph.moduleAtMut(ModuleIndex.fromUsize(0)).?;
    var callsite_binding: ?ImportBinding = null;
    for (importer.import_bindings) |binding| if (binding.callsite_target != null) {
        callsite_binding = binding;
        break;
    };
    const binding = callsite_binding orelse return error.MissingCallsiteBinding;
    var semantic = &importer.semantic.?;
    const value_shadow = semantic.scope_maps[0].get("value") orelse return error.MissingValueShadow;
    const wrong_shadow = semantic.scope_maps[0].get("ns") orelse return error.MissingNamespaceShadow;
    const value_sid: u32 = @intCast(value_shadow);
    const wrong_sid: u32 = @intCast(wrong_shadow);
    const local = @import("../symbol/binding_scanner.zig").resolveImportLocalSymbol(binding, .{
        .module_index = importer.index,
        .ast = &importer.ast.?,
        .symbol_ids = semantic.symbol_ids,
        .symbols = semantic.symbols.items,
    });
    const local_sid = local.semanticIndex() orelse return error.MissingCallsiteLocalSID;
    try std.testing.expect(value_shadow != wrong_shadow);
    try std.testing.expect(local_sid != wrong_shadow);
    try std.testing.expectEqual(@as(usize, 2), semantic.scopes.len);

    var linker = Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    @constCast(&semantic.scope_maps[0]).getPtr("value").?.* = wrong_shadow;
    var name_to_owners: Linker.NameToOwnersMap = .empty;
    defer name_to_owners.deinit(a);
    try std.testing.expect(value_sid != wrong_sid);
    try std.testing.expectError(
        error.InvalidCallsiteReference,
        linker.resolveCallsiteReadShadows(importer, binding, &name_to_owners),
    );
    try std.testing.expectEqual(@as(usize, 0), linker.rename_table.count());

    @constCast(&semantic.scope_maps[0]).getPtr("value").?.* = value_shadow;
    var missing_owner = binding;
    missing_owner.local_declaration_node = null;
    try std.testing.expectError(
        error.InvalidCallsiteBinding,
        linker.resolveCallsiteReadShadows(importer, missing_owner, &name_to_owners),
    );
    try std.testing.expectEqual(@as(usize, 0), linker.rename_table.count());

    var stale_cache = binding;
    stale_cache.local_symbol = bundler_symbol.SymbolRef.makeSemantic(importer.index, wrong_sid);
    try std.testing.expectError(
        error.InvalidCallsiteBinding,
        linker.resolveCallsiteReadShadows(importer, stale_cache, &name_to_owners),
    );
    try std.testing.expectEqual(@as(usize, 0), linker.rename_table.count());

    var missing_cache = binding;
    missing_cache.local_symbol = bundler_symbol.SymbolRef.invalid;
    try linker.resolveCallsiteReadShadows(importer, missing_cache, &name_to_owners);
    try std.testing.expect(!missing_cache.local_symbol.isValid());
    try std.testing.expect(linker.rename_table.get(bundler_symbol.SymbolID.make(importer.index, value_sid)) != null);

    try linker.resolveCallsiteReadShadows(importer, binding, &name_to_owners);
    try std.testing.expect(linker.rename_table.get(bundler_symbol.SymbolID.make(importer.index, value_sid)) != null);
    try std.testing.expect(linker.rename_table.get(bundler_symbol.SymbolID.make(importer.index, wrong_sid)) == null);
}

test "parallel namespace preparation keeps import anchors, member usage and source collisions" {
    const helpers = @import("../../tests/test_helpers.zig");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "provider.mjs", "export const value = 3;");
    try helpers.writeFile(tmp.dir, "barrel.mjs", "export * as ns from './provider.mjs'; export const ordinary = 2;");
    var entries: [64][]const u8 = undefined;
    var written: usize = 0;
    defer for (entries[0..written]) |entry| a.free(entry);
    for (&entries, 0..) |*path, i| {
        var buf: [32]u8 = undefined;
        const file = try std.fmt.bufPrint(&buf, "reader{d}.mjs", .{i});
        try helpers.writeFile(tmp.dir, file,
            \\import {ordinary, ns} from "./barrel.mjs";
            \\function read(provider_ns) { return provider_ns + ordinary + ns.value; }
            \\console.log(read(1));
        );
        path.* = try helpers.absPath(&tmp, file);
        written += 1;
    }

    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = helpers.inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    graph.max_threads = 2;
    try graph.build(std.testing.io, &entries);
    var linker = Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    try std.testing.expect(linker.moduleWorkerIo() == null);
    linker.populateImportSymbols();
    const reader = graph.findModuleByPath(entries[0]).?;
    const first = reader.import_bindings[0].local_symbol;
    const second = reader.import_bindings[1].local_symbol;
    try std.testing.expect(first.isValid() and second.isValid() and !first.eql(second));
    reader.import_bindings[0].local_symbol = second;
    reader.import_bindings[1].local_symbol = bundler_symbol.SymbolRef.invalid;
    linker.module_io = std.testing.io;
    try std.testing.expect(linker.moduleWorkerIo() != null);
    linker.populateImportSymbols();
    try std.testing.expect(first.eql(reader.import_bindings[0].local_symbol));
    try std.testing.expect(second.eql(reader.import_bindings[1].local_symbol));

    linker.populateNamespaceAccesses();
    for (entries) |entry| {
        const file = graph.findModuleByPath(entry).?;
        const properties = file.import_bindings[1].namespace_used_properties orelse return error.MissingProperties;
        try std.testing.expectEqual(@as(usize, 1), properties.len);
        try std.testing.expectEqualStrings("value", properties[0]);
    }
    const provider_path = try helpers.absPath(&tmp, "provider.mjs");
    defer a.free(provider_path);
    const provider = graph.findModuleByPath(provider_path).?;
    const Reservations = @import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations;
    var occupied = Reservations.init(a);
    defer occupied.deinit();
    linker.ns_occupied_names = &occupied;
    defer linker.ns_occupied_names = null;
    const name = try linker.ensureSharedNsVar(provider.index);
    try std.testing.expect(occupied.contains("provider_ns"));
    try std.testing.expect(!std.mem.eql(u8, name, "provider_ns"));
    try std.testing.expectEqualStrings(name, try linker.ensureSharedNsVar(provider.index));
    graph.max_threads = 1;
    try std.testing.expect(linker.moduleWorkerIo() == null);
}

test "linker provider pass keeps local, renamed and forwarded namespaces distinct" {
    const helpers = @import("../../tests/test_helpers.zig");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "provider.mjs", "export const value = 3;");
    try helpers.writeFile(tmp.dir, "plain.mjs", "import {value} from './provider.mjs'; export const obj = {value};");
    try helpers.writeFile(tmp.dir, "direct.mjs", "import * as original from './provider.mjs'; export { original as bag };");
    try helpers.writeFile(tmp.dir, "via.mjs", "export * from './direct.mjs';");
    try helpers.writeFile(tmp.dir, "entry.mjs",
        \\import {obj} from "./plain.mjs";
        \\import {bag as direct} from "./direct.mjs";
        \\import {bag as via} from "./via.mjs";
        \\console.log(obj.value, direct.value, via.value);
    );
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer a.free(entry);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = helpers.inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{entry});
    var linker = Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    linker.populateImportSymbols();
    const reader = graph.findModuleByPath(entry).?;
    const bindings = reader.import_bindings;
    try std.testing.expectEqual(3, bindings.len);
    for (bindings, 0..) |binding, i| {
        const source = graph.getModule(reader.import_records[binding.import_record_index].resolved).?;
        try std.testing.expectEqual(i != 0, Linker.mayExportNamespace(source));
        try std.testing.expectEqual(i != 0, linker.exportedNamespace(source.index, binding.imported_name) != null);
    }
    const direct = graph.getModule(reader.import_records[bindings[1].import_record_index].resolved).?;
    const exported = direct.findExportBinding("bag").?;
    const imported = &direct.import_bindings[0];
    const saved = imported.*;
    try std.testing.expect(Linker.sourceImportForExport(direct, exported.*, false) != null);
    try std.testing.expect(Linker.sourceImportForExport(direct, exported.*, true) == null);
    imported.local_name = "forged";
    try std.testing.expect(Linker.sourceImportForExport(direct, exported.*, false) == null);
    imported.* = saved;
    linker.populateNamespaceAccesses();
    try std.testing.expect(bindings[0].namespace_used_properties == null);
    for (bindings[1..]) |binding| {
        const properties = binding.namespace_used_properties orelse return error.MissingProperties;
        try std.testing.expectEqual(1, properties.len);
        try std.testing.expectEqualStrings("value", properties[0]);
    }
}

test "linker provider pass fingerprints only the winning import for a repeated span" {
    const helpers = @import("../../tests/test_helpers.zig");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "provider.mjs", "export const x = 3, y = 4;");
    try helpers.writeFile(tmp.dir, "entry.mjs", "import {x, y} from './provider.mjs'; console.log(x, y);");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer a.free(entry);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = helpers.inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{entry});
    const reader = graph.findModuleByPath(entry).?;
    const bindings = reader.import_bindings;
    try std.testing.expectEqual(2, bindings.len);
    const first_span = bindings[0].local_span;
    bindings[0].local_span = bindings[1].local_span;
    var linker = Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    try std.testing.expectEqual(1, linker.resolved_bindings.count());
    const resolved = linker.getResolvedBinding(reader.index.toU32(), bindings[1].local_span).?;
    try std.testing.expectEqualStrings("y", resolved.canonical.export_name);
    const paths = try a.alloc(u64, graph.moduleCount());
    defer a.free(paths);
    paths[resolved.canonical.module_index.toUsize()] = Linker.modulePathHash(graph.getModule(resolved.canonical.module_index).?.path);
    const expected = Linker.importTargetHash(types.spanKey(bindings[1].local_span), resolved.canonical, paths);
    try std.testing.expectEqual(expected, reader.import_targets);
    try linker.resolveImports();
    try std.testing.expectEqual(expected, reader.import_targets);

    // A new key during relink must coexist with the original dense range.
    bindings[0].local_span = first_span;
    try linker.resolveImports();
    const first = linker.getResolvedBinding(reader.index.toU32(), first_span).?;
    try std.testing.expectEqualStrings("x", first.canonical.export_name);
    const both = expected +% Linker.importTargetHash(types.spanKey(first_span), first.canonical, paths);
    try std.testing.expectEqual(both, reader.import_targets);
    try std.testing.expectEqual(2, linker.resolved_bindings.count());
    try linker.resolveImports();
    try std.testing.expectEqual(both, reader.import_targets);
    linker.resolved_bindings.clearRetainingCapacity();
    try std.testing.expect(linker.getResolvedBinding(reader.index.toU32(), first_span) == null);
    try std.testing.expect(linker.getResolvedBinding(reader.index.toU32(), bindings[1].local_span) == null);
    try linker.resolveImports();
    try std.testing.expectEqual(both, reader.import_targets);
    try std.testing.expectEqual(2, linker.resolved_bindings.rows.len);
    try std.testing.expectEqual(0, linker.resolved_bindings.other.count());
}

test "linker keeps equal spans distinct across short and wide import lists" {
    const helpers = @import("../../tests/test_helpers.zig");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "provider.mjs", "export const a=1,b=2,c=3,d=4,e=5,f=6,g=7,h=8,i=9;");
    try helpers.writeFile(tmp.dir, "left.mjs", "import {a,b} from './provider.mjs'; console.log(a,b);");
    try helpers.writeFile(tmp.dir, "right.mjs", "import {c,d} from './provider.mjs'; console.log(c,d);");
    try helpers.writeFile(tmp.dir, "wide.mjs", "import {e,f,g,h,i,a,b,c,d} from './provider.mjs'; console.log(e,f,g,h,i,a,b,c,d);");
    const left = try helpers.absPath(&tmp, "left.mjs");
    defer a.free(left);
    const right = try helpers.absPath(&tmp, "right.mjs");
    defer a.free(right);
    const wide = try helpers.absPath(&tmp, "wide.mjs");
    defer a.free(wide);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = helpers.inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{ left, wide, right });
    var linker = Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    try std.testing.expectEqual(4, linker.resolved_bindings.rows.len);
    try std.testing.expectEqual(9, linker.resolved_bindings.other.count());
    const span = graph.findModuleByPath(left).?.import_bindings[0].local_span;
    for ([_][]const u8{ left, wide, right }, [_][]const u8{ "a", "e", "c" }) |path, name| {
        const owner = graph.findModuleByPath(path).?;
        try std.testing.expectEqual(span, owner.import_bindings[0].local_span);
        const binding = linker.getResolvedBinding(owner.index.toU32(), span).?;
        try std.testing.expectEqualStrings(name, binding.canonical.export_name);
        const before = owner.import_targets;
        try linker.resolveImports();
        try std.testing.expectEqual(before, owner.import_targets);
    }
}

test "mangle input selects exactly one variable across alternating namespace and ordinary exports" {
    const helpers = @import("../../tests/test_helpers.zig");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "pair.mjs", "export const x = 1, y = 2;");
    try helpers.writeFile(tmp.dir, "one.mjs", "export const z = 3;");
    try helpers.writeFile(tmp.dir, "many.mjs",
        \\export * from "./cycle.mjs";
        \\export * from "./tail.mjs";
    );
    try helpers.writeFile(tmp.dir, "cycle.mjs",
        \\export * from "./many.mjs";
        \\export * from "./pair.mjs";
    );
    try helpers.writeFile(tmp.dir, "tail.mjs", "export const a = 5, b = 6;");
    try helpers.writeFile(tmp.dir, "middle.mjs",
        \\export * as pair from "./pair.mjs";
        \\export * as one from "./one.mjs";
        \\export * as many from "./many.mjs";
        \\export { x as renamed } from "./pair.mjs";
        \\export const local = 4;
    );
    try helpers.writeFile(tmp.dir, "entry.mjs",
        \\import {pair, one, many, local, renamed} from "./middle.mjs";
        \\console.log(pair, one, many, local, renamed);
    );
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer a.free(entry);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = helpers.inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{entry});
    var linker = Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    linker.populateImportSymbols();
    const reader = graph.findModuleByPath(entry).?;
    const mid = reader.import_records[reader.import_bindings[0].import_record_index].resolved;
    const Collector = @import("namespace_names.zig").Collector;
    var scratch: Collector = .{ .linker = &linker };
    defer scratch.deinit();
    for ([_][]const u8{ "local", "pair", "many", "renamed", "one", "missing", "many", "one", "pair", "local" }, 0..) |name, i| {
        const actual = try scratch.singleVariable(mid, name);
        var reference: Collector = .{ .linker = &linker };
        defer reference.deinit();
        try reference.export_(mid, name);
        try std.testing.expectEqual(reference.found.items.len == 1, actual != null);
        if (actual) |got| {
            const want = reference.found.items[0];
            try std.testing.expect(got.symbol.eql(want.symbol));
            try std.testing.expectEqual(want.owner, got.owner);
            try std.testing.expectEqualStrings(want.exported, got.exported);
        }
        if (i == 0) {
            try std.testing.expect(actual != null);
            try std.testing.expectEqual(0, scratch.found.capacity);
        }
        if (i == 1) try std.testing.expect(reference.found.items.len >= 2);
        if (std.mem.eql(u8, name, "many")) {
            try std.testing.expect(reference.found.items.len >= 4);
            try std.testing.expect(scratch.seen.count() < reference.seen.count());
        }
    }
}

test "mangle input keeps public and production reservations independent" {
    const a = std.testing.allocator;
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = @import("../../tests/test_helpers.zig").inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    const Check = struct {
        fn run(allocator: std.mem.Allocator, owner: *ModuleGraph) !void {
            var linker = Linker.init(allocator, owner, .esm);
            defer linker.deinit();
            try linker.reserved_globals.put(allocator, "e", {});
            const extra = &[_][]const u8{ "e", "t", "t", "Component$9999" };
            var input = try linker.collectUnifiedInput(null, extra);
            defer input.deinit();
            try linker.runUnifiedMangle(null, extra);
            try std.testing.expectEqual(3, input.reserved_names.len);
            try std.testing.expectEqual(input.reserved_names.len, linker.unified_result.?.phase_a.reserved_size);
            try std.testing.expectEqual(1, linker.reserved_globals.count());
            try std.testing.expect(linker.reserved_globals.contains("e"));
            std.mem.sort([]const u8, input.reserved_names, {}, types.stringLessThan);
            for (input.reserved_names, [_][]const u8{ "Component$9999", "e", "t" }) |got, expected|
                try std.testing.expectEqualStrings(expected, got);
        }
    };
    try std.testing.checkAllAllocationFailures(a, Check.run, .{&graph});
}

test "mangle input keeps independent symbol masks after ownership transfer" {
    const a = std.testing.allocator;
    const masks = try ModuleScopeMasks.init(a, 3);
    defer masks.deinit();
    for (masks.items, [_]usize{ 0, 65, 130 }) |*bits, n| bits.* = try .initEmpty(masks.arena.allocator(), n);
    masks.items[1].set(64);
    masks.items[2].set(129);
    var collected: UnifiedCollect = .{
        .allocator = a,
        .modules = &.{},
        .scopes = masks,
        .reserved_names = &.{},
        .top_level_candidates = &.{},
        .import_refs = .empty,
        .class_name_slices = &.{},
    };
    const retained = collected.takeScopes();
    collected.deinit();
    try std.testing.expectEqual(0, retained.items[0].capacity());
    try std.testing.expect(retained.items[1].isSet(64));
    try std.testing.expect(!retained.items[2].isSet(64));
    try std.testing.expect(retained.items[2].isSet(129));
}

test "mangle input packed names survive clearing either owner first" {
    const helpers = @import("../../tests/test_helpers.zig");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs",
        \\const firstLongName = 1, secondLongName = 2;
        \\console.log(firstLongName, secondLongName);
    );
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer a.free(entry);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = helpers.inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{entry});
    for ([_]bool{ true, false }) |clear_result| {
        var linker = Linker.init(a, &graph, .esm);
        defer linker.deinit();
        try linker.link();
        const before = linker.canonical_strings.items.len;
        try linker.computeMangling();
        try std.testing.expectEqual(before + 1, linker.canonical_strings.items.len);
        const result = &linker.unified_result.?;
        try std.testing.expect(result.renames.count() >= 2);
        var rows = result.renames.iterator();
        const row = rows.next().?;
        const key = row.key_ptr.*;
        const id = bundler_symbol.SymbolID.make(@fromBackingInt(key.module_index), key.symbol_id);
        const expected = try a.dupe(u8, row.value_ptr.*);
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, linker.rename_table.get(id).?);
        if (clear_result) {
            linker.clearMangling();
            try std.testing.expectEqualStrings(expected, linker.rename_table.get(id).?);
        } else {
            linker.clearCanonicalNames();
            try std.testing.expectEqualStrings(expected, result.renames.get(key).?);
        }
    }
}
