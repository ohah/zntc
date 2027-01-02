//! ZNTC Bundler — Emitter
//!
//! 모듈 그래프의 모듈들을 exec_index 순서로 변환+코드젠하여
//! 단일 파일 번들로 출력한다.
//!
//! 책임:
//!   - exec_index 순서 정렬
//!   - 각 모듈: Transformer → Codegen
//!   - 포맷별 래핑 (ESM/CJS/IIFE)
//!   - import/export 처리는 linker(별도 PR)에서 담당
//!
//! 설계:
//!   - Rollup 방식: emitter(finaliser)와 linker 분리 (유지보수 우선)
//!   - D058: exec_index 순서 = ESM 실행 순서

const std = @import("std");
const profile = @import("../../../profile.zig");
const types = @import("../types.zig");
const ModuleIndex = types.ModuleIndex;
const ModuleType = types.ModuleType;
const WrapKind = types.WrapKind;
const rt = @import("runtime/runtime_helpers.zig");

const chunk_mod = @import("../chunk/chunk.zig");
const ChunkGraph = chunk_mod.ChunkGraph;
const Chunk = chunk_mod.Chunk;
const ChunkIndex = types.ChunkIndex;
const Module = @import("../graph/module.zig").Module;
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const util = @import("../../../util/mod.zig");
const ast_mod = @import("../../../parser/ast.zig");
const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const Transformer = @import("../../../transformer/transformer.zig").Transformer;
const RuntimeHelpers = @import("../../../transformer/runtime_helper_bits.zig").RuntimeHelpers;
pub const ModuleScratch = @import("module_scratch.zig");
const CompiledModule = @import("../cache/compiled_module.zig").CompiledModule;
const cache_mod = @import("../cache/compiled_cache.zig");
const outer_scope = @import("outer_scopes.zig");
const OuterScopes = outer_scope.OuterScopes;
const passed_exports = @import("passed_exports.zig");
pub const CompiledOutputCache = cache_mod.CompiledOutputCache;
const Codegen = @import("../../../codegen/codegen.zig").Codegen;
const CodegenOptions = @import("../../../codegen/codegen.zig").CodegenOptions;
const cg_options = @import("../../../codegen/options.zig");
const SourceMap = @import("../../../codegen/sourcemap.zig");
const text_moves = @import("../../../codegen/text_moves.zig");

const rt_names = @import("../../../runtime_helper_names.zig");

const CjsWrapperParamNames = struct {
    exports: []const u8,
    module: []const u8,
};

pub fn cjsWrapperParamOutputName(
    module: *const Module,
    maybe_id: ?@import("../../../semantic/symbol.zig").SymbolId,
    source_name: []const u8,
    expected_kind: @import("../../../semantic/symbol.zig").SyntheticKind,
    fallback: []const u8,
    linker: ?*const Linker,
) ![]const u8 {
    const id = maybe_id orelse {
        if (module.semantic != null or module.ast != null) return error.MissingCjsWrapperParameterSymbol;
        return fallback;
    };
    const sem = module.semantic orelse return error.MissingSemantic;
    const raw: usize = @backingInt(id);
    if (raw >= sem.symbols.items.len) return error.InvalidCjsWrapperParameterSymbol;
    const symbol = sem.symbols.items[raw];
    if (symbol.synthetic_kind != null and symbol.synthetic_name.len == 0)
        return error.InvalidCjsWrapperParameterSymbol;

    // Parsed and AST-less CJS modules use the same virtual callback scope:
    // Program/body scope 0 is parented by the emitted function scope. Resolve
    // names only when the exact parameter identity is registered in that
    // scope map, so stale IDs cannot silently fall back to text.
    if (sem.scopes.len < 2 or sem.scope_maps.len != sem.scopes.len) {
        return error.MissingCjsWrapperParameterName;
    }
    const wrapper_scope_id = sem.scopes[0].parent;
    if (wrapper_scope_id.isNone() or wrapper_scope_id.toIndex() >= sem.scopes.len) return error.MissingCjsWrapperParameterName;
    const wrapper_scope_raw = wrapper_scope_id.toIndex();
    const wrapper_scope = sem.scopes[wrapper_scope_raw];
    if (wrapper_scope.kind != @import("../../../semantic/scope.zig").ScopeKind.function or
        !wrapper_scope.parent.isNone() or wrapper_scope.symbol_count != 2 or
        sem.scope_maps[wrapper_scope_raw].count() != 2 or sem.scope_maps[wrapper_scope_raw].get(source_name) != raw)
    {
        return error.MissingCjsWrapperParameterName;
    }
    if (symbol.scope_id != wrapper_scope_id) return error.MissingCjsWrapperParameterName;
    if (symbol.synthetic_kind) |kind| {
        if (kind != expected_kind or symbol.kind != .parameter or !symbol.decl_flags.is_parameter or
            symbol.origin_scope != wrapper_scope_id or !std.mem.eql(u8, symbol.synthetic_name, source_name))
        {
            return error.InvalidCjsWrapperParameterSymbol;
        }
    } else if (symbol.kind != .variable_var and !symbol.kind.isFunctionLike()) {
        return error.InvalidCjsWrapperParameterSymbol;
    }

    if (linker) |linked| {
        if (linked.rename_table.get(SymbolID.make(module.index, @as(u32, @intCast(raw))))) |name| return name;
    }
    // A parsed module with a virtual callback parameter must get its alias
    // from the linker. Falling back to the source spelling would recreate the
    // duplicate lexical declaration this identity exists to avoid.
    if (module.ast != null and symbol.synthetic_kind == expected_kind and
        (sem.scope_maps[0].get(source_name) orelse std.math.maxInt(usize)) != raw) return error.MissingCjsWrapperParameterName;
    if (symbol.synthetic_name.len > 0) return symbol.synthetic_name;
    return symbol.nameText(module.source);
}

test "CJS wrapper parameter codegen requires its exact output ScopeId" {
    const allocator = std.testing.allocator;
    const semantic_symbol = @import("../../../semantic/symbol.zig");
    const scope_mod = @import("../../../semantic/scope.zig");
    const wrapper_scope: scope_mod.ScopeId = @fromBackingInt(@intCast(1));
    var symbols: std.ArrayList(semantic_symbol.Symbol) = .empty;
    defer symbols.deinit(allocator);
    const exports_id = try semantic_symbol.extendSymbol(
        allocator,
        &symbols,
        .parameter,
        .cjs_wrapper_exports_parameter,
        "exports",
        .EMPTY,
    );
    const module_id = try semantic_symbol.extendSymbol(
        allocator,
        &symbols,
        .parameter,
        .cjs_wrapper_module_parameter,
        "module",
        .EMPTY,
    );
    for ([_]semantic_symbol.SymbolId{ exports_id, module_id }) |id| {
        const symbol = &symbols.items[@backingInt(id)];
        symbol.scope_id = wrapper_scope;
        symbol.origin_scope = wrapper_scope;
    }

    var scopes = [_]scope_mod.Scope{
        .{ .parent = wrapper_scope, .kind = .global, .is_strict = false },
        .{ .parent = .none, .kind = .function, .is_strict = false, .symbol_count = 2 },
    };
    var scope_maps = [_]std.StringHashMapUnmanaged(usize){ .empty, .empty };
    defer scope_maps[0].deinit(allocator);
    defer scope_maps[1].deinit(allocator);
    try scope_maps[1].put(allocator, "exports", @backingInt(exports_id));
    try scope_maps[1].put(allocator, "module", @backingInt(module_id));

    var module = Module.init(@fromBackingInt(@intCast(0)), "disabled.cjs");
    module.wrap_kind = .cjs;
    module.cjs_wrapper_exports_parameter_symbol = exports_id;
    module.cjs_wrapper_module_parameter_symbol = module_id;
    module.semantic = .{
        .symbols = symbols,
        .scopes = &scopes,
        .scope_maps = &scope_maps,
        .exported_names = .empty,
        .symbol_ids = &.{},
        .unresolved_references = .empty,
    };

    try std.testing.expectEqualStrings(
        "exports",
        try cjsWrapperParamOutputName(
            &module,
            exports_id,
            "exports",
            semantic_symbol.SyntheticKind.cjs_wrapper_exports_parameter,
            "exports",
            null,
        ),
    );
    try std.testing.expectEqualStrings(
        "module",
        try cjsWrapperParamOutputName(
            &module,
            module_id,
            "module",
            semantic_symbol.SyntheticKind.cjs_wrapper_module_parameter,
            "module",
            null,
        ),
    );

    module.semantic.?.symbols.items[@backingInt(exports_id)].scope_id = @fromBackingInt(@intCast(0));
    try std.testing.expectError(
        error.MissingCjsWrapperParameterName,
        cjsWrapperParamOutputName(
            &module,
            exports_id,
            "exports",
            semantic_symbol.SyntheticKind.cjs_wrapper_exports_parameter,
            "exports",
            null,
        ),
    );
}

/// ZNTC0002 TLA+non-ESM 경고 주석. comptime 고정 — 코드/메시지가 error_codes와 항상 일치.
const tla_warning_comment = "/* [" ++ error_codes.Code.tla_requires_esm_format.format() ++ "] " ++ error_codes.Code.tla_requires_esm_format.message() ++ ". */\n";
const error_codes = @import("../../../error_codes.zig");
const linker_mod = @import("../linking/linker.zig");
const Linker = linker_mod.Linker;
const LinkingMetadata = linker_mod.LinkingMetadata;
const RenameTable = @import("../symbol/symbol.zig").RenameTable;
const SymbolID = @import("../symbol/symbol.zig").SymbolID;
const Reachability = @import("../analysis/reachability.zig").Reachability;
const statement_shaker = @import("../tree_shaking/statement_shaker.zig");
const stmt_info_mod = @import("../analysis/stmt_info.zig");
const ExportBinding = @import("../symbol/binding_scanner.zig").ExportBinding;
const plugin_mod = @import("../../ports/plugin.zig");
const external_imports = @import("external_imports.zig");
const unused_exports = @import("unused_exports.zig");
const line_wrap = @import("line_wrap.zig");
const dead_store = @import("dead_store.zig");
const entry_exports = @import("entry_exports.zig");
const legal_comments = @import("legal_comments.zig");
const output_text = @import("../../../codegen/output_text.zig");
const format_wrapper = @import("format_wrapper.zig");
const emitter_runtime = @import("runtime_helpers.zig");
const emitter_tree_shake = @import("tree_shake.zig");
const purity = @import("../analysis/purity.zig");

/// One chunk's actual entry writer hands its ready value to the enclosing
/// structured import callbacks. Only that entry may publish this owned slice.
pub const DeferredAsyncEntryExports = struct {
    module_index: u32,
    cjs_value: bool = true,
    assign_cjs: bool = false,
    pm_protocol: bool = false,
    internal_module: bool = false,
    needs_ready_marker: bool = false,
    init_name: ?[]const u8 = null,
    namespace_name: ?[]const u8 = null,
    value: ?[]const u8 = null,
};

pub const EmitOptions = struct {
    metafile: ?*@import("metafile.zig").Report = null,
    synchronous_module_environment: ?struct {
        environment_name: []const u8,
        dependencies: []const ModuleIndex,
        prefix: []const u8,
    } = null,
    /// Borrowed from the actual typed provider after this output proves inclusion.
    entry_guard_runtime_name: ?[]const u8 = null,

    compiler_literal_overrides: ?*const std.AutoHashMapUnmanaged(u32, []const u8) = null,
    defer_async_entry_exports: ?*DeferredAsyncEntryExports = null,
    deferred_module_exports: ?[]DeferredAsyncEntryExports = null,
    native_module_publication: ?*const @import("runtime/native_module_publication.zig").Plan = null,
    /// Existing namespace storage initialized by this output instance before CJS requires.
    preinitialized_esm_namespace: ?@import("../symbol/symbol.zig").SymbolID = null,

    /// PR-3b-i (lazy compilation): non-null 이면 이 인덱스의 청크 *하나만* emit 한다
    /// (나머지는 skip). dev lazy 의 on-demand 단일청크 컴파일에 사용 — 첫 GET 시 해당
    /// lazy seed 청크만 emit. cross-chunk 컨텍스트(chunk_graph/linker)는 전체가 유지되어
    /// 이름/심볼 참조는 정확. 그 청크가 `is_lazy_seed`(미파싱→파싱됨)여도 force-emit 한다
    /// (정상 경로의 lazy skip 우회). 기본 null = 전 청크 emit(기존 동작).
    ///
    /// **제약**: 지정 청크가 *다른* 청크를 **content-hash 이름**으로 참조하면, 그 대상
    /// 청크가 outputs 에 없어 placeholder(`\x00ZH`)가 미치환 dangling 으로 남는다. lazy
    /// 청크는 entry/shared 를 **경로기반 reg_id**(content-hash 아님)로 참조하고 entry 는
    /// 이미 로드돼 있으므로 안전 — restrict 는 **lazy 청크 전용**으로만 쓸 것.
    /// (효율: 단일청크여도 reg_ids/cross-chunk 셋업을 전 청크에 수행 — PR-3b-iii on-demand
    /// 핫패스 최적화 대상.)
    restrict_to_chunk: ?usize = null,
    /// transformer pre-pass / emit 단계 transformer.init 양쪽에서 사용하는 옵션 base.
    /// bundler 가 init 시 1회 채움 — graph 와 emitter 가 동일한 매핑 사용 (drift 방지).
    /// per-module override (`react_refresh` / `plugins` / `jsx_transform` /
    /// `jsx_filename` / `emit_runtime_helper_imports` / `borrow_source_ast`) 만 추가.
    transform_options_base: @import("../../../transformer/transformer.zig").TransformOptions = .{},
    format: Format = .esm,
    minify_whitespace: bool = false,
    /// AST 레벨 최적화 (constant folding, DCE 등)
    minify_syntax: bool = false,
    decl_coalesce_disabled: bool = false,
    dead_toplevel_audit: ?*@import("../../../transformer/minify.zig").DeadToplevelAudit = null,
    /// Identifier mangle 활성화 (linker 가 주 mangle 을 담당하지만 private field mangle 은
    /// AST-level pass 가 별도로 수행 — 이 플래그로 게이트).
    minify_identifiers: bool = false,
    /// 소스맵 관련 옵션 묶음. 하위 필드: enable / debug_ids / function_map / lazy /
    /// source_root / sources_content. `SourceMapOptions` 정의는 `codegen/sourcemap.zig`.
    sourcemap: SourceMap.SourceMapOptions = .{},
    /// dev mode: 각 모듈을 __zntc_register() 팩토리로 래핑하고
    /// HMR 런타임을 주입한다. import.meta.hot API 지원.
    dev_mode: bool = false,
    /// code splitting emit 경로 여부. dev_mode 의 단일번들 init lowering
    /// (`__zntc_modules[dev_id]`)을 splitting 시 비활성화하기 위함(issue #4038).
    code_splitting: bool = false,
    /// dev mode에서 모듈 ID 생성 시 기준 경로 (상대 경로 계산용).
    /// null이면 절대 경로를 그대로 사용.
    root_dir: ?[]const u8 = null,
    /// React Fast Refresh 활성화. $RefreshReg$/$RefreshSig$ 주입.
    react_refresh: bool = false,
    /// RN: react-refresh/runtime 모듈의 dev_id (= __zntc_modules 레지스트리 키).
    /// HMR 런타임의 __zntc_resolveRefresh()가 전역 require 대신 이 키로 번들 모듈에서
    /// runtime을 꺼내 setUpReactRefresh와 동일 인스턴스를 공유한다. null이면 미주입(브라우저).
    react_refresh_runtime_dev_id: ?[]const u8 = null,
    /// Reanimated worklet 네이티브 변환.
    worklet_transform: bool = false,
    /// worklet의 `__pluginVersion` 값. null이면 ZNTC 기본 상수.
    worklet_plugin_version: ?[]const u8 = null,
    /// dev mode에서 per-module codes 수집 여부.
    /// false면 output만 생성하고 module_dev_codes를 건너뛴다 (초기 빌드용, 메모리 절감).
    /// true면 HMR 업데이트용 module_dev_codes를 수집한다 (rebuild용).
    collect_module_codes: bool = false,
    /// dev_mode + collect_module_codes incremental rebuild 시, 풀 bundle output (`output`)
    /// concat 과 sourcemap finalize 를 skip 한다. RN HMR client 는 `module_dev_codes`
    /// 만 사용하므로 풀 bundle 은 매 rebuild 마다 갱신될 필요 없다 — 첫 빌드에서만
    /// 필요하고, 이후 rebuild 의 outfile 갱신은 caller (예: dev server) 가 in-memory
    /// 로 모듈 단위로 처리. 비활성 시 (default) 기존 동작 유지.
    skip_bundle_output: bool = false,
    /// define 글로벌 치환 (--define:KEY=VALUE)
    define: []const @import("../../../transformer/transformer.zig").DefineEntry = &.{},
    /// legacy decorator 변환
    experimental_decorators: bool = false,
    /// emitDecoratorMetadata: __metadata 주입
    emit_decorator_metadata: bool = false,
    /// useDefineForClassFields=false
    use_define_for_class_fields: bool = true,
    /// verbatimModuleSyntax=true: unused value import 를 elide 하지 않음.
    verbatim_module_syntax: bool = false,
    /// Unsupported features bitmask (ES/엔진 타겟에서 변환됨)
    unsupported: @import("../../../transformer/transformer.zig").TransformOptions.compat.UnsupportedFeatures = .{},
    /// 타겟 플랫폼. import.meta polyfill 방식을 결정한다.
    platform: @import("../../../codegen/codegen.zig").Platform = .browser,
    /// 에셋/청크 URL prefix (동적 import 경로에 적용)
    public_path: []const u8 = "",
    /// 번들 출력 앞에 삽입할 텍스트
    banner_js: ?[]const u8 = null,
    /// 번들 출력 뒤에 삽입할 텍스트
    footer_js: ?[]const u8 = null,
    /// 포맷 wrapper 내부 코드 앞에 삽입할 텍스트
    intro_js: ?[]const u8 = null,
    /// 포맷 wrapper 내부 코드 뒤에 삽입할 텍스트
    outro_js: ?[]const u8 = null,
    /// IIFE 포맷에서 export를 바인딩할 글로벌 변수명
    global_name: ?[]const u8 = null,
    /// IIFE external → 전역 식별자 매핑 (rollup `output.globals` 호환, #1824).
    /// 예: `{ specifier="react", global_name="React" }` →
    /// `var Lib = (function(react){...})(React);`. 비어있으면 IIFE 는 external 없이 emit.
    globals: []const types.GlobalEntry = &.{},
    /// 출력 파일 확장자 오버라이드 (.mjs, .cjs 등)
    out_extension_js: ?[]const u8 = null,
    /// 청크 인덱스 → 해당 청크의 CSS 경로(outdir 기준). ESM 이 아닌 출력에서 non-null 인
    /// 청크는 자기 CSS 를 `<link>` 로 주입하는 prologue 를 emit 한다.
    /// content-hash 계산 전에 주입되어 JS 청크 해시 무결성을 유지한다.
    chunk_css_hrefs: ?[]const ?[]const u8 = null,
    /// 청크 인덱스 → 그 청크를 실행하는 데 필요한 모든 시트(`css_emitter.planChunkSheets`). ESM 출력은
    /// 이것으로 `import()` 와 진입점이 불러올 시트를 정한다.
    chunk_css_sheets: ?[]const []const []const u8 = null,
    /// 진입점이 정적으로 쓰는 시트를 HTML 이 건다(`zntc build`). 진입 파일이 스스로 불러오지 않아도 된다.
    page_links_css: bool = false,
    /// 이름이 정해진 뒤 진입 파일에 붙는 코드(federation container)를 정하는 옵션의 해시. 이름의
    /// 해시에 들어간다.
    entry_name_salt: ?u64 = null,
    /// 출력 파일명 (소스맵 참조용, 예: "out.js")
    output_filename: []const u8 = "bundle.js",
    /// UTF-8 문자를 이스케이프하지 않고 그대로 출력
    charset_utf8: bool = false,
    /// --ascii-only, --quotes. Applied to the text of a finished file, except its
    /// banner, footer and licence comments (`applyTextOptions`).
    ascii_only: bool = false,
    quotes: @import("../../../codegen/options.zig").QuoteStyle = .double,
    /// 엔트리 청크 파일명 패턴 (예: "[dir]/[name]", "[name]-[hash]").
    /// PR B-4b sub-2: default 가 `[name]` 에서 `[dir]/[name]` 로 변경 (bundler.zig
    /// 와 동기). 청크 path collision 자동 회피 (esbuild parity).
    entry_names: []const u8 = "[dir]/[name]",
    /// 공통 청크 파일명 패턴 (예: "[name]-[hash]", "chunks/[name]-[hash]")
    chunk_names: []const u8 = "[name]-[hash]",
    /// 에셋 파일명 패턴 (예: "[name]-[hash]", "assets/[name]-[hash]")
    asset_names: []const u8 = "[name]-[hash]",
    /// legal comments 처리 모드
    legal_comments: types.LegalComments = .default,
    /// --line-limit: 출력 줄 길이 제한 (0=무제한)
    line_limit: u32 = 0,
    /// --keep-names: minify 시 함수/클래스 .name 프로퍼티 보존
    keep_names: bool = false,
    /// --drop-labels: 특정 라벨의 labeled statement 제거
    drop_labels: []const []const u8 = &.{},
    /// --pure:CALLEE 목록. transformed AST의 call/new에 기존 pure flag를 부여한다.
    pure: []const []const u8 = &.{},
    /// CJS / UMD entry export 출력 형식 (#2159). ESM 에서는 무시.
    output_exports: @import("../types.zig").OutputExports = .auto,
    /// JSX 런타임 모드
    jsx_runtime: @import("../../../codegen/codegen.zig").JsxRuntime = .classic,
    /// classic 모드 JSX factory
    jsx_factory: []const u8 = "React.createElement",
    /// classic 모드 Fragment factory
    jsx_fragment: []const u8 = "React.Fragment",
    /// automatic 모드 import source
    jsx_import_source: []const u8 = "react",
    /// 플러그인 배열. bundler에서 전파.
    plugins: []const plugin_mod.Plugin = &.{},
    /// Takes what a plugin said when its `renderChunk` failed.
    hook_ctx: ?*plugin_mod.HookContext = null,
    /// 번들 시작 시 즉시 실행 폴리필. 각 항목은 { .name, .content }.
    /// IIFE로 감싸서 런타임 헬퍼 앞에 인라인. 파일 I/O는 bundler에서 완료.
    polyfills: []const PolyfillEntry = &.{},
    /// 엔트리 모듈 직전에 실행할 모듈 경로 (--run-before-main).
    /// 해당 모듈의 require_xxx() / init_xxx() 호출을 엔트리 코드 앞에 삽입.
    run_before_main: []const []const u8 = &.{},
    /// Object.defineProperty에 configurable: true 추가 (RN/Hermes 호환).
    configurable_exports: bool = false,
    /// strict execution order: __esm factory 밖으로 함수를 호이스팅하지 않음.
    /// Rolldown의 strictExecutionOrder와 동일. Babel worklet 플러그인 등이
    /// function declaration을 var assignment(factory 패턴)로 변환하면
    /// 호이스팅이 깨지므로, 모든 코드를 factory 안에 유지하여 init 순서 보장.
    /// React Native 빌드에서 기본 활성화 권장.
    strict_execution_order: bool = false,
    /// Metro `guardedLoadModule` 호환: entry trigger (`init_X()` 또는
    /// `require_X()`) 호출을 try/catch + `ErrorUtils.reportFatalError(e)` 로 wrap.
    /// module factory 가 throw 해도 부팅이 막히지 않고 RN 표준 LogBox 에 fatal 로
    /// 표시. Metro 의 `guardedLoadModule` (top-level `__r` wrapper) 와 동등 mechanism.
    /// `ErrorUtils` 미정의 환경 (test / browser) 에선 throw 그대로 re-throw.
    /// 발견 계기: iOS 26.4 Hermes 가 `Location` 등 spec global 을 immutable
    /// descriptor (`configurable: false`) 로 미리 등록 + expo-metro-runtime 가
    /// 가드 없이 `defineProperty` 호출 → throw → 부팅 실패. mechanism 은 OS/엔진
    /// 무관이라 모든 module factory throw 케이스 커버. RN 플랫폼 default 활성 권장.
    entry_error_guard: bool = false,
    /// The code around the modules is strict already.
    strict_scope: bool = false,
    /// Prologue 에 `console.error` setter intercept 주입 — 각 RegExp source string 이
    /// match 하는 console.error 호출을 silent swallow. 비어있으면 intercept 자체 emit X.
    /// `entry_error_guard` 와 직교 — consumer 가 환경 (e.g. expo) 감지 후 패턴 주입.
    /// vanilla RN CLI 빌드는 비어있어 dead code 0.
    silent_console_error_patterns: []const []const u8 = &.{},
    /// IIFE splitting(P3-B PR3): entry 모듈이 self-register factory 안에서
    /// emit 됨 → emitWrappedEntryExports 의 `return {...}` 는 레지스트리가
    /// 버리므로 억제. export 노출은 청크-레벨 factory-bound `exports.x=`
    /// (chunks.zig xchunk_exports). emitChunks 가 emitModule 호출 시 set.
    iife_split_factory: bool = false,
    /// preserve-modules: 모듈 1개 = 출력 파일 1개
    preserve_modules: bool = false,
    /// preserve-modules-root: 출력 디렉토리 구조의 기준 경로
    preserve_modules_root: ?[]const u8 = null,
    /// The chunk writer owns the actual path of this single native ESM file.
    /// A self import can materialize a local alias for its implicit default
    /// binding without replacing the engine's instantiation-time declaration.
    native_self_default_import: ?struct {
        owner: *const Module,
        quoted_specifier: []const u8,
        emitted: ?*bool = null,
    } = null,

    /// Compiled output cache (HMR/watch 전용, in-memory).
    /// 주입되면 변경 안 된 모듈의 emit 을 스킵하고 cache 의 결과를 재사용.
    /// null 이거나 모듈의 `mtime == 0` 이면 cache 비활성 — 항상 emit.
    compiled_cache: ?*CompiledOutputCache = null,

    /// Selected by the classic browser output before module printers run.
    browser_worker_base: ?[]const u8 = null,
    /// `new Worker(new URL("./worker.ts", import.meta.url))` 를 위한 per-module
    /// specifier→worker chunk filename 매핑. outer key = 모듈 절대 경로,
    /// inner key = import_record specifier, value = emit 된 worker chunk filename.
    /// codegen 의 `worker_map` 으로 분배되어 emitNew 가 매칭되면 직접 emit.
    /// null/empty 면 fast-exit — worker 가 없는 빌드에서 추가 비용 0.
    worker_map_per_module: ?*const std.StringHashMapUnmanaged(std.StringHashMapUnmanaged([]const u8)) = null,
    /// lazy compilation(dev_split) 여부. dev_split(dev_mode+code_splitting+lazy)은 PR-2(#4088)
    /// 글로벌 `__zntc_modules` 레지스트리 substrate 가 있어 splitting 이어도 dev lowering 으로
    /// 크로스청크 해석이 가능하다([[useDevModuleRegistry]]). bundler 가 dev_split 경로에서 채움.
    /// (구조체 *끝*에 둬 기존 필드 offset 불변 → 일부 emit 경로의 layout 민감성 회피.)
    lazy_compilation: bool = false,
    /// Changes the finished single bundle. Chunks get theirs through `emitChunksWithHost`.
    host: ?HostTransform = null,

    pub const PolyfillEntry = struct {
        name: []const u8,
        content: []const u8,
        /// 원본 폴리필 파일 경로. 소스맵 sources 등록용. null이면 sources에 등록하지 않는다.
        path: ?[]const u8 = null,
    };

    pub const Format = types.Format;

    /// Every source body, including statements in an ESM wrapper, uses the
    /// worker filenames selected for its own importing module.
    pub fn workerMapFor(self: *const EmitOptions, path: []const u8) ?*const std.StringHashMapUnmanaged([]const u8) {
        const maps = self.worker_map_per_module orelse return null;
        return maps.getPtr(path);
    }

    pub fn asciiOnly(self: *const EmitOptions) bool {
        return self.ascii_only and !self.charset_utf8 and !self.dev_mode;
    }

    /// Only the source tells which quotes to preserve. Single ones come at the end,
    /// after all steps that look for a quoted text in the output.
    pub fn codegenQuotes(self: *const EmitOptions) @import("../../../codegen/options.zig").QuoteStyle {
        return if (self.quotes == .preserve) .preserve else .double;
    }

    /// dev 모듈 레지스트리(`__zntc_modules[dev_id].fn()`)로 모듈 *init* 참조를 lowering 할지.
    /// `Linker.useDevModuleRegistry()` 와 동치 — 단일번들 dev + dev_split 에서 true. esm_wrap 의
    /// init-call lowering(.esm init / RN lazy re-export init)이 사용 — 이들은 *기존*에 단일번들
    /// dev 에서도 registry 였으므로(HMR re-init), useDevModuleRegistry 로 단일번들 dev 보존.
    pub fn guardFunctionName(self: *const EmitOptions) []const u8 {
        return self.entry_guard_runtime_name orelse rt.guardFunctionName(self.minify_whitespace, self.code_splitting);
    }

    pub fn useDevModuleRegistry(self: *const EmitOptions) bool {
        return self.dev_mode and (!self.code_splitting or self.lazy_compilation);
    }

    /// Whether the output is an ES module, the only place where `import.meta` exists. React Native
    /// runs its bundles as scripts, and the update of a module is evaluated on its own.
    pub fn hasImportMeta(self: *const EmitOptions) bool {
        return self.format == .esm and self.platform != .react_native and !self.collect_module_codes;
    }

    /// dev_split(dev+splitting+lazy) 전용 — 크로스청크 substrate 가 있는 경로. 단일번들 dev 가
    /// 이름(`exports_X`)으로 읽는 네임스페이스 객체를 여기서는 registry 로 크로스청크 해석한다.
    pub fn isDevSplit(self: *const EmitOptions) bool {
        return self.dev_mode and self.code_splitting and self.lazy_compilation;
    }
};

pub const OutputFile = @import("output_file.zig").OutputFile;

/// 번들 출력 결과. output + 소스맵.
pub const EmitResult = struct {
    /// HMR omitted the module bodies. Remaining runtime bytes are not a bundle.
    module_delta: bool = false,
    /// 번들 코드. allocator 소유.
    output: []const u8,
    /// Eager 소스맵 JSON (V3). null 이면 소스맵 미생성 혹은 lazy 경로. allocator 소유.
    sourcemap: ?[]const u8 = null,
    /// Lazy 번들 sourcemap builder (Issue #1727 Phase B).
    /// `EmitOptions.lazy_sourcemap = true` 일 때 JSON 을 emit 단계에서 생성하지 않고 builder 를
    /// 이관하여 NAPI getter (`getBundleSourceMap`) 호출 시점에 generateJSON 을 수행한다.
    /// `sourcemap` 과 상호 배타. allocator 소유 — deinit 시 builder.deinit() + destroy.
    sourcemap_builder: ?*SourceMap.SourceMapBuilder = null,
    /// dev mode per-module codes (HMR용). null이면 미수집. allocator 소유.
    module_codes: ?[]const types.ModuleDevCode = null,
    /// `OutputFile.legal_text` of the bundle. Owned by the allocator.
    legal_text: ?[]const u8 = null,

    pub fn deinit(self: *const EmitResult, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
        if (self.sourcemap) |sm| allocator.free(sm);
        if (self.sourcemap_builder) |sm| {
            sm.deinit();
            allocator.destroy(sm);
        }
        if (self.module_codes) |codes| types.ModuleDevCode.freeAll(codes, allocator);
        if (self.legal_text) |text| allocator.free(text);
    }
};

/// 모듈 그래프를 단일 번들로 출력한다.
pub fn emit(
    io: std.Io,
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    options: *const EmitOptions,
    linker: ?*const Linker,
) !EmitResult {
    return emitWithTreeShaking(io, allocator, graph, options, linker, null);
}

/// CSS `url()` 로만 참조된 asset 모듈인가 (#4466).
///
/// `.css_url` import record 는 dependency 엣지를 만들지 않으므로(resolve_imports
/// 의 recordResolvedDep 참고), CSS 에서만 참조된 asset 은 `importers` 가 비어
/// 있다 — JS 쪽 누구도 이 모듈을 require 하지 않는다는 뜻이다.
///
/// 이런 모듈을 JS 출력에 넣으면 아무도 호출하지 않는 `var require_codicon =
/// __commonJS({...})` 죽은 래퍼가 되고, inline-limit 으로 data URL 이 된 자산은
/// base64 전체가 CSS 와 JS 양쪽에 **중복**된다. 자산 파일 자체는 bundler.zig 의
/// asset 수집(= `asset_data` 를 가진 모든 모듈)이 따로 방출하므로, 여기서 빼도
/// dist 에는 정상적으로 나온다.
///
/// 청크 경로(chunk.zig)는 도달성 BitSet 이 비면 이미 skip 하므로 영향 없다 —
/// 이 가드는 non-splitting 단일 번들과 dev per-module emit 경로용이다.
/// ESM output is module code and therefore strict, so a sloppy module's `with`
/// statement fails when the bundle is loaded as a module (esbuild rejects an
/// explicit `--format=esm`). A bundle without import/export may still run as a
/// classic script, and esm is the default format, so this warns (#5455).
fn reportWithInEsmOutput(linker: *const Linker, modules: []const *const Module) !void {
    for (modules) |m| {
        const sem = m.semantic orelse continue;
        if (sem.scopes.len == 0 or !sem.scopes[0].subtree_has_with) continue;
        const linker_mut = @constCast(linker);
        linker_mut.diagnostics_mutex.lock();
        defer linker_mut.diagnostics_mutex.unlock();
        try linker_mut.fatal_diagnostics.append(linker.allocator, .{
            .code = .with_in_esm_output,
            .severity = .warning,
            .message = try linker.allocator.dupe(u8, "With statements cannot be used with the \"esm\" output format due to strict mode; loading this bundle as an ES module fails"),
            .file_path = m.path,
            .span = @import("../../../lexer/token.zig").Span.EMPTY,
            .step = .emit,
        });
    }
}

fn addEvalWarning(linker: *const Linker, m: *const Module, comptime format: []const u8, args: anytype) !void {
    const linker_mut = @constCast(linker);
    linker_mut.diagnostics_mutex.lock();
    defer linker_mut.diagnostics_mutex.unlock();
    try linker_mut.fatal_diagnostics.append(linker.allocator, .{
        .code = .eval_reads_renamed_binding,
        .severity = .warning,
        .message = try std.fmt.allocPrint(linker.allocator, format, args),
        .file_path = m.path,
        .span = @import("../../../lexer/token.zig").Span.EMPTY,
        .step = .emit,
    });
}

/// An import has no variable of its own in a bundle: its uses name the other
/// module's variable, and without uses that variable is dropped. Warn only if the
/// code given to `eval` mentions the import.
fn reportEvalReadingImport(linker: *const Linker, m: *const Module) !void {
    const sem = &m.semantic.?;
    var memory = std.heap.ArenaAllocator.init(linker.allocator);
    defer memory.deinit();
    const EvalSource = struct {
        allocator: std.mem.Allocator,
        ast: *const @import("../../../parser/ast.zig").Ast,
        scopes: []const @import("../../../semantic/scope.zig").Scope,
        semantic_editor: ?@import("../../../semantic/editor.zig").SemanticEditor = null,
    };
    var source: EvalSource = .{ .allocator = memory.allocator(), .ast = &(m.ast orelse return), .scopes = sem.scopes };
    var mentioned: std.StringHashMapUnmanaged(void) = .empty;
    try @import("../../../transformer/es_helpers.zig").collectEvalCodeNames(&source, &mentioned, memory.allocator());
    for (m.import_bindings) |binding| {
        if (binding.is_helper or !mentioned.contains(binding.local_name) or
            binding.import_record_index >= m.import_records.len or m.import_records[binding.import_record_index].resolved.isNone()) continue;
        return addEvalWarning(linker, m, "Direct eval in this module may not find the import \"{s}\": a bundle gives an import no variable of its own", .{binding.local_name});
    }
}

/// Direct `eval` looks names up while the bundle runs. Two modules that share a
/// top-level name cannot both keep it, and the renamed one then reads the other's.
fn reportEvalReadingRenamedBinding(linker: *const Linker, modules: []const *const Module) !void {
    for (modules) |m| {
        const sem = m.semantic orelse continue;
        if (sem.scopes.len == 0 or sem.scope_maps.len == 0 or !sem.scopes[0].subtree_has_direct_eval) continue;
        try reportEvalReadingImport(linker, m);
        var names = sem.scope_maps[0].iterator();
        while (names.next()) |entry| {
            const symbol: u32 = @intCast(entry.value_ptr.*);
            if (symbol >= sem.symbols.items.len or sem.symbols.items[symbol].synthetic_kind != null or
                sem.symbols.items[symbol].kind == .import_binding) continue;
            const output_name = linker.getCanonicalByRef(.makeSemantic(m.index, symbol)) orelse continue;
            if (std.mem.eql(u8, output_name, entry.key_ptr.*)) continue;
            try addEvalWarning(linker, m, "Direct eval in this module cannot read its own \"{s}\": another module declares the same name, so the bundle calls this one \"{s}\"", .{ entry.key_ptr.*, output_name });
            break;
        }
    }
}

/// Applies `--ascii-only` and `--quotes=single` to `output` from `start` on. The result
/// lives in `arena` and moves the mappings of the whole file.
pub fn applyTextOptions(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    options: *const EmitOptions,
    output: *std.ArrayList(u8),
    start: usize,
) !?output_text.Result {
    if (options.dev_mode) return null;
    const result = output_text.rewrite(arena, output.items, start, .{
        .ascii_only = options.asciiOnly(),
        .single_quotes = options.quotes == .single,
        .brace_escapes = !options.unsupported.unicode_brace_escape,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnreadableOutput => {
            graph.runtime.diagnostics.emit(.raw, "[zntc] warning: --ascii-only and --quotes were not applied, because the output is not valid JavaScript.\n", .{});
            return null;
        },
    } orelse return null;
    output.shrinkRetainingCapacity(start);
    try output.appendSlice(allocator, result.text);
    return result;
}

/// The `#!` line of `text` without its line break, and what follows it.
fn splitHashbang(text: []const u8) ?struct { line: []const u8, rest: []const u8 } {
    if (!std.mem.startsWith(u8, text, "#!")) return null;
    var end = text.len;
    var rest = text.len;
    for ([_][]const u8{ "\n", "\r", "\xe2\x80\xa8", "\xe2\x80\xa9" }) |terminator| {
        if (std.mem.indexOf(u8, text, terminator)) |at| if (at < end) {
            end = at;
            rest = at + terminator.len;
        };
    }
    if (std.mem.startsWith(u8, text[end..], "\r\n")) rest += 1;
    return .{ .line = text[0..end], .rest = text[rest..] };
}

/// Writes the first line of an output file that starts with `#!`. A `#!` in
/// the banner replaces that of the entry, and is taken out of the banner.
pub fn appendHashbang(output: *std.ArrayList(u8), allocator: std.mem.Allocator, entry: ?*const Module, banner: *?[]const u8) !void {
    var line: ?[]const u8 = null;
    if (entry) |module| {
        if (module.module_type.isJavaScriptLike()) {
            if (splitHashbang(module.source)) |own| line = own.line;
        }
    }
    if (banner.*) |text| if (splitHashbang(text)) |own| {
        line = own.line;
        banner.* = if (own.rest.len > 0) own.rest else null;
    };
    try output.appendSlice(allocator, line orelse return);
    try output.append(allocator, '\n');
}

fn isCssOnlyAsset(m: *const Module) bool {
    if (!m.loader.isAsset()) return false;
    if (m.is_entry_point) return false;
    return m.importers.items.len == 0 and m.dynamic_importers.items.len == 0;
}

const PolyfillRange = struct {
    content_start_line: u32,
    content_line_count: u32,
    entry: *const EmitOptions.PolyfillEntry,
};

pub fn appendPolyfills(output: *std.ArrayList(u8), allocator: std.mem.Allocator, options: *const EmitOptions, ranges: ?*std.ArrayList(PolyfillRange)) !void {
    // output에 누적 추가된 줄 수를 인라인 추적 (전체 버퍼 재스캔 방지).
    var output_line: u32 = @intCast(std.mem.count(u8, output.items, "\n"));

    for (options.polyfills) |*poly| {
        if (!options.minify_whitespace) {
            try output.appendSlice(allocator, "//#region polyfill: ");
            try output.appendSlice(allocator, poly.name);
            try output.append(allocator, '\n');
            output_line += 1;
        }
        try output.appendSlice(allocator, "(function(){");
        if (!options.minify_whitespace) {
            try output.append(allocator, '\n');
            output_line += 1;
        }

        const content_start = output_line;
        try output.appendSlice(allocator, poly.content);
        output_line += @intCast(std.mem.count(u8, poly.content, "\n"));
        if (!options.minify_whitespace) {
            try output.append(allocator, '\n');
            output_line += 1;
        }

        if (ranges != null and options.sourcemap.enable and poly.path != null) {
            try ranges.?.append(allocator, .{
                .content_start_line = content_start,
                .content_line_count = output_line - content_start,
                .entry = poly,
            });
        }

        try output.appendSlice(allocator, "})();\n");
        output_line += 1;
        if (!options.minify_whitespace) {
            try output.appendSlice(allocator, "//#endregion\n");
            output_line += 1;
        }
    }
}

/// tree-shaking 적용된 번들 출력. shaker가 null이면 모든 모듈 포함 (기존 동작).
/// 0.16: 병렬 module emit 이 std.Thread.Pool → std.Io.Group 으로 옮겨져 io 필요.
pub fn emitWithTreeShaking(
    io: std.Io,
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    incoming_options: *const EmitOptions,
    linker: ?*const Linker,
    shaker: ?*const Reachability,
) !EmitResult {
    if (shaker) |view| try view.validateOwner(graph);
    if (linker) |l| if (l.graph != graph) return error.InvalidChunkGraphOwner;
    var selected_options = incoming_options.*;
    selected_options.entry_guard_runtime_name = null;
    const options = &selected_options;
    var holder_reservations = @import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations.init(allocator);
    defer holder_reservations.deinit();

    // ESM interop helper identities are shared by each module's injected
    // metadata and runtime preamble. Resolve them before the parallel emit
    // workers start so no worker lazily mutates the graph or linker caches.
    if (linker) |l| {
        try l.prepareEsmInteropRuntimeNamesForEmit();
        try @constCast(l).prepareHmrRuntimeInternalNames();
    }

    // 1. JS/JSON 모듈 필터 + exec_index 순으로 정렬
    var sorted: std.ArrayList(*const Module) = .empty;
    defer sorted.deinit(allocator);

    for (0..graph.moduleCount()) |i| {
        const m = graph.getModule(ModuleIndex.fromUsize(i)) orelse continue;
        if (graph.interop_ast_provider) |provider| if (provider.module_index == m.index) continue;
        if (graph.dynamic_import_ast_provider) |provider| if (provider.module_index == m.index) continue;
        const is_asset = m.loader.isAsset() and m.source.len > 0;
        const is_js = m.module_type.emitsJavaScript() and (m.ast != null or m.is_disabled or is_asset);
        if (is_js) {
            // CSS `url()` 로만 참조된 asset 은 JS 출력에서 뺀다 (#4466).
            if (isCssOnlyAsset(m)) continue;
            // tree-shaking: 미포함 모듈 스킵
            if (shaker) |s| {
                if (!s.isIncluded(@intCast(i))) continue;
            }
            try sorted.append(allocator, m);
        }
    }

    std.mem.sort(*const Module, sorted.items, {}, Module.bundleOrderLessThan);
    // Source environments call the installed native evaluator while their
    // factories are defined. Unlike classic lazy __esm bodies, those calls
    // cannot precede this exact provider's unwrapped variable initializer.
    if (graph.native_async_module_members.count() != 0) {
        const l = linker orelse return error.MissingNativeAsyncModuleFactory;
        const factory = try checkedNativeAsyncModuleFactory(graph, l);
        var position: ?usize = null;
        for (sorted.items, 0..) |candidate, i| if (candidate == factory.module) {
            if (position != null) return error.InvalidNativeAsyncModuleFactory;
            position = i;
        };
        const at = position orelse return error.MissingNativeAsyncModuleFactory;
        std.mem.copyBackwards(*const Module, sorted.items[1 .. at + 1], sorted.items[0..at]);
        sorted.items[0] = factory.module;
    }
    if (linker) |l| if (try l.classicEntryGuardRuntimeName()) |name| {
        const provider = graph.entry_guard_ast_provider.?;
        const actual = graph.getModule(provider.module_index) orelse return error.InvalidEntryGuardProvider;
        var position: ?usize = null;
        for (sorted.items, 0..) |candidate, index| if (candidate == actual) {
            if (position != null) return error.InvalidEntryGuardProvider;
            position = index;
        };
        const at = position orelse return error.InvalidEntryGuardProvider;
        std.mem.copyBackwards(*const Module, sorted.items[1 .. at + 1], sorted.items[0..at]);
        sorted.items[0] = actual;
        selected_options.entry_guard_runtime_name = name;
    };
    var run_before_main_closure: ?std.DynamicBitSet = null;
    defer if (run_before_main_closure) |*closure| closure.deinit();
    if (options.run_before_main.len > 0) {
        const closure = try collectRunBeforeMainClosure(allocator, graph, options.run_before_main);
        run_before_main_closure = closure;
    }

    // 2. 각 모듈을 변환 + 코드젠
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);

    // 엔트리 모듈 인덱스 (final exports / CJS auto-invoke용).
    // Module.is_entry_point 플래그로 정확히 식별 — 정렬 순서나 exec_index와 무관.
    const entry_idx: ?u32 = blk: {
        for (sorted.items) |m| {
            if (m.is_entry_point) break :blk m.index.toU32();
        }
        break :blk null;
    };

    const metafile = if (options.metafile) |report| try report.add(entry_idx) else null;
    if (options.metafile) |report| report.single = metafile;
    var banner_js = options.banner_js;
    try appendHashbang(&output, allocator, if (entry_idx) |ei| graph.getModule(@fromBackingInt(ei)) else null, &banner_js);
    const directive_start = output.items.len;

    // banner 삽입 (포맷별 prologue 직전)
    if (banner_js) |banner| {
        try output.appendSlice(allocator, banner);
        try output.append(allocator, '\n');
    }
    var body_start = output.items.len;
    var text_arena = std.heap.ArenaAllocator.init(allocator);
    defer text_arena.deinit();

    // IIFE 래퍼는 내부에 `this`/`arguments`/`new.target`을 노출하지 않으므로
    // arrow 전환이 시맨틱을 바꾸지 않는다. ES5 타겟처럼 arrow 미지원 환경에서만
    // 기존 `function` 형태를 유지 (#1580, esbuild 관행과 동일).
    const use_arrow = !options.unsupported.arrow;

    // UMD/AMD/IIFE: external specifier 수집 (dependency array + factory params 생성용).
    // 정책:
    //   - IIFE: caller args 가 글로벌 변수 직접 참조라 `options.globals` 매핑 필수.
    //     매핑 없는 external 은 linker 가 fatal_diagnostics 로 에러 발행 (#1791).
    //   - UMD/AMD: 모든 external 수록. 매핑 우선, 없으면 specifier 의 PascalCase 자동 추정
    //     (`react` → `React`) — rollup/rolldown 관행과 일치. wrapper / factory param /
    //     body reference 가 외부 매개변수명을 공유한다. 서로 다른 external 의 매개변수
    //     이름이 겹치면 linker 가 factory-local 별칭을 배정하고 wrapper 인자와 분리한다.
    var ext_specifiers: std.ArrayList([]const u8) = .empty;
    defer ext_specifiers.deinit(allocator);
    var ext_global_names_buf: std.ArrayList([]const u8) = .empty;
    defer {
        for (ext_global_names_buf.items) |n| allocator.free(n);
        ext_global_names_buf.deinit(allocator);
    }
    var ext_param_names_buf: std.ArrayList([]const u8) = .empty;
    defer {
        for (ext_param_names_buf.items) |n| allocator.free(n);
        ext_param_names_buf.deinit(allocator);
    }
    const requires_globals_mapping = options.format == .iife;
    const collect_externals = options.format == .umd or options.format == .amd or
        (options.format == .iife and options.globals.len > 0);
    if (collect_externals) {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(allocator);
        for (sorted.items) |m| {
            const records = try @import("../linking/external_reexport.zig").loaded(allocator, linker, m);
            defer allocator.free(records);
            for (records) |rec| {
                // worker / css_url 은 import 가 아니라 **URL 문자열**이다. external 로
                // 분류돼도 UMD/AMD 의존성 배열에 넣으면 AMD 로더가 그 URL 을 메인 번들의
                // 모듈 의존성으로 fetch·실행하려 들어 페이지가 부팅에 실패한다 (#4483).
                const ext_name = rec.externalName(); // #4616
                if (seen.contains(ext_name)) continue;
                // ⚠️ `--globals` 는 **원문 지정자** 기준이다 (rolldown 실측: `paths` 로 이름을
                // 바꿔도 `globals` 키는 원래 id). 방출 이름으로 조회하면 `--external-alias` 와
                // `--globals` 를 같이 쓴 사용자가 매칭에 실패해 external 이 통째로 빠진다.
                const mapped = types.GlobalEntry.lookup(options.globals, rec.specifier);
                if (requires_globals_mapping and mapped == null) continue;
                var global_name: []const u8 = undefined;
                var parameter_name: []const u8 = undefined;
                var global_name_pending = false;
                var parameter_name_pending = false;
                defer {
                    if (global_name_pending) allocator.free(global_name);
                    if (parameter_name_pending) allocator.free(parameter_name);
                }
                if (linker) |l| {
                    if (l.externalParamNamesFor(ext_name)) |names| {
                        global_name = try allocator.dupe(u8, names.global_name);
                        global_name_pending = true;
                        parameter_name = try allocator.dupe(u8, names.parameter_name);
                        parameter_name_pending = true;
                    } else {
                        const fallback_global = if (mapped) |gname|
                            gname
                        else
                            try types.specifierToParamName(allocator, ext_name);
                        defer if (mapped == null) allocator.free(fallback_global);
                        global_name = try allocator.dupe(u8, fallback_global);
                        global_name_pending = true;
                        parameter_name = try allocator.dupe(u8, fallback_global);
                        parameter_name_pending = true;
                    }
                } else {
                    const fallback_global = if (mapped) |gname|
                        gname
                    else
                        try types.specifierToParamName(allocator, ext_name);
                    defer if (mapped == null) allocator.free(fallback_global);
                    global_name = try allocator.dupe(u8, fallback_global);
                    global_name_pending = true;
                    parameter_name = try allocator.dupe(u8, fallback_global);
                    parameter_name_pending = true;
                }
                try seen.put(allocator, ext_name, {});
                try ext_specifiers.append(allocator, ext_name);
                try ext_global_names_buf.append(allocator, global_name);
                global_name_pending = false;
                try ext_param_names_buf.append(allocator, parameter_name);
                parameter_name_pending = false;
            }
        }
    }

    const ext_global_names: []const []const u8 = ext_global_names_buf.items;
    const ext_param_names: []const []const u8 = ext_param_names_buf.items;

    // IIFE + externals 가 있으면 factory_fn 을 param 포함 형태로 조립 (#1824).
    // 예: `(function(React, ReactDom) {\n`. 그 외에는 정적 문자열 사용.
    // 네이티브 TLA 가 남아 있는 경우(es2022+) — factory 가 async 여야 문법이 성립한다.
    const has_native_tla = blk: {
        for (sorted.items) |m| {
            if (m.uses_top_level_await) break :blk true;
        }
        break :blk false;
    };
    // #4598: 청크 async factory 는 **위임된 경우에만** 켠다. `has_tla` 만 보면 모듈 단위
    // 래핑이 이미 처리한 경우(es5 등)까지 async 로 만들어 미지원 타겟에 `async` 가 나간다.
    const tla_delegated = blk_d: {
        for (sorted.items) |m| {
            if (m.tla_delegated_to_chunk) break :blk_d true;
        }
        break :blk_d false;
    };
    const factory_async = has_native_tla or tla_delegated;
    const factory_fn_static = if (factory_async)
        (if (use_arrow) "(async () => {\n" else "(async function() {\n")
    else
        (if (use_arrow) "(() => {\n" else "(function() {\n");
    const factory_fn_owned: ?[]const u8 = blk: {
        if (options.format != .iife or ext_param_names.len == 0) break :blk null;
        const prefix = if (factory_async)
            (if (use_arrow) "(async (" else "(async function(")
        else
            (if (use_arrow) "((" else "(function(");
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        try buf.appendSlice(allocator, prefix);
        for (ext_param_names, 0..) |n, i| {
            if (i > 0) try buf.appendSlice(allocator, ", ");
            try buf.appendSlice(allocator, n);
        }
        if (use_arrow) {
            try buf.appendSlice(allocator, ") => {\n");
        } else {
            try buf.appendSlice(allocator, ") {\n");
        }
        break :blk try buf.toOwnedSlice(allocator);
    };
    defer if (factory_fn_owned) |s| allocator.free(s);
    const factory_fn: []const u8 = factory_fn_owned orelse factory_fn_static;

    // emit_prelude: 포맷 prologue + polyfill 주입 + runtime helper 준비.
    // emit_module_pass 시작점 (`Phase 1: used_names`) 직전에 end.
    var prelude_scope = profile.begin(.emit_prelude);

    // 포맷별 prologue
    const wrapper_at = output.items.len;
    var outer_scopes: OuterScopes = .{ .allocator = allocator };
    defer outer_scopes.deinit();
    const may_nest = options.platform == .react_native and options.format == .iife and options.global_name == null and
        ext_param_names.len == 0 and !factory_async;
    // Modules of a development bundle reach each other through the registry and exports objects.
    const scopes_modules = may_nest and options.useDevModuleRegistry() and linker != null;
    const strictness = try strict_output.plan(allocator, sorted.items, options.format, options.polyfills.len != 0);
    try emitFormatPrologue(&output, allocator, options.format, options.global_name, factory_fn, ext_specifiers.items, ext_global_names, ext_param_names, strictness == .whole);
    if (linker) |l| {
        if (options.format == .esm) try reportWithInEsmOutput(l, sorted.items);
        try reportEvalReadingRenamedBinding(l, sorted.items);
    }

    if (options.intro_js) |intro| {
        try output.appendSlice(allocator, intro);
        if (intro.len > 0 and intro[intro.len - 1] != '\n') try output.append(allocator, '\n');
    }

    // 폴리필 주입 (--polyfill): IIFE로 감싸서 즉시 실행.
    // Metro/롤다운과 동일하게 모듈 그래프 밖에서 런타임 헬퍼보다 먼저 실행.
    var polyfill_ranges: std.ArrayList(PolyfillRange) = .empty;
    defer polyfill_ranges.deinit(allocator);

    try appendPolyfills(&output, allocator, options, &polyfill_ranges);

    // 런타임 헬퍼 주입
    try emitter_runtime.emitBundleRuntimeHelpers(&output, allocator, sorted.items, graph, linker, options);

    // TLA 검증: 비-ESM 출력에서 TLA 사용 시 경고 주석 삽입.
    // Top-Level Await는 ESM 전용 기능이므로 CJS/IIFE/UMD/AMD 포맷에서는 동작하지 않는다.
    // 정적 import 체인으로 닿는 모듈만 확인한다 — `import()` 로만 도달하는 모듈은
    // 비동기 로딩이라 경고 불필요. (#4520 전에는 `exec_index == maxInt` 로 대신
    // 판별했으나, 이제 그 모듈들도 exec_index 를 받으므로 명시 플래그를 본다.)
    // 청크 factory 가 async 면(#4598 위임) 네이티브 await 가 그 안에서 정상 동작한다 — 경고하지 않는다.
    if (options.format != .esm and !factory_async) {
        for (sorted.items) |m| {
            if (m.uses_top_level_await and !m.only_dynamically_reached) {
                try output.appendSlice(allocator, tla_warning_comment);
                break;
            }
        }
    }

    // ESM 출력 + external (#1962): esbuild/rolldown 동등하게 chunk top 에 ESM `import`
    // 구문 그대로 보존. specifier 별로 dedup + canonical rename 적용.
    // CJS/IIFE/UMD/AMD 는 위쪽 prologue/factory-param 경로에서 처리됨
    // (emitChunkExternalImports 가 `is_esm` 아니면 자체 no-op — 단일 강제).
    try external_imports.emitChunkExternalImports(
        &output,
        allocator,
        options.format == .esm,
        sorted.items,
        if (entry_idx) |index| graph.getModule(@fromBackingInt(index)) else null,
        linker,
        options.minify_whitespace,
    );

    // 런타임 헬퍼 수집: 모듈별 transform에서 실제 사용된 헬퍼만 추적
    var collected_helpers: RuntimeHelpers = .{};

    var single_deferred_exports: DeferredAsyncEntryExports = .{
        .module_index = entry_idx orelse 0,
        .cjs_value = options.format == .cjs,
        .assign_cjs = options.format == .cjs,
    };
    defer if (single_deferred_exports.value) |value| allocator.free(value);
    var native_publication: ?*@import("runtime/native_module_publication.zig").Plan = null;
    defer if (native_publication) |plan| plan.destroy();
    if (graph.native_async_module_members.count() != 0 and options.format == .esm) {
        const l = linker orelse return error.MissingNativeAsyncModuleFactory;
        const index = entry_idx orelse return error.InvalidNativeModulePublicationPlan;
        const entry = graph.getModule(@fromBackingInt(index)) orelse return error.InvalidNativeModulePublicationPlan;
        if (entry.export_bindings.len != 0) {
            const plan = try @import("runtime/native_module_publication.zig").Plan.create(allocator, l, entry);
            native_publication = plan;
            const header = try plan.artifact.emitHeader(allocator, options.minify_whitespace);
            defer allocator.free(header);
            try output.appendSlice(allocator, header);
        }
    }
    const worker_base = @import("runtime/browser_worker_base.zig");
    selected_options.browser_worker_base = null;
    if (worker_base.needed(options, sorted.items)) {
        if (linker) |l| try holder_reservations.seed(l);
        selected_options.browser_worker_base = try worker_base.emit(allocator, &output, &holder_reservations, options);
    }
    defer if (selected_options.browser_worker_base) |name| allocator.free(name);
    var single_module_options = options.*;
    single_module_options.native_module_publication = native_publication;
    single_module_options.strict_scope = strictness == .whole;
    if (options.defer_async_entry_exports == null and options.format != .esm) {
        for (sorted.items) |m| {
            if (!m.is_entry_point or m.export_bindings.len == 0) continue;
            const ready = m.tla_iife_stmt != null or m.tla_delegated_to_chunk or asyncEntryOwnsBootstrap(m, options);
            if (!ready or (options.format == .cjs and options.output_exports == .none)) continue;
            if (options.format == .iife and options.global_name == null) continue;
            single_module_options.defer_async_entry_exports = &single_deferred_exports;
        }
    }
    const per_module_options = &single_module_options;

    prelude_scope.end();

    // emit_module_pass: Phase 1 (used_names 사전 계산) + Phase 1.5 (compiled cache
    // lookup) + Phase 2 (emitModule 병렬/순차) + Phase 2.5 (cache put). transform /
    // codegen 실제 호출이 이 범위에서 발생.
    var module_pass_scope = profile.begin(.emit_module_pass);

    // Phase 1: used_names 사전 계산 (순차 — 모듈 간 의존)
    const used_names_list = try computeAllUsedNames(allocator, io, sorted.items, graph, shaker);
    defer {
        for (used_names_list) |un| {
            allocator.free(un.names);
        }
        allocator.free(used_names_list);
    }

    // Phase 2: emitModule 병렬 실행 (2개 이상이면 스레드 풀, 아니면 순차)
    var results = try allocator.alloc(CompiledModule, sorted.items.len);
    defer {
        for (results) |r| r.deinit(allocator);
        allocator.free(results);
    }
    for (results) |*r| r.* = .{};
    // A module that fails to emit must fail the build, not vanish from the
    // bundle (#5558): workers record the error in the module's own slot.
    const emit_errors = try allocator.alloc(?anyerror, sorted.items.len);
    defer allocator.free(emit_errors);
    @memset(emit_errors, null);

    // Phase 1.5: compiled output cache lookup. input_hashes 는 Phase 2.5 put 에
    // 재사용 — miss 당 hash 를 두 번 계산하지 않기 위함.
    var hit_mask = try allocator.alloc(bool, sorted.items.len);
    defer allocator.free(hit_mask);
    @memset(hit_mask, false);
    var input_hashes = try allocator.alloc(u64, sorted.items.len);
    defer allocator.free(input_hashes);
    @memset(input_hashes, 0);

    for (sorted.items, 0..) |m, i| {
        const is_entry = if (entry_idx) |ei| m.index.toU32() == ei else false;
        if (!writesNothing(graph, m, options, shaker, is_entry)) continue;
        hit_mask[i] = true;
    }

    // Namespace holder names also depend on collision reservations outside a
    // module's direct dependency chain. Freeze this before metadata workers or
    // cached shared-namespace restoration mutate the emission registry.
    // A hit restores code but cannot replay the actual entry writer's owned
    // deferred-value publication. Keep this context entirely out of the cache.
    // A cached body does not replay the host's static remote preloads.
    const remotes = if (linker) |l| l.staticRemoteCollector() else null;
    const active_compiled_cache = if (remotes == null and cache_mod.canCacheModule(per_module_options)) options.compiled_cache else null;
    std.debug.assert(per_module_options.compiler_literal_overrides == null or active_compiled_cache == null);
    var holders_seeded = false;
    const options_hash: u64 = if (active_compiled_cache != null) blk: {
        const native_async = graph.native_async_module_members.count() != 0;
        const holders_only = options.dev_mode and !native_async;
        if (options.browser_worker_base == null) {
            if (linker) |l| {
                if (holders_only) try holder_reservations.seedHolderNames(l) else try holder_reservations.seed(l);
                holders_seeded = true;
            }
        }
        const base_hash = cache_mod.computeOptionsHash(options);
        const seed_hash = if (holders_only) holder_reservations.emissionFingerprint() else holder_reservations.initialFingerprint();
        const publication_hash: u64 = if (native_publication) |plan| plan.fingerprint() else 0;
        const inputs = [_]u64{ base_hash, seed_hash, @intFromBool(native_async), publication_hash, @intFromBool(per_module_options.strict_scope) };
        break :blk std.hash.Wyhash.hash(0x4e53434143484531, std.mem.asBytes(&inputs));
    } else 0;

    // #4535: non-dev 증분 캐시 키에 접을 provider emit fingerprint 테이블 (ModuleIndex → fp).
    // dev 는 모듈을 registry(path-id)로 래핑해 provider 변경이 소비자 emit 바이트를 안 바꾸므로
    // stale 재사용이 정답 → folding 불필요(HMR 핫패스 보호). linker 없으면 정적 인라인 없음 → 무의미.
    var emit_fps: []u64 = &.{};
    defer if (emit_fps.len > 0) allocator.free(emit_fps);
    if (active_compiled_cache != null and !options.dev_mode) {
        if (linker) |l| {
            emit_fps = try l.computeEmitFingerprints(allocator);
        }
    }

    const own_names: []const u64 = if (active_compiled_cache != null and linker != null) try linker.?.ownNameHashes(allocator) else &.{};
    defer allocator.free(own_names);
    var passed: passed_exports.PassedExports = .{ .allocator = allocator, .graph = graph };
    defer passed.deinit();
    // Written again only because the bundle calls its variables something else.
    const renamed = try allocator.alloc(bool, sorted.items.len);
    defer allocator.free(renamed);
    @memset(renamed, false);

    if (active_compiled_cache) |cache| {
        // PR-B: HMR 위상 보존-hit 의 unchanged 모듈은 input(source/import/mtime)이 물리 불변이라
        // 직전 Entry 의 input_hash 가 자기 자신과 일치한다. graph.changed_emit_paths(보존-hit 에서만
        // non-null)에 없는 모듈은 전체 source 해시(computeInputHash) 없이 peek 으로 직전 결과를
        // 재사용해 eMod O(N) 해시를 제거한다. 가드: options_hash 가 직전과 같을 때만(options 변동 시
        // 전 모듈 full hash). fast-path 비활성/peek-miss/dupe 실패면 종전 computeInputHash 로 fall-through.
        const fast_path = graph.changed_emit_paths != null and options_hash == cache.last_options_hash;
        cache.build += 1;
        for (sorted.items, 0..) |m, i| {
            if (hit_mask[i]) continue;
            // A cached factory cannot replay the positions of its body.
            if (metafile != null and m.wrap_kind != .none) continue;
            if (m.mtime == 0) {
                cache.skipped_no_mtime += 1;
                continue; // mtime unknown → cache 비활성
            }
            const seen = try passed.seenBy(m);
            const names = if (own_names.len > 0) own_names[m.index.toUsize()] else 0;
            if (fast_path and !graph.changed_emit_paths.?.contains(m.path)) {
                if (cache.peekEntry(m.path)) |ent| if (ent.compiled.passed_exports == seen and ent.compiled.own_names == names) {
                    if (ent.compiled.dupe(allocator)) |dup| {
                        results[i] = dup;
                        input_hashes[i] = ent.input_hash; // Phase 2.5 put 정합(어차피 hit_mask=true 라 skip)
                        if (linker) |l| {
                            l.restoreSharedNamespaceDecls(results[i].shared_ns_decls) catch {};
                        }
                        cache.hits += 1;
                        hit_mask[i] = true;
                        continue;
                    } else |_| {} // dupe 실패 → 종전 경로 fall-through
                };
            }
            const used_names: ?[]const []const u8 = if (used_names_list[i].all_used) null else used_names_list[i].names;
            // An export that nobody used can be missing in the code of a CommonJS file.
            const statements = if (shaker) |s| s.statementsHash(m.index.toU32()) else 0;
            const input_hash = (cache_mod.computeInputHash(m, options_hash, used_names, graph, emit_fps) *% 31 +% seen) *% 31 +% statements;
            input_hashes[i] = input_hash;
            const hit = cache.tryHit(m.path, input_hash) orelse continue;
            if (hit.own_names != names) {
                renamed[i] = true;
                continue;
            }
            results[i] = hit.dupe(allocator) catch continue;
            if (linker) |l| {
                l.restoreSharedNamespaceDecls(results[i].shared_ns_decls) catch {};
            }
            hit_mask[i] = true;
        }
        cache.last_options_hash = options_hash; // 다음 빌드 fast-path 가드용
    }

    if (linker) |l| {
        @constCast(l).use_shared_ns_preamble = true;
    }

    // 0.16: std.Thread.Pool/WaitGroup 제거 → std.Io.Group. 동시성은 io 의 async_limit 가
    // 결정(async_limit=0 이면 inline = 단일스레드). results[i] 가 인덱스별 독립 슬롯이라
    // worker 순서 무관(determinism 불변). pool.init 실패 분기 불필요 — group.async 는
    // 실패하지 않고 자원 부족 시 inline fallback.
    // 참고: 0.15 의 Thread.Pool 은 --jobs 미반영(항상 병렬, #3966)이었으나, 0.16 은 io 의
    // async_limit 을 따르고 진입점이 --jobs 를 거기에 반영하므로(#4004) emit 도 --jobs=1
    // (.nothing)이면 inline=순차가 된다. determinism 은 index 슬롯으로 무관(#3564).
    if (linker) |l| {
        if (holders_seeded) {
            try holder_reservations.reserveSharedNamespaces(l);
        } else if (options.browser_worker_base == null and graph.native_async_module_members.count() == 0) {
            try holder_reservations.seedCollisions(l);
        } else try holder_reservations.seed(l);
    }
    const use_pool = sorted.items.len >= 2;
    if (use_pool) {
        // #4007: 모듈당 group.async 는 0.16 std.Io.Group 의 per-task dispatch 비용을 모듈 수만큼
        // 치러 다모듈 그래프에서 emit wall 회귀(0.15 Thread.Pool 대비, synthreal +0.7ms)를 만든다.
        // 모듈을 ~parallelism*4 청크의 range-task 로 묶어 dispatch 횟수를 N→~chunks 로 amortize.
        // hit_mask 는 read-only, results[i] 는 인덱스별 독립 슬롯 → worker race 없음, 출력 순서는
        // exec_index 합류로 worker 수·dispatch 단위와 무관(determinism #3564 불변).
        if (linker) |l| @constCast(l).freeze();
        defer if (linker) |l| @constCast(l).thaw();
        var group: std.Io.Group = .init;
        const total = sorted.items.len;
        if (remotes) |c| try c.beginBatch(linker.?.allocator, graph.moduleCount());
        defer if (remotes) |c| c.endBatch();
        // graph 와 동일하게 --jobs(graph.max_threads) 우선 — chunk granularity 만 정하고
        // 실제 병렬도는 io.async_limit(#4004)이 결정. 0 이면 CPU 코어 수 fallback.
        const parallelism = graph.runtime.parallelism(graph.max_threads);
        const chunk = util.chunkSize(total, parallelism);
        var s: usize = 0;
        while (s < total) {
            const e = @min(s + chunk, total);
            group.async(io, emitRangeThread, .{ allocator, sorted.items, per_module_options, linker, entry_idx, used_names_list, hit_mask, shaker, results, emit_errors, &holder_reservations, s, e });
            s = e;
        }
        group.await(io) catch {};
        if (remotes) |c| {
            for (sorted.items) |m| try c.publish(linker.?.allocator, m.index.toUsize());
        }
    } else {
        var scratch = ModuleScratch.init(allocator);
        defer scratch.deinit();
        for (sorted.items, 0..) |m, i| {
            if (hit_mask[i]) continue;
            const is_entry = if (entry_idx) |ei| m.index.toU32() == ei else false;
            const used_names: ?[]const []const u8 = if (used_names_list[i].all_used) null else used_names_list[i].names;
            results[i].code = emitModuleWithHolderReservations(allocator, &scratch, m, per_module_options, linker, is_entry, used_names, shaker, &results[i].helpers, &results[i].mappings, .{ .items = &results[i].names }, &results[i].fn_map_json, &results[i].entry_chain, &results[i].exports_object, &results[i].shared_ns_decls, &holder_reservations) catch |err| blk: {
                emit_errors[i] = err;
                break :blk null;
            };
        }
    }
    for (emit_errors) |maybe_err| if (maybe_err) |err| return err;

    // Phase 2.5: miss 결과를 cache 에 put. StringHashMap.put 은 thread-unsafe 이므로
    // 병렬 emit 완료 후 순차 처리. put 실패는 다음 빌드에서 재시도되므로 silent continue.
    if (active_compiled_cache) |cache| {
        for (sorted.items, 0..) |m, i| {
            if (hit_mask[i]) continue;
            // A cached factory cannot replay the positions of its body.
            if (metafile != null and m.wrap_kind != .none) continue;
            if (m.mtime == 0) continue;
            if (results[i].code == null) continue;
            if (own_names.len > 0) results[i].own_names = own_names[m.index.toUsize()];
            results[i].passed_exports = try passed.seenBy(m);
            cache.put(m.path, input_hashes[i], results[i]) catch continue;
        }
    }

    // The cache keeps the whole code: another build may read the object.
    if (!options.dev_mode and !options.preserve_modules and native_publication == null and graph.native_async_module_members.count() == 0) {
        var shared: std.ArrayList(u8) = .empty;
        defer shared.deinit(allocator);
        if (linker) |l| if (l.use_shared_ns_preamble) try l.appendSharedNamespacePreamble(&shared);
        try unused_exports.remove(allocator, io, graph.runtime.parallelism(graph.max_threads), sorted.items, results, shared.items, options.metafile);
    }

    module_pass_scope.end();

    // emit_concat: Phase 3 순차 합류 — exec_index 순서대로 module concat + runtime
    // helper 합산 + 소스맵 매핑 누적 + renderChunk 훅 + epilogue.
    var concat_scope = profile.begin(.emit_concat);

    // dev_mode + collect_module_codes incremental rebuild 시 풀 bundle output 을 skip.
    // RN HMR client 는 dev_module_codes 만 사용 — 풀 bundle 은 첫 빌드만 필요하다.
    // module_output 에 byte append 와 bundle 단위 sourcemap mapping 계산을 둘 다 우회.
    const skip_bundle_concat = options.skip_bundle_output and options.dev_mode and options.collect_module_codes;

    // Phase 3: 순차 합류 — exec_index 순서대로 concat + helpers 합산 + 소스맵 수집
    var module_output: std.ArrayList(u8) = .empty;
    defer module_output.deinit(allocator);

    // RSC: 디렉티브가 첫 문장이어야 인식되므로 entry 모듈의 prologue를 호이스트.
    var hoisted_directives: std.ArrayList(u8) = .empty;
    defer hoisted_directives.deinit(allocator);

    var moved_mappings: text_moves.MovedMappings = .{ .allocator = allocator };
    defer moved_mappings.deinit();

    // dev mode per-module code 수집 (HMR용)
    var update_imports: UpdateImports = .{};
    defer update_imports.deinit(allocator);
    var dev_module_codes: std.ArrayList(types.ModuleDevCode) = .empty;
    if (options.dev_mode and options.collect_module_codes) {
        try dev_module_codes.ensureTotalCapacity(allocator, sorted.items.len);
    }
    errdefer {
        for (dev_module_codes.items) |c| {
            allocator.free(c.id);
            allocator.free(c.code);
            if (c.map) |m| allocator.free(m);
            if (c.sm_builder) |sm| {
                sm.deinit();
                allocator.destroy(sm);
            }
        }
        dev_module_codes.deinit(allocator);
    }

    // 소스맵 빌더 (소스맵 활성화 시). eager 경로는 stack 할당으로 기존 zero-overhead 유지.
    // lazy 경로 (Issue #1727) 에서만 return 직전 heap 으로 얕은 복사 이동 — ArrayList 의 items
    // 포인터는 이미 allocator 소유이므로 payload 를 heap SourceMapBuilder 로 옮겨도 double-free
    // 없음. `bundle_sm_moved = true` 시 본 함수의 defer 가 deinit 을 건너뛰어 원본은 drain 된다.
    var bundle_sm: ?SourceMap.SourceMapBuilder = if (options.sourcemap.enable and !skip_bundle_concat) blk: {
        var sm = SourceMap.SourceMapBuilder.init(allocator);
        sm.source_root = options.sourcemap.source_root orelse "";
        sm.sources_content = options.sourcemap.sources_content;
        break :blk sm;
    } else null;
    var bundle_sm_moved = false;
    defer if (!bundle_sm_moved) {
        if (bundle_sm) |*sm| sm.deinit();
    };

    // per-source function map JSON 목록 (sources 추가 순서와 1:1 대응).
    // sourcemap + sourcemap_function_map 활성화 시에만 사용.
    var per_source_fn_maps: std.ArrayList(?[]const u8) = .empty;
    defer per_source_fn_maps.deinit(allocator);

    // module_output 안의 위치. output 에 먼저 들어간 prologue 만큼은 합류할 때 옮긴다.
    var module_end: text_moves.EndPosition = .{};

    // module_output pre-size: 합계 capacity 를 한 번 확보해 concat 루프의 모듈별 appendSlice
    // 가 매번 grow (~log2(N) realloc) 하는 비용을 제거 (Issue #1727 §1).
    if (!skip_bundle_concat) {
        var module_output_estimate: usize = 0;
        var dev_mappings: usize = 0;
        for (sorted.items, 0..) |m, i| {
            const code = results[i].code orelse continue;
            if (options.dev_mode and bundle_sm != null) {
                if (results[i].mappings) |maps| dev_mappings += maps.len + 4;
            }
            module_output_estimate += code.len;
            if (!options.minify_whitespace) {
                // `"//#region " + basename + "\n"` (11 + basename) + `"//#endregion\n"` (13)
                module_output_estimate += std.fs.path.basename(m.path).len + 24;
            }
        }
        // Reserve the cached mappings and the region and wrapper lines.
        // Additional mappings for blank lines can still grow the list.
        if (dev_mappings > 0) try bundle_sm.?.mappings.ensureTotalCapacity(bundle_sm.?.mapping_allocator, dev_mappings);
        try module_output.ensureTotalCapacity(allocator, module_output_estimate);
    }

    // The exports of an entry that has to be awaited are written behind all modules.
    const strict_from = if (strictness == .from and !skip_bundle_concat and !scopes_modules and
        single_module_options.defer_async_entry_exports == null) strictness.from else sorted.items.len;
    if (linker) |l| if (l.use_shared_ns_preamble) {
        if (strict_from == sorted.items.len) try l.appendSharedNamespacePreamble(&module_output) else try l.appendSharedNamespacesOf(&module_output, sorted.items[0..strict_from]);
    };

    const emit_top_level_rbm = options.run_before_main.len > 0;
    const rbm_insert_after_pos = if (run_before_main_closure) |*closure|
        findLastRunBeforeMainPosition(sorted.items, closure)
    else
        null;
    var rbm_calls_emitted = false;
    var default_names_pending = false;
    for (sorted.items) |module| if (module.legacy_default_names.len != 0) {
        default_names_pending = true;
    };
    var default_names_emitted = false;
    // sequential CJS var wrap 합치기를 위한 직전 모듈 상태 추적 (minify only).
    var prev_was_cjs_var_minify = false;

    var early_cjs_inits: std.ArrayList(EarlyCjsInit) = .empty;
    defer early_cjs_inits.deinit(allocator);
    if (!skip_bundle_concat) {
        for (sorted.items, 0..) |m, i| {
            if (results[i].code == null) continue;
            try collectEarlyCjsInits(allocator, graph, linker, m, null, &early_cjs_inits);
        }
        sortEarlyCjsInits(&early_cjs_inits);
    }
    var pending_cjs: []const EarlyCjsInit = early_cjs_inits.items;
    var star_copies: @import("star_copies.zig").Pending = .{};
    defer star_copies.deinit(allocator);
    if (!skip_bundle_concat) {
        var files = graph.modulesIterator();
        while (files.next()) |m| try star_copies.add(allocator, linker, m);
        star_copies.sort();
    }

    var strict_function: ?strict_output.Function = null;
    const entry_returns = returns: {
        if (!options.format.isWrappedFormat() or (options.format == .iife and options.global_name == null)) break :returns false;
        const entry = graph.getModule(@fromBackingInt(entry_idx orelse break :returns false)) orelse break :returns false;
        break :returns entry.wrap_kind == .none and entry.export_bindings.len != 0;
    };
    for (sorted.items, 0..) |m, i| {
        if (strict_from == i) {
            strict_function = .{
                .arrow = use_arrow,
                .minify = options.minify_whitespace,
                .is_async = factory_async,
                .returns = entry_returns,
            };
            try strict_function.?.open(&module_output, allocator);
            if (linker) |l| if (l.use_shared_ns_preamble) try l.appendSharedNamespacesOf(&module_output, sorted.items[i..]);
            prev_was_cjs_var_minify = false;
        }

        // helpers 합산 (bitwise OR)
        collected_helpers = @bitCast(@as(u64, @bitCast(collected_helpers)) | @as(u64, @bitCast(results[i].helpers)));

        const emitted_code = results[i].code orelse continue;
        defer if (!options.dev_mode) results[i].releaseBody(allocator);
        const published_code = try allocPublishedTdz(allocator, linker, options, m, emitted_code);
        defer if (published_code) |text| allocator.free(text);
        const code = published_code orelse emitted_code;
        // A wrapped module only defines its factory here. The names must be in place before
        // the first body that runs, which is that of an unwrapped module that does more than declare.
        if (default_names_pending and !default_names_emitted and m.runtime_helper_source == null and m.wrap_kind == .none and !m.plain)
            return error.MissingDefaultNameHelperInitialization;

        // Metro 는 factory 정의를 먼저 등록하고 append script 에서 runBeforeMainModule 을
        // require 한다. zntc 는 일부 모듈을 scope-hoist 할 수 있으므로 전역 맨 뒤가 아니라
        // runBeforeMain dependency closure 의 마지막 정의 직후에 실행한다. 이렇게 하면
        // InitializeCore 가 RendererProxy 같은 뒤쪽 RN facade 를 당겨도 registry 가 준비되고,
        // 동시에 user entry body 는 setup 이후 실행된다.
        if (emit_top_level_rbm and !rbm_calls_emitted and shouldInsertRunBeforeMainBefore(i, rbm_insert_after_pos)) {
            try appendRunBeforeMainCalls(&module_output, allocator, graph, options.run_before_main, options, if (linker) |l| &l.rename_table else null);
            rbm_calls_emitted = true;
        }

        if (pending_cjs.len > 0) {
            const before_len = module_output.items.len;
            try appendEarlyCjsInitsBefore(&module_output, allocator, &pending_cjs, m, linker, options.minify_whitespace);
            if (module_output.items.len != before_len) prev_was_cjs_var_minify = false;
        }
        if (star_copies.entries.items.len > 0) {
            const before_len = module_output.items.len;
            try star_copies.writeBefore(&module_output, allocator, linker, m);
            if (module_output.items.len != before_len) prev_was_cjs_var_minify = false;
        }

        const is_entry = if (entry_idx) |ei| m.index.toU32() == ei else false;
        // A page keeps the names it has, each update runs in a scope of its own.
        const unchanged = hit_mask[i] or renamed[i];
        const sends_update = options.dev_mode and options.collect_module_codes and !unchanged;
        const module_mappings = if (bundle_sm != null or sends_update) results[i].mappings else null;
        const module_start: text_moves.TextPosition = if (module_mappings != null) module_end.of(module_output.items) else .{};
        if (!options.minify_whitespace and !skip_bundle_concat) {
            try module_output.appendSlice(allocator, "//#region ");
            try module_output.appendSlice(allocator, std.fs.path.basename(m.path));
            try module_output.append(allocator, '\n');
        }

        // #2211: single-file output 의 dynamic import 호출 재작성. emit 함수는
        // chunk_graph 없는 path 라 chunks.rewriteDynamicImports 의 chunk 검증을
        // 우회하는 single-file 전용 헬퍼 사용. wrap_kind=.esm 인 dynamic target 의
        // `import("./x")` 를 `Promise.resolve().then(() => (init_x(), exports_x))`
        // 로 변환 → bundle self-contained (외부 sibling 파일 fallback 제거).
        const body = if (options.metafile) |r| r.body(m.index) else null;
        if (module_mappings != null or body != null) moved_mappings.reset(module_mappings orelse &.{});
        if (body) |b| moved_mappings.boundaries = b.marks();
        const rewritten = chunks.rewriteDynamicImportsSingleFile(allocator, code, m, graph, options.platform == .react_native, linker, !options.unsupported.arrow, if (module_mappings != null or body != null) &moved_mappings else null) catch failed: {
            if (module_mappings) |maps| moved_mappings.reset(maps);
            break :failed null;
        };
        defer if (rewritten) |r| allocator.free(r);
        const code_after_rewrite = rewritten orelse code;

        // RSC: ESM entry 모듈만 호이스트 대상. IIFE/CJS는 의미 없음.
        const code_to_append = if (is_entry and options.format == .esm)
            chunks.extractLeadingDirectives(code_after_rewrite, &hoisted_directives, allocator) catch code_after_rewrite
        else
            code_after_rewrite;

        const scope: ?[]const u8 = if (scopes_modules and !skip_bundle_concat and m.wrap_kind != .none)
            try update_imports.allocScope(allocator, linker.?, m, code_to_append, linker.?.currentHmrRuntimeInternalNames().make_hot)
        else
            null;
        defer if (scope) |text| allocator.free(text);

        // sequential CJS var wrap 모듈을 single declaration 으로 합침
        // (`var X=...;var Y=...;` → `var X=...,Y=...;`).
        const is_cjs_var_minify = scope == null and options.minify_whitespace and m.wrap_kind == .cjs and
            std.mem.startsWith(u8, code_to_append, "var ") and
            std.mem.endsWith(u8, code_to_append, ";");
        const joins_declaration = is_cjs_var_minify and prev_was_cjs_var_minify and joinsVarDeclaration(module_output.items, code_to_append);

        // The code of an update keeps the start that the bundle changes below.
        const copied_mappings = if (sends_update and module_mappings != null and (joins_declaration or code_to_append.len != code_after_rewrite.len))
            try allocator.dupe(SourceMap.Mapping, moved_mappings.items)
        else
            null;
        defer if (copied_mappings) |maps| allocator.free(maps);

        if ((bundle_sm != null and module_mappings != null) or body != null) {
            // The code after the hoisted directives keeps its own positions.
            try moved_mappings.replaceStart(code_after_rewrite, code_after_rewrite.len - code_to_append.len, "");
            if (joins_declaration) try moved_mappings.replaceStart(code_to_append, "var ".len, "");
        }
        // 소스맵: 모듈 매핑을 번들 오프셋으로 조정하여 추가. region/endregion
        // marker 와 wrap closing brace 까지 last source line 으로 채움 (#2648).
        if (bundle_sm) |*sm| {
            if (module_mappings != null) {
                const marker_lines = @as(u32, @intFromBool(!options.minify_whitespace)) + @intFromBool(scope != null);
                try addModuleMappings(.{
                    .sm = sm,
                    .module_id = sourcemapSourcePath(m.path, options),
                    .source = m.ownSource(),
                    .borrow_source = !options.dev_mode and !options.sourcemap.lazy,
                    .maps = moved_mappings.items,
                    .module_names = results[i].names,
                    .start = module_start,
                    .sources_content = options.sourcemap.sources_content,
                    .pre_lines = marker_lines,
                    .total_code_lines = @intCast(std.mem.count(u8, code_to_append, "\n")),
                    .post_lines = marker_lines,
                    .plugin_source_maps = m.plugin_source_maps,
                });
                // function map: source 추가 순서와 동기화
                if (options.sourcemap.function_map) {
                    try per_source_fn_maps.append(allocator, results[i].fn_map_json);
                }
            }
        }

        if (!skip_bundle_concat) {
            if (scope) |start| try module_output.appendSlice(allocator, start);
            const code_at = module_output.items.len;
            if (joins_declaration)
                try joinVarDeclaration(&module_output, allocator, code_to_append)
            else
                try module_output.appendSlice(allocator, code_to_append);
            if (metafile) |file| if (m.runtime_helper_source == null) try file.recordModule(m.index, module_output.items, code_at, body);
            prev_was_cjs_var_minify = is_cjs_var_minify;
            if (scopes_modules and m.wrap_kind != .none) {
                const is_called = is_entry or m.is_entry_point or for (options.run_before_main) |path| {
                    if (std.mem.eql(u8, path, m.path)) break true;
                } else false;
                try closeScope(&module_output, allocator, linker.?, m, code_at, scope != null, is_called);
            } else if (may_nest) {
                const names = if (m.wrap_kind != .none) 1 else if (m.semantic) |*sem|
                    (if (sem.scope_maps.len > 0) sem.scope_maps[0].count() else 0)
                else
                    0;
                const exports = if (joins_declaration) null else m.getExportsName(if (linker) |l| &l.rename_table else null);
                try outer_scopes.visit(if (m.wrap_kind == .esm) module_output.items[code_at..] else &.{}, exports, names);
            }
            // #4598: 래핑되지 않은(scope-hoist) TLA 모듈은 `lowerProgram` 이 만든
            // `var <temp> = (async () => {…})();` 를 **아무도 기다리지 않는다** → export 값이
            // 조용히 `undefined` 가 된다(리뷰 실측: main `V= 41` → `V= undefined`).
            // 최상위에서 기다린다. ESM 출력에선 문법적으로 합법이고, main 도 같은 위상에서
            // 최상위 await 를 내므로 회귀가 아니다.
            if (m.tla_iife_stmt != null and m.wrap_kind == .none and options.format == .esm) {
                const tmp_name = resolveTlaPromiseName(m, linker) orelse return error.MissingTlaPromiseIdentity;
                try module_output.appendSlice(allocator, "await ");
                try module_output.appendSlice(allocator, tmp_name);
                try module_output.appendSlice(allocator, ";\n");
            }
            if (!options.minify_whitespace) try module_output.appendSlice(allocator, "//#endregion\n");
        }

        if (default_names_pending and !default_names_emitted and !skip_bundle_concat) {
            const linked = linker orelse return error.MissingDefaultNameHelperInitialization;
            const builtin = graph.legacy_name_builtin orelse return error.MissingDefaultNameHelperInitialization;
            if (m.index == builtin.module_index) {
                try @import("../graph/legacy_default_names.zig").appendPreamble(allocator, graph, linked, sorted.items, &module_output, options.format, options.minify_whitespace);
                default_names_emitted = true;
            }
        }

        // dev mode: per-module code를 HMR eval 가능한 형태로 수집.
        // IIFE로 래핑 + 런타임 헬퍼 로컬 alias로 eval() 스코프에서 접근 가능.
        if (options.dev_mode and options.collect_module_codes) {
            const mod_id = makeModuleId(m.path, options.root_dir);

            // compiled cache hit(소스 불변) 모듈은 id 만 방출하고 wrap+sourcemap+code 복사를 skip.
            // watch 는 id 로 graph_changed 감지·캐시 키 정합만 하고(changed=false), HMR update 에는
            // 변경분(아래 miss 경로, changed=true)만 올린다. 변경 1개인데 8067 모듈 전부 wrap 하던
            // eCat(~70ms→~6ms) 병목 제거. id-only 항목이라 code 는 빈 placeholder.
            if (unchanged) {
                try dev_module_codes.append(allocator, .{
                    .id = try allocator.dupe(u8, mod_id),
                    .code = try allocator.dupe(u8, ""),
                    .changed = false,
                    .module = m.index,
                });
                continue;
            }

            // wrap 형식(IIFE + 런타임 alias + sourceURL)은 split 경로와 공유 — 한 곳에서 정의.
            const hmr_names = if (linker) |l| try l.hmrRuntimeInternalNames() else rt_names.HmrRuntimeInternalNames{};
            const imports = try update_imports.declare(allocator, linker, m, code_after_rewrite, options.browser_worker_base, hmr_names);
            defer allocator.free(imports);
            const hmr_code = try wrapDevModuleCode(allocator, code_after_rewrite, mod_id, imports, options.sourcemap.enable, hmr_names);

            // 모듈별 standalone sourcemap (Issue #1248): HMR 클라이언트가 전체 번들
            // sourcemap을 재처리하지 않고 변경 모듈만 매핑할 수 있게 한다.
            // eager 는 stack 유지. lazy (Issue #1727) 는 return 직전 heap 으로 얕은 복사 이동.
            var module_map: ?[]const u8 = null;
            var module_sm_builder: ?*SourceMap.SourceMapBuilder = null;
            if (options.sourcemap.enable) {
                if (module_mappings != null) {
                    var mod_sm = SourceMap.SourceMapBuilder.init(allocator);
                    var mod_sm_moved = false;
                    defer if (!mod_sm_moved) mod_sm.deinit();
                    mod_sm.sources_content = options.sourcemap.sources_content;
                    try addModuleMappings(.{
                        .sm = &mod_sm,
                        .module_id = sourcemapSourcePath(m.path, options),
                        .source = m.ownSource(),
                        .maps = copied_mappings orelse moved_mappings.items,
                        .module_names = results[i].names,
                        .start = .{ .line = hmr_preamble_lines },
                        .sources_content = options.sourcemap.sources_content,
                        .pre_lines = 0, // HMR preamble path 는 region marker 없음
                        .total_code_lines = @intCast(std.mem.count(u8, code_after_rewrite, "\n")),
                        .post_lines = 0, // endregion 도 없음
                        .plugin_source_maps = m.plugin_source_maps,
                    });
                    if (options.sourcemap.lazy) {
                        module_sm_builder = try mod_sm.moveToHeap(allocator);
                        mod_sm_moved = true;
                    } else {
                        module_map = try mod_sm.generateJSONOwned(mod_id);
                    }
                }
            }

            try dev_module_codes.append(allocator, .{
                .id = try allocator.dupe(u8, mod_id),
                .code = hmr_code,
                .map = module_map,
                .sm_builder = module_sm_builder,
                .changed = true,
                .module = m.index,
                .passed_exports = try passed.seenBy(m),
            });
        }
    }
    try star_copies.writeBefore(&module_output, allocator, linker, null);
    if (strict_function) |function| try function.close(&module_output, allocator);
    if (emit_top_level_rbm and !rbm_calls_emitted) {
        try appendRunBeforeMainCalls(&module_output, allocator, graph, options.run_before_main, options, if (linker) |l| &l.rename_table else null);
        rbm_calls_emitted = true;
    }

    // #1961 PR 1h: RuntimeHelpers 비트맵 기반 ES2015 런타임 헬퍼는 transformer 가 graph
    // parse 단계에서 helper module 의 named import 으로 emit → graph 가 1급 모듈로 분배.
    if (default_names_pending and !skip_bundle_concat and !default_names_emitted)
        return error.MissingDefaultNameHelperInitialization;

    // single-bundle / splitting 양쪽 모두 helper preamble 불필요. mangler 는 helper
    // module 의 internal name (`$aS` / `$gn` 등) 을 reserved 로 처리 (linker.zig 의
    // candidates collect 에서 virtual ID 모듈 skip). CJS/ESM wrap, decorator
    // (experimental), HMR, entry_error_guard, console_error 는 RuntimeHelpers 비트맵 외
    // 경로라 위 `emitBundleRuntimeHelpers` 가 처리 (별개).

    if (hoisted_directives.items.len > 0) {
        _ = try applyTextOptions(text_arena.allocator(), allocator, graph, options, &hoisted_directives, 0);
        try output.insertSlice(allocator, directive_start, hoisted_directives.items);
        body_start += hoisted_directives.items.len;
        for (polyfill_ranges.items) |*range| range.content_start_line += @intCast(std.mem.count(u8, hoisted_directives.items, "\n"));
    }
    // prologue(banner/polyfill/runtime helper) 가 끝나는 위치 → 소스맵 오프셋에 반영
    // module_output 합류 전에 계산해야 함 — 합류 후에 세면 전체 길이가 됨
    const prologue = (text_moves.TextPosition{}).after(output.items);
    const prologue_lines = prologue.line;

    // helper 정의 (`var $c=...;`) 와 첫 cjs module (`var X=$c(...)`) 가 인접하면
    // single var declaration 으로 합침. 마지막 helper (cjs runtime) 가 `arrow);` 로
    // 끝나는 패턴 검사 + cjs runtime 이 emit 됐는지 (`var $c=` substring) 확인.
    const cjs_var_prefix = "var " ++ rt.NAMES.CJS_FACTORY_MIN ++ "=";
    const joins_helpers = options.minify_whitespace and
        std.mem.endsWith(u8, output.items, ");") and
        std.mem.indexOf(u8, output.items, cjs_var_prefix) != null and
        joinsVarDeclaration(output.items, module_output.items);
    if (metafile) |file| file.prepend(prologue, if (joins_helpers) "var ".len else 0);
    if (joins_helpers) {
        try joinVarDeclaration(&output, allocator, module_output.items);
    } else if ((module_output.capacity - module_output.items.len) >= output.items.len) {
        // When the prologue fits, keep the body allocation for the bundle.
        module_output.insertSliceAssumeCapacity(0, output.items);
        std.mem.swap(std.ArrayList(u8), &output, &module_output);
    } else {
        try output.appendSlice(allocator, module_output.items);
    }
    module_output.clearAndFree(allocator);

    // Plugin: renderChunk 훅 — 단일 파일 모드에서도 적용
    if (options.plugins.len > 0) {
        const runner = plugin_mod.PluginRunner.init(options.plugins);
        var own_ctx: plugin_mod.HookContext = .{};
        defer own_ctx.deinit();
        if (try runner.runRenderChunk(output.items, "bundle", allocator, options.hook_ctx orelse &own_ctx)) |result| {
            if (metafile) |file| file.render(output.items, result);
            output.clearRetainingCapacity();
            try output.appendSlice(allocator, result);
            allocator.free(result);
        }
    }

    // Public readiness starts only after every module/helper declaration has
    // been installed, just like the existing wrapped-entry bootstrap.
    if (single_deferred_exports.value) |value| try output.appendSlice(allocator, value);

    // 래핑된 엔트리 자동 호출. Metro `getAppendScripts` 와 동등하게
    // runBeforeMainModule은 entry 앞의 별도 `__r(N);`로 실행하고, entry 자체는 한 번만
    // outer `__zntc_guarded(...)`로 호출한다. entry dependency chain은 entry factory
    // 내부 nested require로 남아야 throw가 entry 평가를 중단한다.
    if (entry_idx) |ei| {
        for (sorted.items, 0..) |em, ei_idx| {
            if (em.index.toU32() == ei and em.wrap_kind.isWrapped()) {
                // The actual async public writer invokes this registered init
                // and propagates its promise; a second bootstrap is not needed.
                if (asyncEntryOwnsBootstrap(em, options)) break;
                if (results[ei_idx].entry_chain) |chain| {
                    if (!rbm_calls_emitted) {
                        try output.appendSlice(allocator, chain);
                    }
                }
                if (options.format == .cjs and em.wrap_kind == .cjs and options.output_exports != .none) {
                    // This is the actual entry's registered require identity,
                    // not its callback's lexical `module` parameter. The host
                    // output ABI consumes the factory result exactly once.
                    const id = em.require_symbol orelse return error.MissingWrapperSymbol;
                    const semantic = em.semantic orelse return error.MissingWrapperSymbol;
                    const raw = @backingInt(id);
                    if (raw >= semantic.symbols.items.len) return error.InvalidCjsEntryRequireIdentity;
                    const symbol = semantic.symbols.items[raw];
                    if (symbol.kind != .function_decl or symbol.synthetic_kind != .cjs_require or
                        !symbol.scope_id.isNone() or !symbol.origin_scope.isNone()) return error.InvalidCjsEntryRequireIdentity;
                    try output.appendSlice(allocator, cjsEntryExport(options));
                } else if (options.format == .esm and em.wrap_kind == .cjs and options.output_exports != .none and
                    !options.dev_mode and !em.shouldGuard(options.entry_error_guard))
                {
                    try output.appendSlice(allocator, cjsEntryExport(options));
                    if (metafile) |file| try file.addExport("default");
                }
                try appendGuardedModuleCall(&output, allocator, em, options, if (linker) |l| &l.rename_table else null);
                break;
            }
        }
        // 한 파일에 진입점이 여럿이면 나머지도 실행한다. 앞 진입점이 이미 불러왔다면 다시 돌지 않는다.
        for (sorted.items, 0..) |em, position| {
            if (!em.is_entry_point or em.is_emitted_chunk_entry or em.index.toU32() == ei or !em.wrap_kind.isWrapped()) continue;
            if (asyncEntryOwnsBootstrap(em, options)) continue;
            if (results[position].entry_chain) |chain| try output.appendSlice(allocator, chain);
            try appendGuardedModuleCall(&output, allocator, em, options, if (linker) |l| &l.rename_table else null);
        }
    }

    if (native_publication) |plan| {
        const publication = try plan.emitPublish(allocator);
        defer allocator.free(publication);
        try output.appendSlice(allocator, publication);
    }

    // 포맷별 epilogue
    if (options.outro_js) |outro| {
        try output.appendSlice(allocator, outro);
        if (outro.len > 0 and outro[outro.len - 1] != '\n') try output.append(allocator, '\n');
    }

    try emitFormatEpilogue(&output, allocator, options.format, ext_global_names_buf.items);

    const rewritten = try applyTextOptions(text_arena.allocator(), allocator, graph, options, &output, body_start);
    if (metafile) |file| if (rewritten) |result| file.rewrite(result.edits);
    if (metafile) |file| if (outer_scopes.levels != 0) {
        var edits: text_moves.TextEdits = .{};
        defer edits.deinit(allocator);
        try edits.replace(allocator, output.items, wrapper_at, 0, outer_scopes.names.items);
        try edits.replace(allocator, output.items, wrapper_at, 0, ";");
        file.rewrite(edits);
    };
    try outer_scopes.wrap(&output, wrapper_at);

    const legal_mode = options.legal_comments.resolveDefault(options.dev_mode);
    var legal = legal_comments.List.init(allocator);
    defer legal.deinit();
    for (sorted.items) |m| try legal.addModule(m);
    const legal_text = try legal.finish(allocator, &output, legal_mode);
    errdefer if (legal_text) |text| allocator.free(text);
    if (legal_text != null and legal_mode == .linked) try legal_comments.appendLink(allocator, &output, options.output_filename);

    // footer 삽입 (포맷별 epilogue 직후)
    if (options.footer_js) |footer| {
        try output.appendSlice(allocator, footer);
        try output.append(allocator, '\n');
    }

    concat_scope.end();

    // emit_sourcemap_finalize: 소스맵 V3 JSON 생성 (mapping VLQ 인코딩 + sources
    // 내용 첨부 + debugId 삽입) + 번들 끝의 sourceMappingURL 주석 추가.
    // Lazy 경로 (Issue #1727) 에서는 builder 상태만 확정하고 JSON 생성은 NAPI getter
    // 호출 시점으로 연기 — 본 sub-phase 가 실측상 0ms 로 수렴. builder 의 debug_id 및
    // 매핑 조정은 emit 단계에서 수행.
    var sm_finalize_scope = profile.begin(.emit_sourcemap_finalize);
    defer sm_finalize_scope.end();

    // The map lies next to the bundle, wherever both of them go.
    const output_name = std.fs.path.basename(options.output_filename);
    var sourcemap_json: ?[]const u8 = null;
    errdefer if (sourcemap_json) |json| allocator.free(json);
    if (bundle_sm) |*sm| {
        // 모듈 코드는 prologue 가 끝난 자리에서 시작한다.
        for (sm.mappings.items) |*mapping| {
            if (joins_helpers and mapping.generated_line == 0) mapping.generated_column -|= "var ".len;
            mapping.* = prologue.place(mapping.*);
        }

        // prologue를 가상 소스 "<runtime>"으로 매핑하고 polyfill은 별도 source로 매핑.
        // DevTools가 vendored 프레임을 ignoreList로 스킵 → 유저 코드 프레임을 노출.
        if (prologue_lines > 0) {
            const runtime_src_idx = try addIdentitySource(sm, "node_modules/.zntc/runtime.js", "// zntc bundle runtime (polyfills, helpers)\n", options.sourcemap.sources_content);
            try sm.addIgnoredSource(runtime_src_idx);

            // polyfill content 라인을 건너뛰며 runtime identity 매핑 추가.
            // polyfill_ranges는 삽입 순서가 곧 시작 라인 오름차순.
            var cursor: u32 = 0;
            for (polyfill_ranges.items) |r| {
                try addIdentityMappings(sm, runtime_src_idx, cursor, r.content_start_line - cursor, cursor);
                cursor = r.content_start_line + r.content_line_count;
            }
            if (cursor < prologue_lines) {
                try addIdentityMappings(sm, runtime_src_idx, cursor, prologue_lines - cursor, cursor);
            }

            for (polyfill_ranges.items) |r| {
                const src_idx = try addIdentitySource(sm, r.entry.path.?, r.entry.content, options.sourcemap.sources_content);
                try sm.addIgnoredSource(src_idx);
                try addIdentityMappings(sm, src_idx, r.content_start_line, r.content_line_count, 0);
            }
        }
        if (rewritten) |result| result.edits.moveAll(&sm.mappings);
    }

    if (options.line_limit > 0) {
        var wrap_breaks: std.ArrayList(line_wrap.WrapBreak) = .empty;
        defer wrap_breaks.deinit(allocator);
        try line_wrap.wrapLineLimit(&output, allocator, options.line_limit, &wrap_breaks);
        if (metafile) |file| file.wrap(wrap_breaks.items);
        if (bundle_sm) |*sm| {
            if (wrap_breaks.items.len > 0) {
                line_wrap.adjustMappingsForLineWraps(sm, wrap_breaks.items);
            }
        }
    }

    if (options.host) |host| if (output.items.len > 0) {
        var edits: text_moves.TextEdits = .{};
        defer edits.deinit(allocator);
        if (try host.rewrite(host.context, allocator, output.items, .bundle, &edits)) |host_text| {
            defer allocator.free(host_text);
            if (metafile) |file| file.rewrite(edits);
            output.clearRetainingCapacity();
            try output.appendSlice(allocator, host_text);
            if (bundle_sm) |*sm| {
                edits.moveAll(&sm.mappings);
                // The link to the map gets a line of its own.
                if (!std.mem.endsWith(u8, output.items, "\n")) try output.append(allocator, '\n');
            }
        }
    };

    // Sentry Debug ID (UUID v4) — sourcemap_debug_ids 활성화 시 생성
    var debug_id_buf: [36]u8 = undefined;
    const debug_id: ?[]const u8 = if (options.sourcemap.debug_ids) blk: {
        // 결정론적 debugId — **번들 내용**(output.items, sourceMappingURL/debugId 주석
        // 부착 직전) 해시 기반. 파일명 시드는 내용이 바뀌어도 같은 debugId 가 나와
        // Sentry 가 stale source map 으로 stack frame 을 잘못 매칭한다 → 내용으로 시드해야
        // reproducible(동일 입력→동일 id) + per-content uniqueness 둘 다 보장. io 불필요.
        SourceMap.generateUuidV4(&debug_id_buf, output.items);
        break :blk &debug_id_buf;
    } else null;

    if (bundle_sm) |*sm| {
        // debugId 설정 — bundle.js 의 `//# debugId=` 주석과 동일 UUID 를 builder 에 보관.
        // lazy 경로에서는 builder 가 emit 밖으로 이관되므로 내부 버퍼에 복사해 저장 (stack
        // `debug_id_buf` 의 수명은 emit 함수 스코프로 제한됨).
        if (debug_id) |did| sm.setDebugId(did);

        if (!options.sourcemap.lazy) {
            // function map: identity source(polyfill/runtime)는 null 패딩
            if (options.sourcemap.function_map and per_source_fn_maps.items.len > 0) {
                while (per_source_fn_maps.items.len < sm.sources.items.len) {
                    try per_source_fn_maps.append(allocator, null);
                }
                sourcemap_json = try sm.finishJSON(output_name, per_source_fn_maps.items);
            } else {
                sourcemap_json = try sm.finishJSON(output_name, null);
            }
        }
    }

    // 소스맵 참조 추가 — mode 별 분기 (#2152). 실제 부착 정책은
    // `SourceMap.appendSourceMappingURLComment` 가 통합 처리 (#2660).
    //
    // dev_mode 강제 linked: dev server 의 `/bundle.js.map` 라우트가 lazily serve (#1727).
    // - inline 이면 매 rebuild 마다 base64 인코딩 — HMR warm 100ms (#1747) 충돌.
    // - external 이면 DevTools 가 sourcemap fetch 안 함 → 디버깅 불가.
    // 따라서 dev_mode 에서는 사용자 mode 무시. production 빌드에서만 mode 가 의미.
    if (options.sourcemap.enable) {
        const effective_mode = if (options.dev_mode) SourceMap.SourceMapMode.linked else options.sourcemap.mode;
        try SourceMap.appendSourceMappingURLComment(&output, allocator, .{
            .mode = effective_mode,
            .output_filename = output_name,
            .prefix_slash = options.dev_mode,
            .inline_json = sourcemap_json,
        }, &sourcemap_json);
    }

    // debugId 주석 추가 (sourceMappingURL 뒤)
    if (debug_id) |did| {
        try output.appendSlice(allocator, "//# debugId=");
        try output.appendSlice(allocator, did);
        try output.append(allocator, '\n');
    }

    // emit Phase 3 의 per-module pending_diagnostics flush 가 worker 완료 순서로 append 되어
    // fatal_diagnostics 의 stderr 출현 순서가 비결정 (#3564). emit 종료 직전 stable sort 로 결정성 회복.
    if (linker) |l| {
        const linker_mut = @constCast(l);
        std.mem.sort(types.BundlerDiagnostic, linker_mut.fatal_diagnostics.items, {}, diagnosticLessThan);
    }

    // Lazy 경로: stack bundle_sm 을 heap 으로 얕은 복사. ArrayList items 포인터는 allocator 가
    // 소유하므로 payload 만 heap 으로 옮겨도 double-free 없음. flag 토글 후 본 함수 defer 는 skip.
    // 반드시 `toOwnedSlice` 성공 후 이관 — 실패 시 defer 가 원본 builder 를 정리.
    const output_slice = try output.toOwnedSlice(allocator);
    const module_codes_slice = if (dev_module_codes.items.len > 0) try dev_module_codes.toOwnedSlice(allocator) else null;
    const builder_to_return: ?*SourceMap.SourceMapBuilder = if (options.sourcemap.lazy and bundle_sm != null) blk: {
        const heap_sm = try bundle_sm.?.moveToHeap(allocator);
        bundle_sm_moved = true;
        break :blk heap_sm;
    } else null;
    return .{
        .output = output_slice,
        .module_delta = skip_bundle_concat,
        .sourcemap = sourcemap_json,
        .sourcemap_builder = builder_to_return,
        .module_codes = module_codes_slice,
        .legal_text = legal_text,
    };
}

// --- Dev mode utilities (emitter/dev.zig) ---
const dev = @import("dev.zig");
pub const addModuleMappings = dev.addModuleMappings;
pub const makeModuleId = dev.makeModuleId;

/// The code of the module with the check for uninitialized bindings, plus a statement that hands the
/// check to later updates. Null for every other module. It has no factory, so it is not registered.
pub fn allocPublishedTdz(allocator: std.mem.Allocator, linker: ?*const Linker, options: *const EmitOptions, module: *const Module, code: []const u8) !?[]const u8 {
    if (!options.useDevModuleRegistry()) return null;
    const linked = linker orelse return null;
    const builtin = linked.graph.lexical_tdz_builtin orelse return null;
    if (builtin.module_index != module.index) return null;
    const hmr_names = try linked.hmrRuntimeInternalNames();
    return try std.fmt.allocPrint(allocator, "{s}{s}.__tdz={s};\n", .{ code, hmr_names.global, tdzName(linked) orelse return null });
}

fn tdzName(linker: *const Linker) ?[]const u8 {
    const builtin = linker.graph.lexical_tdz_builtin orelse return null;
    const owner = linker.graph.getModule(builtin.module_index) orelse return null;
    if (owner.wrap_kind != .none) return null;
    return linker.rename_table.get(SymbolID.make(builtin.module_index, @backingInt(builtin.symbol_id))) orelse owner.symbolName(builtin.symbol_id);
}

/// Declares what the code of an update reads from the bundle: exports objects of other modules
/// (`Linker.allocDevExports`) and the check for uninitialized bindings. They are more variables
/// behind the aliases of `wrapDevModuleCode`. The code is final here, so it tells which ones it
/// reads, whoever wrote the reference.
pub const UpdateImports = struct {
    factories: ModuleScratch.FactoryNames = .{},
    by_name: std.StringHashMapUnmanaged(*const Module) = .empty,
    /// The wrapped modules by `Module.dev_number`.
    by_number: std.AutoHashMapUnmanaged(u32, *const Module) = .empty,
    /// What all of these names start with. Minified names have nothing in common.
    prefix: []const u8 = "$_",

    pub fn deinit(self: *UpdateImports, allocator: std.mem.Allocator) void {
        var names = self.by_name.keyIterator();
        while (names.next()) |name| allocator.free(name.*);
        self.by_name.deinit(allocator);
        self.by_number.deinit(allocator);
    }

    fn fill(self: *UpdateImports, allocator: std.mem.Allocator, linker: *const Linker) !void {
        if (self.by_number.count() > 0) return;
        for (0..linker.graph.moduleCount()) |index| {
            const module = linker.graph.getModule(ModuleIndex.fromUsize(index)) orelse continue;
            if (module.dev_number != 0 and module.wrap_kind != .none) try self.by_number.put(allocator, module.dev_number, module);
            if (!linker.readsThroughDevExports(module)) continue;
            const name = try module.allocExportsName(allocator, &linker.rename_table);
            errdefer allocator.free(name);
            if (!std.mem.startsWith(u8, name, self.prefix)) self.prefix = "";
            const entry = try self.by_name.getOrPut(allocator, name);
            if (entry.found_existing) allocator.free(name) else entry.value_ptr.* = module;
        }
    }

    pub fn declare(
        self: *UpdateImports,
        allocator: std.mem.Allocator,
        linker: ?*const Linker,
        module: *const Module,
        code: []const u8,
        /// `browser_worker_base` of the code, a variable of the file that the module comes from.
        address: ?[]const u8,
        hmr_names: rt_names.HmrRuntimeInternalNames,
    ) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        if (address) |name| if (reads(code, name))
            try out.writer.print(",{s}={s}.__zntc_make_hot.urls[\"{s}\"]||{s}.__zntc_url", .{ name, hmr_names.global, module.dev_id, hmr_names.global });
        const linked = linker orelse return out.toOwnedSlice();
        if (tdzName(linked)) |name| if (module.index != linked.graph.lexical_tdz_builtin.?.module_index and reads(code, name))
            try out.writer.print(",{s}={s}.__tdz", .{ name, hmr_names.global });
        // Minified code calls the helpers something else.
        const interop = try linked.currentEsmInteropRuntimeNames();
        for ([_][2][]const u8{
            .{ "__commonJS", try self.factories.cjsName(linked) },
            .{ "__esm", try self.factories.esmName(linked) },
            .{ "__defProp", interop.get(.def_prop) },
            .{ "__copyProps", interop.get(.copy_props) },
            .{ "__toESM", interop.get(.to_esm) },
            .{ "__toCommonJS", interop.get(.to_common_js) },
            .{ "__export", interop.get(.export_helper) },
        }) |helper| if (!std.mem.eql(u8, helper[0], helper[1]) and reads(code, helper[1]))
            try out.writer.print(",{s}={s}.{s}", .{ helper[1], hmr_names.global, helper[0] });
        // Split chunks read the exports objects from the registry itself.
        if (linked.code_splitting) return out.toOwnedSlice();
        try self.fill(allocator, linked);
        // The update may bring a module it reads, so the objects are looked up after all of them
        // are registered.
        var lookups: std.Io.Writer.Allocating = .init(allocator);
        defer lookups.deinit();
        var found: Reads = .{ .imports = self, .code = code };
        defer found.seen.deinit(allocator);
        while (try found.next(allocator)) |read| {
            if (read.owner == module) continue;
            try out.writer.print(",{s}", .{read.name});
            try lookups.writer.print("{s}={s}[\"{s}\"].exports;", .{ read.name, hmr_names.modules, read.owner.dev_id });
        }
        // The bundle can come from an earlier server, so the numbers of the code are only good
        // together with this table.
        var started: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        defer started.deinit(allocator);
        for ([_][]const u8{ hmr_names.module_function, hmr_names.run_module }) |name| try self.collectCalls(allocator, code, name, &started);
        if (started.count() > 0) {
            try out.writer.print(",{s}={s}.fn({{", .{ hmr_names.module_function, hmr_names.make_hot });
            for (started.keys(), 0..) |number, i| {
                if (i > 0) try out.writer.writeByte(',');
                try out.writer.print("{d}:", .{number});
                try std.json.Stringify.value(self.by_number.get(number).?.dev_id, .{}, &out.writer);
            }
            try out.writer.print("}}),{s}={s}.run({s})", .{ hmr_names.run_module, hmr_names.make_hot, hmr_names.module_function });
        }
        if (lookups.written().len > 0) try out.writer.print(";{s}.link(function(){{{s}}})", .{ hmr_names.make_hot, lookups.written() });
        return out.toOwnedSlice();
    }

    /// Adds the numbers that `code` calls `name` with.
    fn collectCalls(self: *const UpdateImports, allocator: std.mem.Allocator, code: []const u8, name: []const u8, numbers: *std.AutoArrayHashMapUnmanaged(u32, void)) !void {
        var at: usize = 0;
        while (find(code, at, name)) |start| {
            at = start + name.len;
            if (at == code.len or code[at] != '(') continue;
            const end = std.mem.indexOfScalarPos(u8, code, at, ')') orelse return;
            const number = std.fmt.parseInt(u32, code[at + 1 .. end], 10) catch continue;
            if (self.by_number.contains(number)) try numbers.put(allocator, number, {});
        }
    }

    /// The first line of a function around a module of the bundle, which the caller closes with
    /// `});`, or null for a CommonJS module that reads no exports object. Hermes compiles a bundle
    /// in development piece by piece, and every piece costs time for all variables around it. So a
    /// module sees only its own and the exports objects it reads, which
    /// `__zntc_make_hot.scope` keeps by the numbers of their modules.
    fn allocScope(
        self: *UpdateImports,
        allocator: std.mem.Allocator,
        linker: *const Linker,
        module: *const Module,
        code: []const u8,
        make_hot: []const u8,
    ) !?[]const u8 {
        try self.fill(allocator, linker);
        var numbers: std.ArrayList(u8) = .empty;
        defer numbers.deinit(allocator);
        var names: std.ArrayList(u8) = .empty;
        defer names.deinit(allocator);
        var found: Reads = .{ .imports = self, .code = code };
        defer found.seen.deinit(allocator);
        while (try found.next(allocator)) |read| {
            const comma = if (names.items.len > 0) "," else "";
            try numbers.print(allocator, "{s}{d}", .{ comma, read.owner.dev_number });
            try names.print(allocator, "{s}{s}", .{ comma, read.name });
        }
        if (names.items.len == 0 and module.wrap_kind == .cjs) return null;
        return try std.fmt.allocPrint(allocator, "{s}.scope([{s}], function({s}) {{\n", .{ make_hot, numbers.items, names.items });
    }

    /// The exports objects of the bundle that `code` reads, each once.
    const Reads = struct {
        imports: *const UpdateImports,
        code: []const u8,
        at: usize = 0,
        seen: std.AutoHashMapUnmanaged(*const Module, void) = .empty,

        fn next(self: *Reads, allocator: std.mem.Allocator) !?struct { name: []const u8, owner: *const Module } {
            while (true) {
                const prefix = self.imports.prefix;
                const start = if (prefix.len > 0)
                    find(self.code, self.at, prefix) orelse return null
                else for (self.code[self.at..], self.at..) |byte, i| {
                    if (isNameByte(byte)) break i;
                } else return null;
                var end = start + prefix.len;
                while (end < self.code.len and isNameByte(self.code[end])) end += 1;
                self.at = end;
                if (start > 0 and isNameByte(self.code[start - 1])) continue;
                const owner = self.imports.by_name.get(self.code[start..end]) orelse continue;
                if ((try self.seen.getOrPut(allocator, owner)).found_existing) continue;
                return .{ .name = self.code[start..end], .owner = owner };
            }
        }
    };

    fn reads(code: []const u8, name: []const u8) bool {
        var at: usize = 0;
        while (find(code, at, name)) |start| {
            at = start + name.len;
            if ((start == 0 or !isNameByte(code[start - 1])) and (at == code.len or !isNameByte(code[at]))) return true;
        }
        return false;
    }

    /// `std.mem.indexOfPos` for a name in code. Every module is searched, so this looks for a rare
    /// letter of the name, which takes one comparison for many bytes of code at a time.
    fn find(code: []const u8, from: usize, name: []const u8) ?usize {
        const rare = std.mem.indexOfAny(u8, name, "zqxjkvw") orelse 0;
        var at = from + rare;
        while (std.mem.indexOfScalarPos(u8, code, at, name[rare])) |found| {
            if (std.mem.startsWith(u8, code[found - rare ..], name)) return found - rare;
            at = found + 1;
        }
        return null;
    }

    fn isNameByte(byte: u8) bool {
        return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$' or byte >= 0x80;
    }

    test find {
        const code = "exports_a; xexports_b; exports";
        try std.testing.expectEqual(@as(?usize, 0), find(code, 0, "exports_"));
        try std.testing.expectEqual(@as(?usize, 12), find(code, 1, "exports_"));
        try std.testing.expectEqual(@as(?usize, null), find(code, 13, "exports_"));
        try std.testing.expectEqual(@as(?usize, null), find(code, code.len + 1, "exports_"));
        try std.testing.expectEqual(@as(?usize, 9), find(code, 0, ";"));
    }
};

/// Ends what `UpdateImports.allocScope` began for the code from `at` on. Only the calls at the end
/// of the bundle use the name of a wrapper.
fn closeScope(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    linker: *const Linker,
    module: *const Module,
    at: usize,
    in_function: bool,
    is_called: bool,
) !void {
    const names = &linker.rename_table;
    const wrapper = (if (module.wrap_kind == .cjs) module.getRequireName(names) else module.getInitName(names)) orelse
        return error.MissingWrapperSymbol;
    if (!in_function) {
        if (!is_called) outer_scope.blankAssignment(output.items[at..], wrapper);
        return;
    }
    if (module.getExportsName(names)) |name| outer_scope.blankObject(output.items[at..], name);
    if (output.items[output.items.len - 1] != '\n') try output.append(allocator, '\n');
    try output.appendSlice(allocator, "});\n");
    if (is_called) try output.print(allocator, "var {s} = {s}[\"{s}\"].fn;\n", .{ wrapper, linker.currentHmrRuntimeInternalNames().modules, module.dev_id });
}

/// What `import.meta.hot` of `module` becomes. It learns the IDs of its imports if it may accept
/// updates of them.
pub fn hotCall(allocator: std.mem.Allocator, options: *const EmitOptions, linker: ?*const Linker, module: *const Module, make_hot: []const u8) !?[]const u8 {
    if (!options.dev_mode or module.dev_id.len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(allocator);
    const w = &out.writer;
    try w.print("{s}(\"{s}\"", .{ make_hot, module.dev_id });
    if (linker) |l| if (std.mem.indexOf(u8, module.source, "accept") != null) {
        try w.writeAll(",{");
        for (module.import_records) |record| {
            const target = l.graph.getModule(record.resolved) orelse continue;
            if (target.dev_id.len == 0) continue;
            try std.json.Stringify.value(record.specifier, .{}, w);
            try w.writeByte(':');
            try std.json.Stringify.value(target.dev_id, .{}, w);
            try w.writeByte(',');
        }
        try w.writeByte('}');
    };
    try w.writeByte(')');
    return out.written();
}

/// Whether updates are evaluated on their own.
pub fn hasDevUrl(options: *const EmitOptions) bool {
    return options.dev_mode and options.collect_module_codes and !options.code_splitting and options.platform == .browser;
}

/// What `import.meta.url` becomes where updates are evaluated on their own: the runtime keeps the
/// address. A split chunk refers to its files from its own folder, so it needs its own address.
pub fn devUrl(allocator: std.mem.Allocator, options: *const EmitOptions, hmr_names: rt_names.HmrRuntimeInternalNames) !?[]const u8 {
    if (!hasDevUrl(options)) return null;
    return try std.fmt.allocPrint(allocator, "{s}.__zntc_url", .{hmr_names.global});
}

/// The lines that `wrapDevModuleCode` puts before a module.
const hmr_preamble_lines = 3;

/// dev HMR per-module code wrap: IIFE + 런타임 헬퍼 로컬 alias.
/// `__zntc_apply_update` 가 eval 하는 단위. 단일 번들(emitWithTreeShaking)과
/// split(chunks.emitChunks)이 *동일* 형식을 쓰도록 공유한다 (HMR client 호환).
/// `with_source_url=true` 면 끝에 `//# sourceURL=<mod_id>` 를 덧붙여 DevTools 가
/// 익명 eval(VM:1) 대신 모듈 경로로 표시하게 한다. IIFE 끝 뒤라 preamble 오프셋 무관.
pub fn wrapDevModuleCode(
    allocator: std.mem.Allocator,
    code: []const u8,
    mod_id: []const u8,
    /// `UpdateImports.declare` for the module.
    imports: []const u8,
    with_source_url: bool,
    hmr_names: rt_names.HmrRuntimeInternalNames,
) ![]const u8 {
    var source_url_buf: []const u8 = "";
    defer if (source_url_buf.len > 0) allocator.free(source_url_buf);
    if (with_source_url) {
        source_url_buf = try std.fmt.allocPrint(allocator, "//# sourceURL={s}\n", .{mod_id});
    }
    return std.mem.concat(allocator, u8, &.{
        "(function(){\n",
        // HMR update 는 (0,eval) 로 *글로벌 스코프* 에서 평가된다. 번들이 ESM(`type="module"`)
        // 이면 번들의 `var __zntc_g` 가 모듈-로컬이라 eval 스코프에서 안 보인다 → 아래 alias 와
        // 컴포넌트 FR save/restore 의 `__zntc_g.X` 가 ReferenceError → reload fallback. self-contained
        // 하게 __zntc_g 를 여기서 globalThis 로 재결정한다(IIFE 번들이면 동일 globalThis 라 무해).
        "var ",
        hmr_names.global,
        "=typeof globalThis!==\"undefined\"?globalThis:typeof global!==\"undefined\"?global:typeof window!==\"undefined\"?window:this;\n",
        "var __esm=",
        hmr_names.global,
        ".__esm,__export=",
        hmr_names.global,
        ".__export,__commonJS=",
        hmr_names.global,
        ".__commonJS,__defProp=",
        hmr_names.global,
        ".__defProp,__toESM=",
        hmr_names.global,
        ".__toESM,__toCommonJS=",
        hmr_names.global,
        ".__toCommonJS,__copyProps=",
        hmr_names.global,
        ".__copyProps,",
        hmr_names.modules,
        "=",
        hmr_names.global,
        ".__zntc_modules,",
        hmr_names.make_hot,
        "=",
        hmr_names.global,
        ".__zntc_make_hot,",
        hmr_names.resolve_refresh,
        "=",
        hmr_names.global,
        ".__zntc_resolveRefresh||function(){return null},",
        hmr_names.refresh_boundary,
        "=",
        hmr_names.global,
        ".__zntc_isReactRefreshBoundary,",
        hmr_names.enqueue_update,
        "=",
        hmr_names.global,
        ".__zntc_enqueueUpdate,",
        hmr_names.reload,
        "=",
        hmr_names.global,
        ".__zntc_reload",
        imports,
        ";\n",
        code,
        "\n})();\n",
        source_url_buf,
    });
}

/// 소스맵 sources 배열에 사용할 경로를 반환.
/// RN 플랫폼은 Metro 호환 절대 경로, 다른 플랫폼은 root_dir 기준 상대 경로.
/// Whether a module's code is emitted where it may run in sloppy mode while its
/// source is strict: non-ESM outputs concatenate it into a sloppy function body,
/// and dev HMR re-evaluates it through indirect eval. Block function
/// declarations are then lowered to block-scoped `let` (#5454). Targets without
/// `let` are left unchanged.
pub fn lowersStrictBlockFunctions(options: *const EmitOptions, module: *const Module) bool {
    if (options.format == .esm and !options.dev_mode) return false;
    if (options.unsupported.block_scoping) return false;
    const sem = module.semantic orelse return false;
    if (sem.scopes.len == 0) return false;
    return sem.scopes[0].is_strict;
}

pub fn sourcemapSourcePath(path: []const u8, options: *const EmitOptions) []const u8 {
    if (options.platform == .react_native) return path;
    return makeModuleId(path, options.root_dir);
}

/// require.context: emit 직전에 매치 모듈의 init-call 참조를 linker 로 계산.
/// dev 단일번들은 기존 `__zntc_modules` HMR 경로 유지(refs 비움 → codegen fallback).
/// code_splitting / production 단일번들은 `__zntc_modules`(dev 전용)를 못 쓰므로
/// 같은 청크/번들 내 wrapped 매치 모듈을 `(init_X(),__toCommonJS(exports_X))` 로 직접
/// 참조한다(issue #4039 + production require.context). 매치 모듈은 finalize Pass 3b 가
/// 항상 wrap → init_X/exports_X 존재. arena 할당이라 별도 free 불요.
pub fn requireContextInitRefs(
    arena_alloc: std.mem.Allocator,
    module: *const Module,
    linker: ?*const Linker,
    options: *const EmitOptions,
) ![]const []const ?[]const u8 {
    if (options.dev_mode and !options.code_splitting) return &.{};
    const l = linker orelse return &.{};
    var any = false;
    for (module.import_records) |rec| {
        if (rec.kind == .require_context) {
            any = true;
            break;
        }
    }
    if (!any) return &.{};
    const refs = arena_alloc.alloc([]const ?[]const u8, module.import_records.len) catch return &.{};
    for (module.import_records, 0..) |rec, ri| {
        if (rec.kind != .require_context or rec.context_resolved_paths.len == 0) {
            refs[ri] = &.{};
            continue;
        }
        const per = arena_alloc.alloc(?[]const u8, rec.context_resolved_paths.len) catch {
            refs[ri] = &.{};
            continue;
        };
        for (rec.context_resolved_paths, 0..) |abs_opt, mi| {
            per[mi] = null;
            const abs = abs_opt orelse continue;
            const tgt_idx = l.graph.path_to_module.get(abs) orelse continue;
            const tgt = l.graph.getModule(tgt_idx) orelse continue;
            // metadata.zig 의 require lowering 과 동일 dispatch — wrap_kind 별 참조 형태.
            // .cjs 모듈은 init_X/exports_X 가 없고 require_X 만 있으므로 `require_X()`.
            // .esm 모듈은 `(init_X(), <toCommonJS>(exports_X))` (minify 시 `$tC`).
            switch (tgt.wrap_kind) {
                .cjs => {
                    const req_name = try tgt.allocRequireName(arena_alloc, &l.rename_table);
                    per[mi] = std.fmt.allocPrint(arena_alloc, "{s}()", .{req_name}) catch null;
                },
                .esm => {
                    const init_name = try tgt.allocInitName(arena_alloc, &l.rename_table);
                    const exp_name = try tgt.allocExportsName(arena_alloc, &l.rename_table);
                    const to_cjs = try l.esmInteropRuntimeHelperName(.to_common_js);
                    per[mi] = std.fmt.allocPrint(arena_alloc, "({s}(),{s}({s}))", .{ init_name, to_cjs, exp_name }) catch null;
                },
                // .none = wrap 누락(force-wrap 실패 등) → null 로 두면 codegen 이
                // __zntc_modules fallback(dev) 또는 throw stub. 정상 경로는 Pass 3b 가 wrap.
                .none => per[mi] = null,
            }
        }
        refs[ri] = per;
    }
    return refs;
}

/// Whether nothing of a file is in the output. What it passes on is read from the file that has it, so
/// nobody reads the names and namespace objects that writing it would ask for.
pub fn writesNothing(
    graph: *const @import("../graph/graph.zig").ModuleGraph,
    module: *const Module,
    options: *const EmitOptions,
    shaker: ?*const Reachability,
    is_entry: bool,
) bool {
    if (shaker == null) return false;
    if (is_entry or module.is_entry_point) return false;
    if (options.dev_mode or options.preserve_modules) return false;
    if (module.wrap_kind != .none) return false;
    if (module.uses_top_level_await or module.is_context_dep) return false;
    if (module.cycle_group != 0) return false;
    if (module.side_effects or module.has_own_code) return false;
    if (module.legal_comments.len != 0) return false;
    if (module.ast == null) return false;
    if (module.import_records.len == 0 or module.export_bindings.len == 0) return false;

    for (module.import_records) |rec| {
        if (rec.kind != .re_export and rec.kind != .static_import and rec.kind != .side_effect) return false;
        if (rec.is_external or rec.resolved == .none) return false;
    }

    // The variable of a namespace whose names are only known when it runs is in the file that imports it.
    const known = @import("../chunk/chunk.zig").hasKnownExports;
    for (module.import_bindings) |binding| {
        if (binding.kind == .namespace and (binding.import_record_index >= module.import_records.len or
            !known(graph, module.import_records[binding.import_record_index].resolved, 0))) return false;
        // helper marker binding (JSX runtime / runtime helper import) 이 있으면 단순
        // re-export barrel 이 아니다 — elide 대상에서 제외.
        if (binding.is_helper) return false;
    }

    for (module.export_bindings) |binding| {
        if (binding.kind == .local) continue;
        const rec_idx = binding.import_record_index orelse return false;
        if (rec_idx >= module.import_records.len) return false;
        if (binding.kind == .re_export_namespace and !known(graph, module.import_records[rec_idx].resolved, 0)) return false;
    }

    return true;
}

// --- Chunks functions (emitter/chunks.zig) ---
const chunks = @import("chunks.zig");
pub const emitChunks = chunks.emitChunks;
pub const emitChunksWithIo = chunks.emitChunksWithIo;
pub const HostTransform = chunks.HostTransform;
pub const emitChunksWithHost = chunks.emitChunksWithHost;
pub const needsPreservedDefaultFacadeGuard = chunks.needsPreservedDefaultFacadeGuard;
pub const contentHash = chunks.contentHash;
pub const applyNamingPattern = chunks.applyNamingPattern;
pub const applyNamingPatternWithDir = chunks.applyNamingPatternWithDir;
const computeAllUsedNames = chunks.computeAllUsedNames;

/// JS 예약어이거나 유효한 식별자가 아니면 프로퍼티 키에 따옴표가 필요.
pub fn needsPropertyQuote(name: []const u8) bool {
    if (name.len == 0) return true;
    // JS 예약어 중 export 이름으로 자주 등장하는 것만 체크
    const reserved = [_][]const u8{
        "default", "class",      "function", "var",    "let",    "const",
        "if",      "else",       "for",      "while",  "do",     "switch",
        "case",    "break",      "continue", "return", "throw",  "try",
        "catch",   "finally",    "new",      "delete", "typeof", "void",
        "in",      "instanceof", "this",     "with",   "yield",  "await",
        "import",  "export",     "extends",  "super",  "enum",
    };
    for (reserved) |kw| {
        if (std.mem.eql(u8, name, kw)) return true;
    }
    // 첫 문자가 숫자이거나 특수문자이면 따옴표 필요
    if (name[0] >= '0' and name[0] <= '9') return true;
    if (name[0] != '_' and name[0] != '$' and !(name[0] >= 'a' and name[0] <= 'z') and !(name[0] >= 'A' and name[0] <= 'Z')) return true;
    return false;
}

/// 들여쓰기를 적용하여 텍스트를 ArrayList에 추가. 줄바꿈 뒤에 탭을 삽입.
/// Resolve the late-emitted TLA wait from the binding identity captured during
/// transformation. The generated `await` is outside the AST, so the identity
/// record also checks its source node, SymbolId, and ScopeId against the final
/// module semantic graph before selecting the linked name.
pub fn resolveTlaPromiseName(module: *const Module, linker: ?*const Linker) ?[]const u8 {
    const reference = module.tla_promise_reference orelse return null;
    const ast = &(module.ast orelse return null);
    const binding_raw = reference.binding_node_index;
    if (@as(usize, binding_raw) >= ast.nodes.items.len or !module.matchesTlaPromiseReference(binding_raw)) return null;
    const binding = ast.nodes.items[binding_raw];
    if (binding.tag != .binding_identifier) return null;

    const symbol_raw = @backingInt(reference.symbol_id);
    const source_name = ast.getText(binding.data.string_ref);
    if (linker) |l| {
        const linked_id = SymbolID.make(module.index, symbol_raw);
        if (l.rename_table.get(linked_id)) |renamed| return renamed;
    }
    return source_name;
}

pub const ReadinessAllProvider = struct {
    module: *const Module,
    binding: *const @import("../symbol/binding_scanner.zig").ExportBinding,
    local_name: []const u8,
};

pub const NativeAsyncModuleFactoryProvider = struct {
    module: *const Module,
    binding: *const @import("../symbol/binding_scanner.zig").ExportBinding,
    local_name: []const u8,
};

/// Resolve only the exact runtime export installed by the graph's demand
/// producer. A source spelling or a second module cannot replace this owner.
pub fn checkedNativeAsyncModuleFactory(graph: *const ModuleGraph, linker: *const Linker) !NativeAsyncModuleFactoryProvider {
    const known = graph.native_async_module_factory orelse return error.MissingNativeAsyncModuleFactory;
    return checkedNativeAsyncModuleExport(graph, linker, known, "__nativeAsyncModule");
}

pub fn checkedNativeAsyncModuleAcquire(graph: *const ModuleGraph, linker: *const Linker) !NativeAsyncModuleFactoryProvider {
    const known = graph.native_async_module_acquire orelse return error.MissingNativeAsyncModuleFactory;
    return checkedNativeAsyncModuleExport(graph, linker, known, "__nativeAcquire");
}

pub fn checkedNativeAsyncModuleDispose(graph: *const ModuleGraph, linker: *const Linker) !NativeAsyncModuleFactoryProvider {
    const known = graph.native_async_module_dispose orelse return error.MissingNativeAsyncModuleFactory;
    return checkedNativeAsyncModuleExport(graph, linker, known, "__nativeDispose");
}

pub fn checkedNativeAsyncModuleNamespace(graph: *const ModuleGraph, linker: *const Linker) !NativeAsyncModuleFactoryProvider {
    const known = graph.native_async_module_namespace orelse return error.MissingNativeAsyncModuleFactory;
    return checkedNativeAsyncModuleExport(graph, linker, known, "__nativeNamespace");
}

fn checkedNativeAsyncModuleExport(graph: *const ModuleGraph, linker: *const Linker, known: @import("../graph/graph.zig").TlaReadinessAll, expected_name: []const u8) !NativeAsyncModuleFactoryProvider {
    const module = graph.getModule(known.module_index) orelse return error.InvalidNativeAsyncModuleFactory;
    const semantic = module.semantic orelse return error.InvalidNativeAsyncModuleFactory;
    const origin = module.runtime_helper_source orelse return error.InvalidNativeAsyncModuleFactory;
    if (known.owner_token == .unassigned or semantic.owner_token != known.owner_token or
        origin.catalog != .native_async_module or
        !@import("../../../runtime_helper_modules.zig").matchesConstructedSource(origin, graph.helper_plugin_opts, module.source) or
        module.wrap_kind != .none or module.self_uses_top_level_await or module.dependencies.items.len != 0 or
        linker.getModule(known.module_index.toU32()) != module or known.export_index >= module.export_bindings.len or
        @backingInt(known.symbol_id) >= semantic.symbols.items.len) return error.InvalidNativeAsyncModuleFactory;
    const binding = &module.export_bindings[known.export_index];
    if (module.exportBindingSemanticIndex(binding.*) != @as(?u32, @backingInt(known.symbol_id)) or
        !std.mem.eql(u8, binding.exported_name, expected_name) or
        semantic.symbols.items[@backingInt(known.symbol_id)].kind != .variable_var) return error.InvalidNativeAsyncModuleFactory;
    const local = linker.getCanonicalForExport(binding.*, known.module_index.toU32()) orelse return error.InvalidNativeAsyncModuleFactory;
    return .{ .module = module, .binding = binding, .local_name = local };
}

/// Read only the helper export captured by the graph's real demand producer.
/// This accessor cannot find a replacement SID from a spelling or another module.
pub fn checkedReadinessAllProvider(graph: *const ModuleGraph, linker: *const Linker) !ReadinessAllProvider {
    const known = graph.tla_readiness_all orelse return error.MissingTlaReadinessHelper;
    const module = graph.getModule(known.module_index) orelse return error.InvalidTlaReadinessHelper;
    const semantic = module.semantic orelse return error.InvalidTlaReadinessHelper;
    if (known.owner_token == .unassigned or semantic.owner_token != known.owner_token or
        linker.getModule(known.module_index.toU32()) != module or known.export_index >= module.export_bindings.len or
        @backingInt(known.symbol_id) >= semantic.symbols.items.len) return error.InvalidTlaReadinessHelper;
    const binding = &module.export_bindings[known.export_index];
    if (module.exportBindingSemanticIndex(binding.*) != @as(?u32, @backingInt(known.symbol_id)) or
        !std.mem.eql(u8, binding.exported_name, "__tlaReadyAll") or
        semantic.symbols.items[@backingInt(known.symbol_id)].kind != .function_decl) return error.InvalidTlaReadinessHelper;
    const local = linker.getCanonicalForExport(binding.*, known.module_index.toU32()) orelse return error.InvalidTlaReadinessHelper;
    return .{ .module = module, .binding = binding, .local_name = local };
}

pub fn readyEntryMarkerName(allocator: std.mem.Allocator, entries: []const LinkingMetadata.FinalExportEntry, cjs: bool, mode: @import("../types.zig").OutputExports, linker: ?*const Linker) !?[]const u8 {
    if (!try entry_exports.readyNamespaceNeedsMarker(allocator, entries, cjs, mode)) return null;
    const owner = linker orelse return error.MissingAsyncEntryMarkerIdentity;
    return try owner.esmInteropRuntimeHelperName(.def_prop);
}

pub fn asyncEntryOwnsBootstrap(module: *const Module, options: *const EmitOptions) bool {
    return options.format != .esm and options.transform_options_base.tla_entry_exports_awaited and
        module.wrap_kind == .esm and module.export_bindings.len > 0 and
        (module.uses_top_level_await or module.in_async_cone or module.tla_iife_stmt != null) and
        !(options.format == .cjs and options.output_exports == .none);
}

/// 번들러가 만든 줄만 들여쓴다. 사용자 코드에는 쓸 수 없다: 템플릿 리터럴의 값이 바뀐다.
pub fn appendIndented(wrapped: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    for (text) |c| {
        try wrapped.append(allocator, c);
        if (c == '\n') try wrapped.append(allocator, '\t');
    }
}

/// 모듈의 wrap_kind에 따라 require_xxx() 또는 init_xxx() 호출 코드를 생성한다.
/// run-before-main, 엔트리 자동 호출, star export init 등에서 공용.
pub fn appendModuleCall(output: *std.ArrayList(u8), allocator: std.mem.Allocator, mod: anytype, rename_tbl: ?*const RenameTable) !void {
    return appendModuleCallAwaiting(output, allocator, mod, rename_tbl, true);
}

/// `allow_await`: whether a top-level `await` may precede the call. A target
/// without top-level await starts an async module's init without waiting —
/// its async factory still runs its awaits (#5570).
fn appendModuleCallAwaiting(output: *std.ArrayList(u8), allocator: std.mem.Allocator, mod: anytype, rename_tbl: ?*const RenameTable, allow_await: bool) !void {
    if (!mod.wrap_kind.isWrapped()) return;
    const call_name = if (mod.wrap_kind == .cjs)
        try mod.allocRequireName(allocator, rename_tbl)
    else
        try mod.allocInitName(allocator, rename_tbl);
    defer allocator.free(call_name);
    if (allow_await and mod.wrap_kind != .cjs and mod.uses_top_level_await) {
        try output.appendSlice(allocator, "await ");
    }
    try output.appendSlice(allocator, call_name);
    try output.appendSlice(allocator, "();\n");
}

/// `entry_error_guard` 활성 시 init 호출을 `__zntc_guarded(callName)` 패턴으로 emit.
/// helper (`__zntc_guarded`) 는 prologue 에 주입되어 outermost 호출만 실제 wrap.
/// 비활성 시 기존 `appendModuleCall` 와 동등.
/// TLA (`uses_top_level_await`) 인 경우 `await` 가 lambda 안에 들어가야 하므로 wrap 안 함.
pub fn appendGuardedModuleCall(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    mod: anytype,
    options: *const EmitOptions,
    rename_tbl: ?*const RenameTable,
) !void {
    if (!mod.shouldGuard(options.entry_error_guard)) {
        try appendModuleCallAwaiting(output, allocator, mod, rename_tbl, !options.unsupported.top_level_await);
        return;
    }
    const call_name = if (mod.wrap_kind == .cjs)
        try mod.allocRequireName(allocator, rename_tbl)
    else
        try mod.allocInitName(allocator, rename_tbl);
    defer allocator.free(call_name);
    // guard helper 에 함수 식별자만 전달. helper 가 fn() 호출.
    try output.appendSlice(allocator, options.guardFunctionName());
    try output.append(allocator, '(');
    try output.appendSlice(allocator, call_name);
    try output.appendSlice(allocator, ");\n");
}

/// What stands in front of the call of a CommonJS entry, so that the file has its value.
pub fn cjsEntryExport(options: *const EmitOptions) []const u8 {
    if (options.format == .esm) return "export default ";
    // The complete value of a CommonJS module is its default export.
    if (options.output_exports == .named) return "Object.defineProperty(exports, \"__esModule\", {value: true});\nexports.default = ";
    return "module.exports = ";
}

/// run-before-main 모듈의 호출 코드를 output에 추가한다.
/// `entry_error_guard` 활성 시 각 rbm 호출도 `__zntc_guarded(...)` 로 wrap —
/// Metro `getAppendScripts` 가 `runBeforeMainModule` 의 각 path 마다 별도
/// `__r(N);` (= guardedLoadModule outer 호출) 을 emit 하는 것과 동등.
pub fn appendRunBeforeMainCalls(output: *std.ArrayList(u8), allocator: std.mem.Allocator, graph: *const @import("../graph/graph.zig").ModuleGraph, run_before_main: []const []const u8, options: *const EmitOptions, rename_tbl: ?*const RenameTable) !void {
    for (run_before_main) |rbm_path| {
        const rbm = graph.findModuleByPath(rbm_path) orelse continue;
        try appendGuardedModuleCall(output, allocator, rbm, options, rename_tbl);
    }
}

pub fn collectRunBeforeMainClosure(allocator: std.mem.Allocator, graph: *const ModuleGraph, run_before_main: []const []const u8) !std.DynamicBitSet {
    var closure = try std.DynamicBitSet.initEmpty(allocator, graph.moduleCount());
    errdefer closure.deinit();
    for (run_before_main) |rbm_path| {
        const rbm = graph.findModuleByPath(rbm_path) orelse continue;
        try markRunBeforeMainClosure(graph, rbm.index, &closure);
    }
    return closure;
}

fn markRunBeforeMainClosure(graph: *const ModuleGraph, index: ModuleIndex, closure: *std.DynamicBitSet) !void {
    if (index.isNone()) return;
    const i = index.toUsize();
    if (i >= closure.capacity()) return;
    if (closure.isSet(i)) return;
    closure.set(i);

    const module = graph.getModule(index) orelse return;
    for (module.import_records) |rec| {
        if (rec.resolved.isNone()) continue;
        switch (rec.kind) {
            .static_import, .side_effect, .re_export, .require => try markRunBeforeMainClosure(graph, rec.resolved, closure),
            else => {},
        }
    }
}

/// `out` 의 마지막 statement 가 `var ... ;` 로 끝나고 `next` 가 `var ` 로 시작하면
/// `joinVarDeclaration` 이 둘을 한 선언으로 합칠 수 있다. caller 의 minify path 에서 두 곳
/// (M5 module-to-module, M8 helper-to-module) 공유.
fn joinsVarDeclaration(out: []const u8, next: []const u8) bool {
    return std.mem.endsWith(u8, out, ";") and std.mem.startsWith(u8, next, "var ");
}

/// `;var ` 를 `,` 로 합친다 — `;` 를 in-place mutate + `next` 의 `"var "` prefix skip.
fn joinVarDeclaration(out: *std.ArrayList(u8), allocator: std.mem.Allocator, next: []const u8) !void {
    out.items[out.items.len - 1] = ',';
    try out.appendSlice(allocator, next["var ".len..]);
}

pub fn isRunBeforeMainPath(path: []const u8, run_before_main: []const []const u8) bool {
    for (run_before_main) |rbm_path| {
        if (std.mem.eql(u8, path, rbm_path)) return true;
    }
    return false;
}

fn findLastRunBeforeMainPosition(sorted: []const *const Module, closure: *const std.DynamicBitSet) ?usize {
    var last: ?usize = null;
    for (sorted, 0..) |m, i| {
        const module_idx = m.index.toUsize();
        if (module_idx < closure.capacity() and closure.isSet(module_idx)) last = i;
    }
    return last;
}

pub fn shouldInsertRunBeforeMainBefore(position: usize, insert_after_pos: ?usize) bool {
    return if (insert_after_pos) |last| position > last else true;
}

/// A CommonJS module that a scope-hoisted ESM module imports runs where it is
/// imported (Node, esbuild, rolldown): `import './a'; import c from './c.cjs';
/// import './b'` logs a1 c b1. The importer's own `var c = require_c()` sits
/// in its region, after b's, so the output calls `require_c();` right before
/// the next hoisted module that runs after c (#5666). The factory caches its
/// exports: the importer's later call returns them.
pub const EarlyCjsInit = struct {
    /// `exec_index` of the CommonJS module.
    slot: u32,
    importer_exec: u32,
    target: *const Module,

    fn lessThan(_: void, a: EarlyCjsInit, b: EarlyCjsInit) bool {
        return if (a.slot != b.slot) a.slot < b.slot else a.importer_exec < b.importer_exec;
    }

    // Only a trailing group of calls can be left to the next module's
    // preamble. If it imports A, but B must run before that preamble, an
    // earlier A must run before B too. Each slot is consumed just once.
    fn takeBefore(pending: *[]const EarlyCjsInit, next: u32) []const EarlyCjsInit {
        const entries = pending.*;
        var emit_count: usize = 0;
        for (entries, 0..) |entry, i| {
            if (entry.slot >= next) break;
            pending.* = entries[i + 1 ..];
            if (next < entry.importer_exec) emit_count = i + 1;
        }
        return entries[0..emit_count];
    }
};

/// The CommonJS modules `importer` evaluates through its static imports.
/// `in_output` limits them to modules emitted in the same output (a chunk):
/// only there is `require_x` the factory's own name.
pub fn collectEarlyCjsInits(
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    linker: ?*const Linker,
    importer: *const Module,
    in_output: ?*const std.DynamicBitSet,
    out: *std.ArrayList(EarlyCjsInit),
) !void {
    const l = linker orelse return;
    // RN inlineRequires defers requires to their use sites on purpose; the dev
    // registry resolves CommonJS through module ids.
    if (l.inline_requires or l.useDevModuleRegistry()) return;
    if (importer.wrap_kind != .none) return;
    for (importer.import_records) |rec| {
        if (!rec.kind.isEagerEvalDependency() or rec.resolved.isNone()) continue;
        const target = graph.getModule(rec.resolved) orelse continue;
        if (target.wrap_kind != .cjs or target.exec_index >= importer.exec_index) continue;
        if (l.tree_shaker_active and !target.is_included) continue;
        if (in_output) |set| {
            const ti = target.index.toUsize();
            if (ti >= set.capacity() or !set.isSet(ti)) continue;
        }
        try out.append(allocator, .{ .slot = target.exec_index, .importer_exec = importer.exec_index, .target = target });
    }
}

/// Orders the calls. A module runs once, so only its first importer counts: that one calls it
/// again in its own region, and the exports are there for all others.
pub fn sortEarlyCjsInits(entries: *std.ArrayList(EarlyCjsInit)) void {
    std.mem.sort(EarlyCjsInit, entries.items, {}, EarlyCjsInit.lessThan);
    var kept: usize = 0;
    for (entries.items) |entry| {
        if (kept > 0 and entries.items[kept - 1].target == entry.target) continue;
        entries.items[kept] = entry;
        kept += 1;
    }
    entries.shrinkRetainingCapacity(kept);
}

/// Emits the pending `require_x();` calls whose CommonJS module runs before
/// the hoisted module `next` (and whose importer comes later).
pub fn appendEarlyCjsInitsBefore(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    pending: *[]const EarlyCjsInit,
    next: *const Module,
    linker: ?*const Linker,
    minify_whitespace: bool,
) !void {
    if (next.wrap_kind != .none) return;
    const l = linker orelse return;
    for (EarlyCjsInit.takeBefore(pending, next.exec_index)) |entry| {
        if (entry.importer_exec < next.exec_index) continue;
        const name = entry.target.getRequireName(&l.rename_table) orelse continue;
        try output.appendSlice(allocator, name);
        try output.appendSlice(allocator, if (minify_whitespace) "();" else "();\n");
    }
}

test "early CommonJS initialization preserves import position and earliest importer" {
    const a = std.testing.allocator;
    var files: [5]Module = undefined; // Only identities are needed for scheduling.
    var entries: std.ArrayList(EarlyCjsInit) = .empty;
    defer entries.deinit(a);
    try entries.appendSlice(a, &.{
        .{ .slot = 6, .importer_exec = 11, .target = &files[3] },
        .{ .slot = 1, .importer_exec = 10, .target = &files[0] },
        .{ .slot = 2, .importer_exec = 8, .target = &files[1] },
        .{ .slot = 3, .importer_exec = 7, .target = &files[2] },
        .{ .slot = 1, .importer_exec = 2, .target = &files[0] },
        .{ .slot = 7, .importer_exec = 9, .target = &files[4] },
    });
    sortEarlyCjsInits(&entries);
    var pending: []const EarlyCjsInit = entries.items;
    try std.testing.expectEqual(5, pending.len);
    // The first importer has already handled slot 1. Slot 2 is not due yet.
    try std.testing.expectEqual(0, EarlyCjsInit.takeBefore(&pending, 2).len);
    try std.testing.expectEqual(4, pending.len);
    const pair = EarlyCjsInit.takeBefore(&pending, 5);
    try std.testing.expectEqual(2, pair.len);
    try std.testing.expect(pair[0].target == &files[1]);
    try std.testing.expect(pair[1].target == &files[2]);
    try std.testing.expectEqual(0, EarlyCjsInit.takeBefore(&pending, 6).len);
    const last = EarlyCjsInit.takeBefore(&pending, 9);
    try std.testing.expectEqual(1, last.len);
    try std.testing.expect(last[0].target == &files[3]);
    try std.testing.expectEqual(0, pending.len);
}

test "early CommonJS initialization runs once before later ESM effects in both emitters" {
    try checkEarlyCjsOrder(true);
    try checkEarlyCjsOrder(false);
}

fn checkEarlyCjsOrder(comptime between: bool) !void {
    const helper = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helper.writeFile(tmp.dir, "entry.mjs",
        \\import './first.mjs';
        \\import a from './a.cjs';
        \\import b from './b.cjs';
    ++ (if (between) "\nimport './between.mjs';\n" else "\n") ++
        \\import './later.mjs';
        \\console.log(a + b);
    );
    try helper.writeFile(tmp.dir, "first.mjs", "console.log('first');");
    try helper.writeFile(tmp.dir, "a.cjs", "console.log('a'); module.exports = 1;");
    try helper.writeFile(tmp.dir, "b.cjs", "console.log('b'); module.exports = 2;");
    try helper.writeFile(tmp.dir, "between.mjs", "console.log('between');");
    try helper.writeFile(tmp.dir, "later.mjs", "import a from './a.cjs'; console.log('later', a);");
    const entry = try helper.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    for ([_]bool{ false, true }) |split| {
        var bundled: helper.GraphBundle = undefined;
        const code = try bundled.build(.{ .entry_points = &.{entry}, .format = .esm, .code_splitting = split });
        defer bundled.deinit();
        const output = if (split) blk: {
            const files = bundled.result.outputs orelse return error.MissingOutput;
            try std.testing.expectEqual(1, files.len);
            break :blk files[0].contents;
        } else code;
        try helper.expectOutputRuntime(output, if (between) "first\na\nb\nbetween\nlater 1\n3\n" else "first\na\nb\nlater 1\n3\n");
    }
}

/// 한 워커가 sorted_items[lo..hi) 모듈을 순차 emit 해 각자의 results[i] 슬롯에 쓴다(#4007 —
/// 0.16 Io.Group per-task dispatch 비용 amortize). hit_mask 는 read-only, results 슬롯은
/// 인덱스별 독립 → 호출자(emitWithTreeShaking)가 [0,total) 를 청크로 나눠 호출해도 race 없음.
/// 출력 순서는 이후 exec_index 합류라 dispatch 단위와 무관(determinism #3564 불변).
fn emitRangeThread(
    allocator: std.mem.Allocator,
    sorted_items: []const *const Module,
    options: *const EmitOptions,
    linker: ?*const Linker,
    entry_idx: ?u32,
    used_names_list: []const chunks.UsedNamesEntry,
    hit_mask: []const bool,
    shaker: ?*const Reachability,
    results: []CompiledModule,
    emit_errors: []?anyerror,
    holder_reservations: *@import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations,
    lo: usize,
    hi: usize,
) void {
    var scratch = ModuleScratch.init(allocator);
    defer scratch.deinit();
    var i = lo;
    while (i < hi) : (i += 1) {
        if (hit_mask[i]) continue;
        const m = sorted_items[i];
        const is_entry = if (entry_idx) |ei| m.index.toU32() == ei else false;
        const used_names: ?[]const []const u8 = if (used_names_list[i].all_used) null else used_names_list[i].names;
        results[i].code = emitModuleWithHolderReservations(allocator, &scratch, m, options, linker, is_entry, used_names, shaker, &results[i].helpers, &results[i].mappings, .{ .items = &results[i].names }, &results[i].fn_map_json, &results[i].entry_chain, &results[i].exports_object, &results[i].shared_ns_decls, holder_reservations) catch |err| blk: {
            emit_errors[i] = err;
            break :blk null;
        };
    }
}

/// 단일 모듈을 Transformer → Codegen 파이프라인으로 처리.
/// 모듈별 arena에 AST가 보존되어 있으므로 재파싱 불필요.
/// emitChunks에서도 사용하므로 pub으로 노출.
pub fn emitModule(
    allocator: std.mem.Allocator,
    module: *const Module,
    options: *const EmitOptions,
    linker: ?*const Linker,
    is_entry: bool,
    used_export_names: ?[]const []const u8,
    shaker: ?*const Reachability,
    helpers_out: ?*RuntimeHelpers,
    mappings_out: ?*?[]const SourceMap.Mapping,
    names_out: ?*[]const []const u8,
    fn_map_json_out: ?*?[]const u8,
    entry_chain_out: ?*?[]const u8,
    shared_ns_decls_out: ?*[]const CompiledModule.SharedNsDecl,
) !?[]const u8 {
    var scratch = ModuleScratch.init(allocator);
    defer scratch.deinit();
    return emitModuleWithHolderReservations(allocator, &scratch, module, options, linker, is_entry, used_export_names, shaker, helpers_out, mappings_out, if (names_out) |out| .{ .items = out } else null, fn_map_json_out, entry_chain_out, null, shared_ns_decls_out, null);
}

/// Ordinary chunk bodies are consumed once. A serial join runs before the
/// next scratch reset. Parallel workers instead transfer a single allocation
/// containing the code, points and identifiers. Wrappers and compiled caches
/// retain their individual allocations.
pub const ChunkBody = struct {
    storage: union(enum) {
        individual,
        borrowed,
        owned: []align(@alignOf([]const u8)) u8,
    } = .individual,
    codegen_line: bool = false,

    pub fn publish(
        self: *ChunkBody,
        allocator: std.mem.Allocator,
        borrow: bool,
        code: []const u8,
        sm: *const SourceMap.SourceMapBuilder,
        maps_out: *?[]const SourceMap.Mapping,
        names_out: *[]const []const u8,
    ) ![]const u8 {
        const points = sm.mappings.items;
        const names = sm.names.items;
        // Codegen uses a single source, and addMapping has already coalesced
        // equal coordinates. Carry this fact only for unchanged sorted lines.
        const single_line = sm.is_sorted and sm.last_gen_line == 0;
        if (borrow) {
            self.* = .{ .storage = .borrowed, .codegen_line = single_line };
            if (points.len != 0) maps_out.* = points;
            names_out.* = names;
            return code;
        }

        // Allocate in descending alignment order, so no padding is needed.
        comptime std.debug.assert(@alignOf([]const u8) >= @alignOf(SourceMap.Mapping));
        var size = std.math.add(usize, std.mem.sliceAsBytes(names).len, std.mem.sliceAsBytes(points).len) catch return error.OutOfMemory;
        size = std.math.add(usize, size, code.len) catch return error.OutOfMemory;
        for (names) |name| size = std.math.add(usize, size, name.len) catch return error.OutOfMemory;
        const bytes = try allocator.alignedAlloc(u8, .of([]const u8), size);
        errdefer allocator.free(bytes);
        var buffer = std.heap.FixedBufferAllocator.init(bytes);
        const a = buffer.allocator();
        const dst = try a.alloc([]const u8, names.len);
        const copied = try a.dupe(SourceMap.Mapping, points);
        const text = try a.dupe(u8, code);
        for (dst, names) |*out, name| out.* = try a.dupe(u8, name);
        self.* = .{ .storage = .{ .owned = bytes }, .codegen_line = single_line };
        if (copied.len != 0) maps_out.* = copied;
        names_out.* = dst;
        return text;
    }
};

/// Chunk workers hand all the original names of a module to one consumer.
/// The compiled cache and public emitModule callers still own individual names.
pub const ModuleNameOutput = struct {
    items: *[]const []const u8,
    storage: ?*?[]const u8 = null,
    chunk: ?*ChunkBody = null,
    borrow: bool = false,

    pub fn copy(self: ModuleNameOutput, allocator: std.mem.Allocator, names: []const []const u8) !void {
        if (names.len == 0) return;
        const dst = try allocator.alloc([]const u8, names.len);
        errdefer allocator.free(dst);
        if (self.storage) |storage| {
            var size: usize = 0;
            for (names) |name| size = std.math.add(usize, size, name.len) catch return error.OutOfMemory;
            const bytes = try allocator.alloc(u8, size);
            var pos: usize = 0;
            for (names, dst) |name, *out| {
                const part = bytes[pos..][0..name.len];
                @memcpy(part, name);
                out.* = part;
                pos += name.len;
            }
            storage.* = bytes;
        } else {
            var filled: usize = 0;
            errdefer for (dst[0..filled]) |name| allocator.free(name);
            for (names, dst) |name, *out| {
                out.* = try allocator.dupe(u8, name);
                filled += 1;
            }
        }
        self.items.* = dst;
    }
};

pub fn emitModuleWithHolderReservations(
    allocator: std.mem.Allocator,
    scratch: *ModuleScratch,
    module: *const Module,
    input_options: *const EmitOptions,
    linker: ?*const Linker,
    is_entry: bool,
    used_export_names: ?[]const []const u8,
    shaker: ?*const Reachability,
    helpers_out: ?*RuntimeHelpers,
    mappings_out: ?*?[]const SourceMap.Mapping,
    names_out: ?ModuleNameOutput,
    fn_map_json_out: ?*?[]const u8,
    entry_chain_out: ?*?[]const u8,
    exports_object_out: ?*?unused_exports.ExportsObject,
    shared_ns_decls_out: ?*[]const CompiledModule.SharedNsDecl,
    holder_reservations: ?*@import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations,
) !?[]const u8 {
    var selected_options = input_options.*;
    if (input_options.format == .cjs) if (linker) |active| {
        if (try emitter_runtime.pmInternalNamedProvider(active.graph, module))
            selected_options.output_exports = .named;
    };

    if (input_options.deferred_module_exports) |contexts| {
        const index = module.index.toU32();
        if (index >= contexts.len or contexts[index].module_index != index) return error.InvalidAsyncEntryExportContext;
        if (contexts[index].internal_module) selected_options.defer_async_entry_exports = &contexts[index];
    }
    const options = &selected_options;
    // Disabled 모듈 (platform=browser에서 Node 빌트인): 빈 __commonJS wrapper 출력.
    // esbuild 호환: var require_X = __commonJS({ "(disabled)"(exports, module) {} });
    if (module.is_disabled) {
        const factory_name = if (linker) |l|
            try scratch.factories.cjsName(l)
        else if (options.minify_whitespace)
            rt.NAMES.CJS_FACTORY_MIN
        else
            "__commonJS";
        const rename_table = if (linker) |l| &l.rename_table else null;
        return cjs_wrap.emitDisabledModuleWithFactoryName(
            allocator,
            module,
            options.minify_whitespace,
            cjs_wrap.WrapperSyntax.from(options),
            factory_name,
            rename_table,
        );
    }

    // Asset 모듈: JSON 모듈과 동일한 패턴으로 출력.
    // source에 값 표현식이 저장되어 있고, var asset_X = <source>; 형태로 출력.
    if (module.loader.isAsset() and module.source.len > 0) {
        if (module.loader == .binary) {
            if (helpers_out) |h| h.to_binary = true;
        }
        const factory_name = if (linker) |l|
            try scratch.factories.cjsName(l)
        else if (options.minify_whitespace)
            rt.NAMES.CJS_FACTORY_MIN
        else
            "__commonJS";
        var to_binary_name = rt_names.helperName("__toBinary", options.minify_whitespace);
        if (module.loader == .binary) {
            if (linker) |l| to_binary_name = try l.toBinaryRuntimeName();
        }
        const rename_table = if (linker) |l| &l.rename_table else null;
        return cjs_wrap.emitAssetModuleWithRuntimeNames(allocator, module, options, factory_name, to_binary_name, rename_table);
    }

    const ast = &(module.ast orelse return null);

    const arena_alloc = scratch.beginModule();

    // Transformer: TS 타입 스트리핑, define 치환, decorator 변환, JSX lowering 등
    // JSX lowering: 번들 모드에서 Transformer가 jsx_element → call_expression 변환.
    // classic: React.createElement() 호출, automatic: _jsx/_jsxs/_jsxDEV 호출.
    // graph.zig의 synthetic import가 automatic 모드 바인딩을 처리.
    const jsx_active = ast.has_jsx;
    const package_path = @import("../../../util/package_path.zig");
    const is_user_code = !package_path.isUnderNodeModules(module.path);
    const apply_refresh = options.react_refresh and is_user_code;
    const builtin = @import("../../../transformer/plugins/builtin.zig");
    // worklet 변환은 react-native/@react-native 코어만 제외, 나머지 node_modules는 포함
    // (reanimated/worklets 내부에도 "worklet" 디렉티브가 있으므로)
    const exclude_worklet = options.worklet_transform and package_path.isReactNativeCore(module.path);
    const merged_plugins = builtin.collect(.{
        .worklet = options.worklet_transform and !exclude_worklet,
    }, options.plugins, arena_alloc) catch return error.OutOfMemory;

    // #1961 PR 1f: bundler 가 채운 transform_options_base 를 시작점으로 per-module
    // override 만 추가. graph.runTransformerPrePass 와 동일 매핑 — drift 자동 방지.
    var transform_opts = options.transform_options_base;
    if (transform_opts.hotDefine(module.source)) |define| transform_opts.define = define;
    transform_opts.host_names = module.hostNames(transform_opts.host_names);
    transform_opts.react_refresh = apply_refresh;
    transform_opts.plugins = merged_plugins;
    transform_opts.jsx_transform = jsx_active;
    transform_opts.jsx_filename = module.path;
    // emit 단계 transformer 는 helper import emit 안 함 — graph pre-pass 가 이미 처리.
    transform_opts.emit_runtime_helper_imports = false;

    // graph pre-pass 가 이미 transform 한 ast 는 다시 transform 하지 않는다 (#1961 PR 1d).
    // transform_cache 가 set 이면 ast.transformed_root 도 set 인 invariant.
    var transformer = if (module.transform_cache != null) blk: {
        std.debug.assert(ast.transformed_root != null);
        // Folding, joined declarations, short private names and annotations of calls are written
        // into the tree. A dev build does none of that, so it prints the shared tree itself.
        const changes_tree = !options.dev_mode or options.minify_syntax or options.minify_identifiers or
            options.transform_options_base.ignore_annotations or options.pure.len > 0;
        if (!changes_tree) break :blk try Transformer.initBorrow(arena_alloc, ast, transform_opts);
        const own_ast = try arena_alloc.create(@TypeOf(ast.*));
        own_ast.* = try ast.cloneForOutput(arena_alloc);
        break :blk try Transformer.initBorrow(arena_alloc, own_ast, transform_opts);
    } else try Transformer.init(arena_alloc, ast, transform_opts);
    // Borrowed cache entries can outlive this build. Attach only to a private clone.
    if (module.transform_cache == null) {
        if (linker) |l| transformer.ast.trace = &l.graph.runtime.trace;
    }
    // #1961: graph parse 단계의 transformer pre-pass 결과가 있으면 hydrate.
    // transformer.transform() 은 ast.transformed_root 가 set 이면 즉시 cached root 반환 →
    // emit 단계에서 동일 transform 재실행 없이 graph 단계의 결과를 그대로 사용.
    if (module.transform_cache) |cache| {
        transformer.runtime_helpers = cache.runtime_helpers;
        if (cache.symbol_ids.len > 0) {
            transformer.symbol_ids.appendSlice(arena_alloc, cache.symbol_ids) catch return error.OutOfMemory;
        }
        if (module.semantic) |*sem| {
            transformer.symbols = sem.symbols.items;
            transformer.references = sem.references;
            // A cached AST still belongs to its actual semantic scope domain.
            // Emit-time editors must inherit that domain before their first
            // mutation, just as the uncached hydration path does below.
            transformer.scopes = sem.scopes;
            transformer.scope_maps = sem.scope_maps;
            transformer.scope_owner_map = sem.scope_owner_map;
            transformer.node_scope_provenance = sem.node_scope_provenance;
            transformer.class_self_symbol_map = sem.class_self_symbol_map;
            transformer.unresolved_references = &sem.unresolved_references;
        }
    } else if (module.semantic) |*sem| {
        // legacy 경로: graph pre-pass 미실행 (asset/disabled/JSON 등). semantic 만 hydrate.
        transformer.initSymbolIds(sem.symbol_ids) catch return error.OutOfMemory;
        transformer.symbols = sem.symbols.items;
        transformer.references = sem.references;
        transformer.scopes = sem.scopes;
        transformer.scope_maps = sem.scope_maps;
        transformer.scope_owner_map = sem.scope_owner_map;
        transformer.node_scope_provenance = sem.node_scope_provenance;
        transformer.class_self_symbol_map = sem.class_self_symbol_map;
        transformer.unresolved_references = &sem.unresolved_references;
    }
    // jsxDEV source info 계산용 line offsets
    transformer.line_offsets = module.line_offsets;
    const root = transformer.transform() catch |err| {
        const failure = transformer.failure orelse return err;
        const l = @constCast(linker orelse return err);
        const message = try failure.message(l.allocator);
        l.diagnostics_mutex.lock();
        defer l.diagnostics_mutex.unlock();
        try l.fatal_diagnostics.append(l.allocator, .{
            .code = .parse_error,
            .severity = .@"error",
            .message = message,
            .file_path = module.path,
            .span = failure.span orelse .{ .start = 0, .end = 0 },
            .step = .emit,
        });
        return null;
    };
    if (transformer.unsupported_class_heritage_eval_span != null) {
        if (linker) |l| for (l.graph.diagnostics.items) |diagnostic| {
            if (diagnostic.code == .class_heritage_eval and diagnostic.severity == .@"error" and std.mem.eql(u8, diagnostic.file_path, module.path)) return null;
        };
        return error.ClassHeritageEval;
    }
    if (transformer.unsupported_loop_dynamic_scope_span != null) {
        if (linker) |l| {
            for (l.graph.diagnostics.items) |diagnostic| {
                if (diagnostic.code == .loop_dynamic_scope and
                    diagnostic.severity == .@"error" and
                    std.mem.eql(u8, diagnostic.file_path, module.path)) return null;
            }
        }
        return error.LoopDynamicScope;
    }
    if (transformer.unsupported_generator_native_lexical) |finding| {
        const code: types.BundlerDiagnostic.ErrorCode = if (finding.reason == .across_resume) .generator_native_lexical_resume else .generator_native_lexical_nesting;
        if (linker) |l| for (l.graph.diagnostics.items) |diagnostic| {
            if (diagnostic.code == code and diagnostic.severity == .@"error" and std.mem.eql(u8, diagnostic.file_path, module.path)) return null;
        };
        if (finding.reason == .across_resume) return error.GeneratorNativeLexicalResume;
        return error.GeneratorNativeLexicalNesting;
    }
    if (transformer.unsupported_arrow_private_scope_span != null) {
        if (linker) |l| {
            for (l.graph.diagnostics.items) |diagnostic| {
                if (diagnostic.code == .arrow_private_dynamic_scope and
                    diagnostic.severity == .@"error" and
                    std.mem.eql(u8, diagnostic.file_path, module.path)) return null;
            }
        }
        return error.ArrowPrivateDynamicScope;
    }
    // Public callers normally diagnose this during graph prepass. Keep the
    // direct/legacy emitter path fail-closed when it transforms an AST itself.
    if (transformer.used_unsupported_static_initializer_dynamic_scope) {
        // A prepass error must survive as a structured bundle diagnostic.
        // Skip only this already-failed module; an unrelated diagnostic or a
        // warning cannot authorize silently omitting its code.
        if (linker) |l| {
            for (l.graph.diagnostics.items) |diagnostic| {
                if (diagnostic.code == .static_initializer_dynamic_scope and
                    diagnostic.severity == .@"error" and
                    std.mem.eql(u8, diagnostic.file_path, module.path)) return null;
            }
        }
        return error.StaticInitializerDynamicScope;
    }
    if (options.transform_options_base.ignore_annotations) {
        purity.clearPureCallFlags(transformer.ast);
    } else {
        purity.markUserPureCalls(transformer.ast, options.pure);
        // Cross-module @__NO_SIDE_EFFECTS__ 전파: import 한 함수가 원본 모듈에서 no_side_effects 로
        // 선언되었으면 현재 모듈의 해당 호출에 is_pure 를 설정한다. 아래 minify pass 가 결과를 쓰지
        // 않는 호출을 지우므로 그 앞에서 한다. dev_mode 에선 그 pass 를 건너뛰어 표시할 이유가 없다.
        if (linker) |l| if (!options.dev_mode) {
            const symbol_ids = if (transformer.symbol_ids.items.len > 0) transformer.symbol_ids.items else if (module.semantic) |sem| sem.symbol_ids else &.{};
            _ = try @import("../tree_shaking/cross_module_purity.zig").mark(l, l.graph, module, transformer.ast, symbol_ids, arena_alloc);
        };
    }

    // AST constant folding + dead branch DCE — --minify 여부와 무관하게 항상 실행(#1552).
    // minify.zig는 실제로는 const fold / if DCE / logical short-circuit 전용 — 식별자
    // mangling/주석 제거 같은 compression 은 없다. `--define`으로 치환된 상수 비교
    // (`"production" === "production"`)나 `if (false)` dead branch를 bundle 기본 모드에서도
    // 접어야 rolldown/esbuild와 동등한 DCE 효과를 낸다.
    //
    // Dead store (#1644 PR1): semantic 정보가 있을 때만 unused declaration 제거 활성.
    // tree-shaker 가 top-level export 미사용은 이미 커버하지만, 함수 내부 local 은 여기서 처리.
    //
    // **dev_mode 예외**: HMR rebuild 체감 우선 — minify pass 전체 skip. fold/dead-store/
    // inline 은 출력 품질 개선이지 correctness 가 아니라 런타임 의미 동일. Metro 가
    // dev 에서 아무 minify 안 하는 것과 동일한 trade-off.
    if (!options.dev_mode) {
        const minify_mod = @import("../../../transformer/minify.zig");
        var ctx: minify_mod.MinifyCtx = if (module.semantic != null)
            minify_mod.MinifyCtx.fromSemantic(&module.semantic.?, transformer.symbol_ids.items, options.minify_syntax)
        else
            .empty;
        // codegen/mangler 도 `transformer.symbol_ids` 를 읽으므로(override_syms → md.symbol_ids)
        // alias inline 의 symbol_id 갱신이 전파됨. 동일 backing 의 mutable view.
        ctx.symbol_ids_mut = transformer.symbol_ids.items;
        ctx.dead_toplevel_audit = options.dead_toplevel_audit;
        // module-level dead store elide: tree-shaker active + 모듈이 *user-declared pure*
        // (package.json `"sideEffects": false`) 일 때만 허용. rolldown 의
        // `DeterminedSideEffects::UserDefined(false)` 와 동일 게이트 — user 가 명시한
        // "drop 가능" 신호가 있을 때만 정밀 DCE 적용. mobx/rxjs/lodash 등 라이브러리는
        // 거의 모두 이 신호를 가지고 있어 mobx 4KB cascade-dead 회수 경로 활성화.
        ctx.allow_top_level_dead = (shaker != null) and module.isUserDeclaredPure();
        ctx.preserve_inferred_names = !options.minify_identifiers or options.keep_names;
        // prepass minify (#3267 N-step4) 가 dead branch 안 ref 감산을 마쳤다면 그 결과를
        // hydrate — 그렇지 않으면 emitter minify 의 fold pass 는 이미 fold 된 stmt 를
        // 다시 fold 못 하고 ref 감산도 일어나지 않아 cascade dead binding 이 인식되지 않는다.
        // ctx.ref_deltas 는 minify 안에서 in-place 갱신되어야 하므로 mutable 복사본을 만든다
        // (cache 의 backing 은 parse_arena 소유 → 직접 mutate 위험).
        // 길이 동일성 검사는 resyncAfterAstMutation 가 symbol 수를 변경했을 때 stale
        // delta 가 잘못된 인덱스 매핑되지 않도록 가드 — 드물지만 hydrate skip 이 안전.
        if (module.transform_cache) |cache| {
            if (cache.ref_deltas.len > 0 and ctx.hasSemantic() and cache.ref_deltas.len == ctx.symbols.len) {
                if (arena_alloc.dupe(u32, cache.ref_deltas)) |buf| {
                    ctx.ref_deltas = buf;
                } else |_| {}
            }
        }
        minify_mod.minifyForOutput(transformer.ast, ctx, arena_alloc, root);
    }

    // 런타임 헬퍼 사용 추적: transformer가 설정한 플래그를 out parameter로 전달
    // packed struct(u32)이므로 bitwise OR로 한번에 합친다
    if (helpers_out) |h| {
        h.* = @bitCast(@as(u64, @bitCast(h.*)) | @as(u64, @bitCast(transformer.runtime_helpers)));
    }

    // Linker 메타데이터 생성 (있으면) — ast 기준으로 구축
    var metadata: ?LinkingMetadata = null;
    defer if (metadata) |*m| m.deinit();
    var native_default_self_preamble: []const u8 = "";

    if (linker) |l| {
        const native_self_owner: ?*const Module = if (options.native_self_default_import) |capability| blk: {
            if (!options.preserve_modules or options.format != .esm or module.wrap_kind != .none or
                capability.owner != module or capability.emitted == null or capability.quoted_specifier.len < 2)
                return error.InvalidDefaultNameProducer;
            break :blk module;
        } else null;
        // transformer가 생성한 symbol_ids (있으면 우선 사용)
        const override_syms: ?[]const ?u32 = if (transformer.symbol_ids.items.len > 0)
            transformer.symbol_ids.items
        else
            null;
        // ast 기준으로 skip_nodes 구축 (transformer 이후이므로 노드 인덱스가 ast와 일치)
        var md = try l.buildMetadataForAstWithHolderReservations(
            transformer.ast,
            module.index.toU32(),
            is_entry,
            override_syms,
            l.format,
            // (#4587 [3]) storage rename 은 output.exports 가 named 모드일 때만 — codegen
            // `.pm_cjs_storage`·끝-skip·소비자 게이트와 동일 값.
            (options.output_exports == .auto or options.output_exports == .named) and
                !(options.preserve_modules and options.format == .cjs),
            holder_reservations,
            native_self_owner,
        );
        errdefer md.deinit();
        // transformer가 전파한 symbol_ids를 메타데이터에 설정
        if (override_syms) |syms| {
            md.symbol_ids = syms;
        }
        try @import("../../../transformer/module_lexical_initialization.zig").projectNativeDefaultFunction(&transformer, &md);
        if (md.native_default_function) |native| if (native.needs_local_binding) {
            const capability = options.native_self_default_import orelse return error.InvalidDefaultNameProducer;
            const existing = l.getConsumerImportTarget(module.index.toU32(), "default");
            const already_imported = if (existing) |target|
                target.role == .binding and std.mem.eql(u8, target.text, md.default_export_name)
            else
                false;
            if (!already_imported) {
                if (!try @import("../linking/identifier_name.zig").isBindingName(arena_alloc, md.default_export_name, Linker.isReservedName))
                    return error.InvalidDefaultNameProducer;
                native_default_self_preamble = try std.fmt.allocPrint(arena_alloc, "import{{default as {s}}}from{s};\n", .{ md.default_export_name, capability.quoted_specifier });
            }
        };
        // #1791 IIFE unresolved build-time diag 를 linker 의 공용 `fatal_diagnostics`
        // 로 소유권 이전. mutex 는 공용 리스트의 append 만 보호 — `md.pending_diagnostics`
        // 자체는 per-module 이라 경쟁 없음. `@constCast` 는 `ns_cache_mutex` (linker.zig:1877)
        // 와 동일 관행. free 후 필드를 비워 md.deinit 의 double-free 방지.
        if (md.pending_diagnostics.len > 0) {
            const linker_mut = @constCast(l);
            linker_mut.diagnostics_mutex.lock();
            defer linker_mut.diagnostics_mutex.unlock();
            for (md.pending_diagnostics) |d| {
                try linker_mut.fatal_diagnostics.append(l.allocator, d);
            }
            l.allocator.free(md.pending_diagnostics);
            md.pending_diagnostics = &.{};
        }
        if (shared_ns_decls_out) |out| {
            out.* = try l.collectSharedNamespaceDecls(allocator, &md);
        }
        // statement-level tree-shaking: StmtInfo 기반 도달성 분석으로 미사용 statement 제거.
        // rolldown 방식: 심볼 인덱스로 추적하여 linker rename 후에도 정확한 판정.
        //
        // **dev_mode 예외**: HMR rebuild 체감 우선. 미사용 statement 를 skip_nodes 로
        // 마킹하는 것은 출력 크기 최적화지 correctness 가 아니다 — 포함해도 런타임 의미 동일.
        // dev 번들은 크기 허용, speed 우선 (Metro/esbuild 관습).
        if (!options.dev_mode) {
            var overwrites: dead_store.Overwrites = .{};
            // ESM 모듈(.none scope-hoisted, .esm wrapper) 또는 ESM 출력 번들에서는
            // 아래 statement-shake 게이트가 wrap_kind != .esm 경로만 타기 때문에
            // 함수 body 안 dead-store 가 누락된다. ESM 경로는 top-level write 를
            // 보존해야 하므로 (export let x; x = ...) 함수 body 만 별도 패스로 처리.
            if ((module.wrap_kind == .esm or options.format == .esm) and options.minify_syntax) {
                if (module.semantic) |sem| {
                    dead_store.markDeadOverwrittenFunctionBodiesOnly(
                        arena_alloc,
                        &overwrites,
                        transformer.ast,
                        md.symbol_ids,
                        sem.references,
                        sem.symbols.items,
                        sem.scopes,
                        &sem.unresolved_references,
                        &md.skip_nodes,
                        module,
                    ) catch {};
                }
            }
            // Which statements are needed is decided once, by the shaker: it drops the imports that only
            // the others use. A helper is written as a whole, its readers are not all known there.
            const decided = if (shaker) |s| module.wrap_kind != .cjs and s.getModuleStmtInfos(module.index.toU32()) != null and
                !@import("../../../runtime_helper_modules.zig").isVirtualId(module.path) else false;
            if (used_export_names orelse if (decided) @as([]const []const u8, &.{}) else null) |names| {
                if (!is_entry or shaker != null) {
                    stmt_shake: {
                        const sem = module.semantic orelse {
                            statement_shaker.markUnusedStatements(
                                arena_alloc,
                                transformer.ast,
                                root,
                                names,
                                &md.skip_nodes,
                                null,
                            ) catch {};
                            break :stmt_shake;
                        };
                        const sym_ids: []const ?u32 = if (transformer.symbol_ids.items.len > 0)
                            transformer.symbol_ids.items
                        else
                            sem.symbol_ids;

                        // 크로스-모듈 BFS 결과: tree-shaker의 reachable_stmts로 skip_nodes 설정
                        const mod_idx: u32 = module.index.toU32();
                        if (shaker) |s| {
                            if (s.getModuleStmtInfos(mod_idx)) |ts_infos| {
                                // 변환 후 AST의 program statement list에서 span 매칭
                                const new_root = transformer.ast.getNode(root);
                                if (new_root.tag == .program and new_root.data.list.len > 0) {
                                    const new_list = new_root.data.list;
                                    if (new_list.start + new_list.len <= transformer.ast.extra_data.items.len) {
                                        const new_stmt_indices = transformer.ast.extra_data.items[new_list.start .. new_list.start + new_list.len];
                                        for (ts_infos.stmts, 0..) |ts_stmt, si| {
                                            if (s.isStmtReachable(mod_idx, @intCast(si))) continue;
                                            // The linker decides about the imports of a wrapped module.
                                            if (module.wrap_kind == .esm and ts_stmt.node_idx < transformer.ast.nodes.items.len and
                                                transformer.ast.nodes.items[ts_stmt.node_idx].tag == .import_declaration) continue;
                                            // 변환 후 AST와 StmtInfo가 같은 snapshot이면 node_idx가 가장
                                            // 정확하다. 플러그인이 생성한 top-level 문장은 span이 0인
                                            // 경우가 많아 span fallback만 쓰면 첫 zero-span stmt를
                                            // 반복해서 매칭한다.
                                            // An unchanged program retains its statement order. Avoid
                                            // searching the whole list for every discarded statement.
                                            if (si < new_stmt_indices.len and new_stmt_indices[si] == ts_stmt.node_idx and
                                                ts_stmt.node_idx < transformer.ast.nodes.items.len)
                                            {
                                                md.skip_nodes.set(ts_stmt.node_idx);
                                                continue;
                                            }
                                            var matched = false;
                                            if (ts_stmt.node_idx < transformer.ast.nodes.items.len) {
                                                for (new_stmt_indices) |raw_ni| {
                                                    if (raw_ni == ts_stmt.node_idx) {
                                                        md.skip_nodes.set(ts_stmt.node_idx);
                                                        matched = true;
                                                        break;
                                                    }
                                                }
                                            }
                                            if (matched) continue;

                                            // legacy/re-transform 경로에서는 statement node가 새로 만들어질
                                            // 수 있으므로 span fallback 유지 (O(stmts) not O(nodes)).
                                            for (new_stmt_indices) |raw_ni| {
                                                const ni = @as(usize, raw_ni);
                                                if (ni >= transformer.ast.nodes.items.len) continue;
                                                const new_node = transformer.ast.nodes.items[ni];
                                                if (new_node.span.start == ts_stmt.span.start and
                                                    new_node.span.end == ts_stmt.span.end)
                                                {
                                                    md.skip_nodes.set(ni);
                                                    break;
                                                }
                                            }
                                        }
                                        if (!s.isExportUsed(mod_idx, "*")) {
                                            emitter_tree_shake.markUnusedCjsObjectProperties(
                                                arena_alloc,
                                                module,
                                                transformer.ast,
                                                ts_infos,
                                                s,
                                                mod_idx,
                                                &md.skip_nodes,
                                            ) catch {};
                                        }
                                        if (options.minify_syntax) {
                                            dead_store.markDeadOverwrittenAssignments(
                                                arena_alloc,
                                                &overwrites,
                                                transformer.ast,
                                                md.symbol_ids,
                                                sem.references,
                                                sem.symbols.items,
                                                sem.scopes,
                                                &sem.unresolved_references,
                                                &md.skip_nodes,
                                                module,
                                            ) catch {};
                                        }
                                    }
                                }
                            }
                        } else {
                            // tree-shaker 없으면 기존 방식 (모듈 내부 computeReachable)
                            // member-augment 귀속은 tree-shaker BFS 경로 전용
                            // (X→stmt writer 엣지가 cross-module reachability 에서만
                            // 의미). non-tree-shaker fallback 은 게이트 off.
                            if (stmt_info_mod.build(arena_alloc, transformer.ast, sem.symbols.items, sem.scopes, sym_ids, &sem.unresolved_references, module.wrap_kind == .cjs, false)) |maybe_infos| {
                                if (maybe_infos) |infos| {
                                    var used_sym_buf: std.ArrayListUnmanaged(u32) = .empty;
                                    defer used_sym_buf.deinit(arena_alloc);
                                    if (sem.scope_maps.len > 0) {
                                        for (names) |name| {
                                            if (sem.scope_maps[0].get(name)) |sym_idx| {
                                                used_sym_buf.append(arena_alloc, @intCast(sym_idx)) catch continue;
                                            } else {
                                                for (module.export_bindings) |eb| {
                                                    if (std.mem.eql(u8, eb.exported_name, name)) {
                                                        if (eb.symbol.semanticIndex()) |sym_idx| {
                                                            used_sym_buf.append(arena_alloc, sym_idx) catch {};
                                                        }
                                                        break;
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    if (infos.computeReachable(arena_alloc, used_sym_buf.items)) |reachable| {
                                        for (infos.stmts, 0..) |stmt, si| {
                                            if (!reachable.isSet(si)) md.skip_nodes.set(stmt.node_idx);
                                        }
                                    } else |_| {}
                                }
                            } else |_| {}
                        }
                    }
                }
            }
        }

        metadata = md;
    }

    // Identifier mangling은 단일 파일 트랜스파일(main.zig)에서만 적용.
    // 번들 모드에서는 linker의 scope hoisting과 이름 충돌 해결이 먼저 필요하므로
    // 별도 통합이 필요 (후속 PR).

    // Top-level const/let → var 다운그레이드 (#1630) — scope-hoist + minify_syntax 조합에서만.
    // module 이 IIFE / __commonJS / __esm 로 감싸져 top-level 이 function scope 가 되므로
    // block-scope 의미 변경 위험 없음. dev 빌드에선 원본 kind 유지 (DX) — esbuild/rolldown
    // 동일 관습. mergeDecls 직전에 호출해 var 끼리 연쇄 merge 극대화.
    // A preserved native ESM file still owns a real module environment.
    // Its lexical declarations must not inherit scope-hoisted bundle storage.
    const native_module_environment = if (linker) |l| @import("runtime/native_async_module_plan.zig").contains(l.graph, module) else false;
    const native_esm_module = options.preserve_modules and options.format == .esm and module.wrap_kind == .none and
        !options.unsupported.using and !options.unsupported.top_level_await;
    if (linker != null and options.minify_syntax and !native_esm_module and !native_module_environment and options.synchronous_module_environment == null) {
        @import("../../../transformer/minify.zig").downgradeToVar(transformer.ast);
    }

    // S4b: 출력 root의 function/class body 안 const → let 변환. minify_syntax 시
    // *섞인 const/let 시퀀스* 도 mergeDecls 가 *let 단일 kind* 로 합칠 수 있게 한다.
    // 재할당 의미 변경 (TypeError → silent) 은 minify-only 모드라 정상 — terser/esbuild/
    // rolldown/rspack 동일.
    if (options.minify_syntax and !native_module_environment and options.synchronous_module_environment == null) {
        try @import("../../../transformer/minify.zig").convertConstToLetPreservingFromRoot(
            transformer.ast,
            root,
            transformer.ast.preserve_lexical_declaration_indices.items,
            arena_alloc,
        );
    }

    // Private field name mangle (#1632 Phase 1) — `#commit_callbacks` 같은 긴 이름을
    // class 별 독립 범위로 `#a`, `#b`, ... 단축. JS 언어 규약상 private name 은 선언된
    // class body 바깥에서 참조 불가 → per-class 안전. minify_identifiers 플래그와 묶음.
    if (options.minify_identifiers) {
        @import("../../../codegen/private_mangler.zig").manglePrivateFields(transformer.ast, root);
    }

    // 인접 선언 merge (#1588) — tree-shake 직후에 실행해 skip_nodes 결정과 충돌 방지.
    // `var A=1; var B=2;`에서 `B`만 미사용으로 마킹된 경우, 먼저 merge했다면 합쳐진
    // statement는 A가 사용되므로 제거 불가 → B의 초기화식이 살아남아 죽은 심볼을 참조.
    // 순서: transform → minify(fold) → tree-shake → downgradeToVar → mergeDecls → codegen.
    // dev_mode 에선 skip — 병합은 출력 크기 최적화용이라 런타임 의미 불변. HMR 체감 우선.
    if (!options.dev_mode and options.synchronous_module_environment == null) {
        const merge_skip = if (metadata) |*m| @as(?*const std.DynamicBitSet, &m.skip_nodes) else null;
        if (module.semantic) |semantic| {
            try @import("../linking/strict_function_context.zig").mergeOutputDeclarations(transformer.ast, semantic, root, merge_skip, arena_alloc, !options.decl_coalesce_disabled);
        } else {
            @import("../../../transformer/minify.zig").mergeDeclsWithPolicy(transformer.ast, root, merge_skip, &.{}, arena_alloc, !options.decl_coalesce_disabled);
        }
    }

    const inline_legal = options.legal_comments == .@"inline";

    // __esm 모듈: AST 수준 var/function 호이스팅 (esbuild/rolldown 방식)
    if (module.wrap_kind == .esm) {
        const esm_result = if (native_module_environment) native: {
            const l = linker orelse return error.MissingNativeAsyncModuleFactory;
            // Copy-edge owners belong to this Transformer output. Uncached
            // source emission can retain its first-analysis map while the
            // actual program has a new NodeIndex after list traversal.
            var output_scope_owners = try (if (transformer.semantic_editor) |*editor| editor.scope_owner_map else transformer.scope_owner_map).clone(arena_alloc);
            var output_owners = transformer.transformed_scope_owner_map.iterator();
            while (output_owners.next()) |owner| {
                if (output_scope_owners.get(owner.key_ptr.*)) |existing| {
                    if (existing != owner.value_ptr.*) return error.InvalidNativeAsyncModuleOwner;
                }
                try output_scope_owners.put(arena_alloc, owner.key_ptr.*, owner.value_ptr.*);
            }
            var removed_owners = transformer.scope_owner_removed.keyIterator();
            while (removed_owners.next()) |owner| _ = output_scope_owners.remove(owner.*);
            const view: @import("../../../codegen/native_module_using.zig").SourceView = .{
                .domain = transformer.ast,
                .symbol_ids = transformer.symbol_ids.items,
                .symbols = if (transformer.semantic_editor) |*editor| editor.symbols.items else transformer.symbols,
                .scopes = if (transformer.semantic_editor) |*editor| editor.scopes.items else transformer.scopes,
                .scope_owner_map = &output_scope_owners,
                .references = if (transformer.semantic_editor) |*editor| editor.references.items else transformer.references,
            };
            break :native try @import("native_async_module.zig").emit(
                allocator,
                arena_alloc,
                transformer.ast,
                root,
                module,
                view,
                if (transformer.block_rename_map) |*aliases| aliases else null,
                if (metadata) |*m| m else null,
                l,
                options,
                used_export_names,
            );
        } else try emitEsmWrappedModule(
            allocator,
            arena_alloc,
            &scratch.factories,
            transformer.ast,
            root,
            module,
            transformer.symbol_ids.items,
            if (metadata) |*m| @as(?*const LinkingMetadata, m) else null,
            linker,
            options,
        );
        var wrapped_code = esm_result.code;
        // Finish fallible public-export rendering before publishing any owned
        // mapping/name/entry-chain buffers to the caller.
        errdefer {
            allocator.free(wrapped_code);
            if (esm_result.mappings) |maps| allocator.free(maps);
            if (esm_result.names.len > 0) {
                for (esm_result.names) |name| allocator.free(name);
                allocator.free(esm_result.names);
            }
            if (esm_result.entry_chain) |chain| allocator.free(chain);
        }
        // Each preserve-modules file also owns its public ESM export surface.
        if (is_entry and options.format == .esm and !native_module_environment) {
            if (metadata) |md| if (md.final_export_entries) |entries| {
                if (try entry_exports.appendWrappedEsmEntryExports(allocator, wrapped_code, entries, options.minify_whitespace)) |combined| {
                    allocator.free(wrapped_code);
                    wrapped_code = combined;
                }
            };
        }
        const pm_protocol = if (options.defer_async_entry_exports) |target| target.pm_protocol else false;
        const internal_module = if (options.defer_async_entry_exports) |target| target.internal_module else false;
        if ((is_entry and (asyncEntryOwnsBootstrap(module, options) or pm_protocol)) or internal_module) {
            const md = metadata orelse return error.MissingAsyncEntryExportMetadata;
            const entries: []const LinkingMetadata.FinalExportEntry = md.final_export_entries orelse if (pm_protocol or internal_module) &.{} else return error.MissingAsyncEntryExportMetadata;
            const rename_table = if (linker) |l| &l.rename_table else null;
            const init_identity = try module.esmInitSymbol();
            const namespace_identity = try module.esmNamespaceSymbol();
            const init_name = try module.esmWrapperName(init_identity, rename_table);
            const namespace_name = try module.esmWrapperName(namespace_identity, rename_table);
            const readiness = try std.fmt.allocPrint(allocator, "{s}()", .{init_name});
            defer allocator.free(readiness);
            const deferred = options.defer_async_entry_exports;
            if (deferred) |target| target.needs_ready_marker = !(internal_module and !is_entry) and try entry_exports.readyNamespaceNeedsMarker(allocator, entries, target.cjs_value, if ((pm_protocol or internal_module) and entries.len == 0) .none else if (internal_module and !is_entry) .named else options.output_exports);
            const suffix = if (internal_module and !is_entry) try allocator.dupe(u8, "") else entry_exports.emitReadyNamespaceExports(allocator, entries, namespace_name, if (pm_protocol or internal_module) null else readiness, if (deferred) |target| target.cjs_value else options.format == .cjs, if ((pm_protocol or internal_module) and entries.len == 0) .none else if (internal_module and !is_entry) .named else options.output_exports, if (deferred) |target| target.assign_cjs else options.format == .cjs, try readyEntryMarkerName(allocator, entries, if (deferred) |target| target.cjs_value else options.format == .cjs, if ((pm_protocol or internal_module) and entries.len == 0) .none else if (internal_module and !is_entry) .named else options.output_exports, linker)) catch |err| switch (err) {
                error.OutputExportsDefaultRequiresSingleDefault => blk: {
                    if (linker) |l| try emitOutputExportsConflictDiag(l, module.path, options.output_exports);
                    break :blk try allocator.dupe(u8, "");
                },
                else => return err,
            };
            if (deferred) |target| {
                if (target.module_index != module.index.toU32() or target.value != null) {
                    allocator.free(suffix);
                    return error.InvalidAsyncEntryExportContext;
                }
                if (target.pm_protocol or target.internal_module) {
                    if (target.init_name != null or target.namespace_name != null) {
                        allocator.free(suffix);
                        return error.InvalidAsyncEntryExportContext;
                    }
                    const owned_init = allocator.dupe(u8, init_name) catch |err| {
                        allocator.free(suffix);
                        return err;
                    };
                    const owned_namespace = allocator.dupe(u8, namespace_name) catch |err| {
                        allocator.free(owned_init);
                        allocator.free(suffix);
                        return err;
                    };
                    target.init_name = owned_init;
                    target.namespace_name = owned_namespace;
                }
                target.value = suffix;
            } else {
                defer allocator.free(suffix);
                const combined = try std.mem.concat(allocator, u8, &.{ wrapped_code, suffix });
                allocator.free(wrapped_code);
                wrapped_code = combined;
            }
        } else if (is_entry and options.preserve_modules and options.format == .cjs) {
            if (metadata) |md| if (md.final_export_entries) |entries| if (try entry_exports.needsCjsEntryDescriptors(allocator, entries, options.output_exports)) {
                _ = try module.esmNamespaceSymbol();
                const namespace_name = try module.allocExportsName(allocator, if (linker) |l| &l.rename_table else null);
                defer allocator.free(namespace_name);
                if (try entry_exports.appendWrappedCjsNamedEntryExports(allocator, wrapped_code, namespace_name, entries, try (linker orelse return error.MissingCjsEntryDescriptorIdentity).esmInteropRuntimeHelperName(.def_prop), options.configurable_exports)) |combined| {
                    allocator.free(wrapped_code);
                    wrapped_code = combined;
                }
            };
        }
        // ESM 모듈의 소스맵 매핑을 결과에 반영
        if (mappings_out) |mout| {
            mout.* = esm_result.mappings;
        }
        // ESM-wrapped 모듈도 mangler rename 시 names 전파 — Sentry 가 RN cycle /
        // scope-hoisted ESM 모듈에서도 원본 식별자 복원 가능하도록.
        if (names_out) |nout| {
            nout.items.* = esm_result.names;
        } else if (esm_result.names.len > 0) {
            // out 슬롯 없으면 누수 — 안전하게 free.
            for (esm_result.names) |n| allocator.free(n);
            allocator.free(esm_result.names);
        }
        // entry_error_guard + entry: chain 을 entry_chain_out 으로 전달.
        // 비-entry 또는 비-guard 면 entry_chain == null.
        if (entry_chain_out) |out| {
            out.* = esm_result.entry_chain;
        } else if (esm_result.entry_chain) |c| {
            // out 을 받지 않으면 owned chain 을 누수 — 안전하게 free.
            allocator.free(c);
        }
        if (exports_object_out) |out| out.* = esm_result.exports_object;
        if (inline_legal and module.legal_comments.len > 0) {
            // The statements are spread over several functions, so the comments go first.
            var with_comments: std.ArrayList(u8) = .empty;
            for (module.legal_comments) |comment| {
                try with_comments.appendSlice(arena_alloc, module.source[comment.start..comment.end]);
                try with_comments.append(arena_alloc, '\n');
            }
            if (esm_result.mappings) |maps| text_moves.placeMappings(maps, (text_moves.TextPosition{}).after(with_comments.items), false);
            if (options.metafile) |r| if (r.body(module.index)) |b| text_moves.placeMappings(b.marks(), (text_moves.TextPosition{}).after(with_comments.items), false);
            try with_comments.appendSlice(arena_alloc, wrapped_code);
            if (exports_object_out) |out| if (out.*) |object| {
                out.* = object.moved(with_comments.items.len - wrapped_code.len);
            };
            const code = try allocator.dupe(u8, with_comments.items);
            allocator.free(wrapped_code);
            return code;
        }
        return wrapped_code;
    }

    // Codegen: AST → JS 문자열. Wrapper parameter spelling comes from each
    // exact semantic identity independently; lexical `exports` can conflict
    // while `module` remains a normal body binding, or vice versa.
    const cjs_wrapper_params: CjsWrapperParamNames = if (module.wrap_kind == .cjs)
        .{
            .exports = try cjsWrapperParamOutputName(
                module,
                module.cjs_wrapper_exports_parameter_symbol,
                "exports",
                @import("../../../semantic/symbol.zig").SyntheticKind.cjs_wrapper_exports_parameter,
                cg_options.default_cjs_exports_name,
                linker,
            ),
            .module = try cjsWrapperParamOutputName(
                module,
                module.cjs_wrapper_module_parameter_symbol,
                "module",
                @import("../../../semantic/symbol.zig").SyntheticKind.cjs_wrapper_module_parameter,
                cg_options.default_cjs_module_name,
                linker,
            ),
        }
    else
        .{ .exports = cg_options.default_cjs_exports_name, .module = cg_options.default_cjs_module_name };
    const cjs_ex_name = cjs_wrapper_params.exports;
    const cjs_mod_name = cjs_wrapper_params.module;

    const rc_init_refs = try requireContextInitRefs(arena_alloc, module, linker, options);

    const hmr_names: rt_names.HmrRuntimeInternalNames = if (options.dev_mode) blk: {
        if (linker) |l| break :blk try l.hmrRuntimeInternalNames();
        break :blk .{};
    } else .{};

    var synchronous_imports: ?@import("../../../codegen/native_module_import_projection.zig").Context = null;
    var synchronous_metadata: ?LinkingMetadata = null;
    if (options.synchronous_module_environment) |environment| {
        const active = linker orelse return error.InvalidSynchronousModuleOwner;
        if (!try @import("runtime/pm_cjs_module_plan.zig").contains(active.graph, module)) return error.InvalidSynchronousModuleOwner;
        const owners = try arena_alloc.create(std.AutoHashMapUnmanaged(u32, u32));
        owners.* = try (if (transformer.semantic_editor) |*editor| editor.scope_owner_map else transformer.scope_owner_map).clone(arena_alloc);
        var generated_owners = transformer.transformed_scope_owner_map.iterator();
        while (generated_owners.next()) |owner| try owners.put(arena_alloc, owner.key_ptr.*, owner.value_ptr.*);
        const view: @import("../../../codegen/native_module_using.zig").SourceView = .{
            .domain = transformer.ast,
            .symbol_ids = transformer.symbol_ids.items,
            .symbols = if (transformer.semantic_editor) |*editor| editor.symbols.items else transformer.symbols,
            .scopes = if (transformer.semantic_editor) |*editor| editor.scopes.items else transformer.scopes,
            .scope_owner_map = owners,
            .references = if (transformer.semantic_editor) |*editor| editor.references.items else transformer.references,
        };
        var entries: std.ArrayList(@import("../../../codegen/native_module_import_projection.zig").Entry) = .empty;
        for (module.import_bindings) |binding| {
            if (binding.callsite_target != null) continue;
            if (binding.import_record_index >= module.import_records.len) return error.InvalidSynchronousModuleOwner;
            const target = module.import_records[binding.import_record_index].resolved;
            var slot: ?usize = null;
            for (environment.dependencies, 0..) |dependency, i| if (dependency == target) {
                slot = i;
                break;
            };
            const ordinal = slot orelse continue;
            const local = try module.checkedImportBindingSourceSymbol(binding);
            try entries.append(arena_alloc, .{
                .binding = binding.source_local_symbol_node orelse return error.InvalidSynchronousModuleOwner,
                .symbol = local.semanticIndex() orelse return error.InvalidSynchronousModuleOwner,
                .namespace_name = try std.fmt.allocPrint(arena_alloc, "{s}[{d}]", .{ environment.environment_name, ordinal }),
                .property = if (binding.kind == .namespace) null else binding.imported_name,
            });
        }
        synchronous_imports = try @import("../../../codegen/native_module_import_projection.zig").Context.create(arena_alloc, transformer.ast, root, view, entries.items);
        if (metadata) |md| {
            // The original metadata keeps ownership of all allocations. This
            // borrowed Codegen view suppresses eager CJS materialization only.
            synchronous_metadata = md;
            if (synchronous_metadata) |*view_metadata| {
                view_metadata.ns_member_rewrites = .{};
                view_metadata.ns_inline_objects = .{};
                view_metadata.final_exports = null;
                view_metadata.final_export_entries = null;
                view_metadata.cjs_import_preamble = null;
            }
        }
    }
    // The CommonJS wrapper below indents its body.
    const newline: []const u8 = if (module.wrap_kind == .cjs and !options.minify_whitespace and options.synchronous_module_environment == null)
        cg_options.indented_newline
    else
        "\n";
    var cg = Codegen.initWithOptions(arena_alloc, transformer.ast, .{
        .newline = newline,
        .program_preamble = native_default_self_preamble,
        .compiler_literal_overrides = options.compiler_literal_overrides,
        .minify_whitespace = options.minify_whitespace,
        .cjs_exports_name = cjs_ex_name,
        .cjs_module_name = cjs_mod_name,
        // Peephole boolean 축약 등 codegen-레벨 출력 최적화(#1552).
        .minify_syntax = options.minify_syntax,
        // scope-hoisted 모듈은 항상 ESM codegen 사용 (bare declarations).
        // __commonJS 래핑 모듈만 CJS codegen (module.exports = ...).
        // 래핑 모듈(CJS/ESM)은 CJS codegen: import→require 변환
        .module_format = if (module.wrap_kind.isWrapped() or options.synchronous_module_environment != null) .cjs else .esm,
        // __esm 모듈: exports.x/module.exports 생성 억제 (__export()가 대신 처리)
        .skip_cjs_exports = module.wrap_kind == .esm or options.synchronous_module_environment != null,
        .native_module_import_projection = if (synchronous_imports) |*imports| imports else null,
        .skip_cjs_named_export_decls = module.module_type == .json and module.wrap_kind == .cjs,
        // __esm 모듈: const → var (TDZ 방지)
        .use_var_for_imports = module.wrap_kind == .esm,
        // cycle 모듈 의 top-level const/let → var 강등 (#2198, esbuild 호환).
        // 같은 IIFE 안에 hoisted 모듈들이 정의 전 상호 참조 시 TDZ throw → var
        // 호이스팅으로 `undefined` fallback. ESM live binding 의미를 대부분 보존.
        //
        // wrap_kind != .none (`__esm`/`__commonJS` wrap) 인 cycle 모듈은 이미 별도
        // 변환 path (`esm_var_assign_only`, `use_var_for_imports`) 가 동일 효과를
        // 만들어주므로 이중 처리 → 호이스팅 충돌 회피하기 위해 .none 만 대상.
        .force_var_for_cycle = module.cycle_group != 0 and module.wrap_kind == .none and !native_esm_module and
            !(options.preserve_modules and options.format == .cjs),
        // (#4587 target a) preserve-modules + CJS unwrapped: 재할당 export 선언을 `exports.X = init;`
        // 저장소로 낮춘다(bindings.zig). renames 는 metadata 가 pm-cjs 게이트로만 등록하므로 여기
        // 게이트와 정확히 일치해야 storage rename 이 선언 변환과 짝을 이룬다. output_exports 가
        // named export 를 내는 모드(auto/named)일 때만 — 끝-skip(아래)·metadata rename·fn-hoist 와
        // 동일 게이트라 `none`/`default_` 에서 `exports.X` 누출을 막는다(#4587 [3]).
        .pm_cjs_storage = false,
        .pm_cjs_early_default_name = options.synchronous_module_environment != null or
            (options.preserve_modules and options.format == .cjs and module.wrap_kind == .none and options.output_exports != .none),
        .pm_cjs_native_default = options.synchronous_module_environment != null or
            (options.preserve_modules and options.format == .cjs and module.wrap_kind == .none and !options.unsupported.block_scoping),
        .linking_metadata = if (synchronous_metadata) |*m| m else if (metadata) |*m| m else null,
        .semantic_symbol_ids = transformer.symbol_ids.items,
        .semantic_symbols = if (module.semantic) |sem| sem.symbols.items else &.{},
        .semantic_scope_maps = if (module.semantic) |sem| sem.scope_maps else &.{},
        .generated_iife_scope_owner_map = if (module.semantic) |*sem| &sem.scope_owner_map else null,
        .require_generated_iife_symbols = true,
        .namespace_declaration_owners = if (module.semantic) |*sem| &sem.namespace_declaration_owners else null,
        .destructuring_temp_bindings = if (module.transform_cache) |*cache| &cache.destructuring_temp_bindings else &transformer.destructuring_temp_bindings,
        // 번들 모드에서 ESM이 아니면 import.meta → {} 치환 (esbuild 호환)
        // Node.js는 import.meta를 보면 ESM으로 재파싱하려 해서 에러 발생
        .replace_import_meta = options.format != .esm or options.platform == .react_native,
        .native_module_import_meta = options.hasImportMeta(),
        .lower_strict_block_functions = lowersStrictBlockFunctions(options, module),
        .omit_strict_directives = (options.format == .esm or options.strict_scope) and !options.dev_mode and
            @import("../../../runtime_helper_modules.zig").isVirtualId(module.path),
        .platform = options.platform,
        .quote_style = options.codegenQuotes(),
        // #4243: es5 타겟에서 identifier 의 `\u{...}` brace escape 다운레벨.
        .lower_unicode_brace = options.unsupported.unicode_brace_escape,
        .lower_arrow = options.unsupported.arrow,
        // 소스맵 옵션 전달
        .sourcemap = options.sourcemap.enable,
        .source_root = options.sourcemap.source_root orelse "",
        .sources_content = options.sourcemap.sources_content,
        .keep_names = options.keep_names,
        .keep_names_static_block = !options.unsupported.class_static_block,
        // Metro function map: sourcemap 활성화 시에만 수집
        .sourcemap_function_map = options.sourcemap.enable and options.sourcemap.function_map,
        // JSX: Transformer가 이미 call_expression으로 lowering 완료.
        // codegen은 jsx_element/jsx_fragment를 만나지 않으므로 JSX 옵션 불필요.
        .dev_module_id = if (options.dev_mode and module.dev_id.len > 0) module.dev_id else null,
        .import_meta_hot = try hotCall(arena_alloc, options, linker, module, hmr_names.make_hot),
        .dev_url = try devUrl(arena_alloc, options, hmr_names),
        .dev_hmr_modules_name = hmr_names.modules,
        .require_context_module_id_root = options.root_dir,
        .require_context_init_refs = rc_init_refs,
        .import_records = module.import_records,
        .worker_map = options.workerMapFor(module.path),
        .browser_worker_base = options.browser_worker_base,
        .assert_no_raw_private_syntax = options.unsupported.requiresPrivateDownlevel(),
    });
    if (inline_legal) cg.comments = module.legal_comments;
    // Module codegen only hands off mappings and names. The final builder
    // records the source path and contents when it places the module.
    if (cg.sm_builder) |*sm| {
        cg.line_offsets = module.line_offsets;
        // Workers copy names when publishing an owned body. A serial join
        // consumes them while this module and its source are still live.
        sm.borrowNamesFrom(module.source);
        scratch.lendMappings(sm);
    }
    // Both a failed emit and a completed one return the array. A serial
    // chunk may still read the points until this worker starts another module.
    defer if (cg.sm_builder) |*sm| scratch.reclaimMappings(sm);
    if (options.synchronous_module_environment) |environment| {
        try @import("synchronous_instantiation.zig").append(&cg, module, linker orelse return error.InvalidSynchronousModuleOwner, root);
        try cg.write(environment.prefix);
    }
    if (options.minify_syntax and options.minify_whitespace and options.format == .esm and !options.keep_names and
        !options.dev_mode and !options.preserve_modules and module.wrap_kind == .none and module.cycle_group == 0 and
        options.synchronous_module_environment == null and !options.unsupported.arrow and
        cg.fn_map_builder == null and cg.comments.len == 0 and cg.options.linking_metadata != null)
    {
        try @import("single_use_functions.zig").prepare(&cg, module, root);
    }
    var code = try cg.generate(root);
    if (native_default_self_preamble.len != 0) options.native_self_default_import.?.emitted.?.* = true;

    // React Fast Refresh: 컴포넌트가 있는 모듈에 hot.accept() 자동 삽입.
    // accept() 없으면 __zntc_apply_update가 full reload로 fallback.
    if (options.dev_mode and options.react_refresh and module.dev_id.len > 0) {
        if (std.mem.indexOf(u8, code, "$RefreshReg$") != null) {
            code = try std.mem.concat(arena_alloc, u8, &.{
                code,
                newline,
                hmr_names.make_hot,
                "(\"",
                module.dev_id,
                "\").accept();",
                newline,
            });
        }
    }

    // Keep the plain chunk body in scratch through the export decisions.
    // CJS and synchronous wrappers need their own mutable mappings now.
    const chunk_body = if (module.wrap_kind == .none and options.synchronous_module_environment == null and
        cg.sm_builder != null and mappings_out != null and names_out != null)
        names_out.?.chunk
    else
        null;
    var mappings: []SourceMap.Mapping = if (chunk_body == null)
        try copyModuleMap(allocator, &cg, mappings_out, names_out)
    else
        &.{};

    // function map JSON 직렬화 (활성화 시, arena 해제 전에)
    if (fn_map_json_out) |fmout| {
        if (cg.fn_map_builder) |*fm| {
            if (fm.namesSlice().len > 0) {
                var json_buf: std.ArrayList(u8) = .empty;
                try fm.appendJson(&json_buf);
                fmout.* = try allocator.dupe(u8, json_buf.items);
                json_buf.deinit(arena_alloc);
            }
        }
    }

    // Plugin: transform 훅은 graph.zig에서 파싱 전에 호출 (Rolldown 호환).
    // emitModule에서는 중복 호출하지 않는다.

    if (cg.keep_names_used) {
        if (helpers_out) |h| h.keep_names = true;
    }
    if (options.synchronous_module_environment != null) return try allocator.dupe(u8, code);

    // CJS 래핑: __commonJS 팩토리 함수로 감싸기
    if (module.wrap_kind == .cjs) {
        const preamble_code = if (metadata) |md| md.cjs_import_preamble else null;
        const cjs_factory_name = if (linker) |l|
            try scratch.factories.cjsName(l)
        else if (options.minify_whitespace)
            rt.NAMES.CJS_FACTORY_MIN
        else
            "__commonJS";

        const var_name = try module.allocRequireName(allocator, if (linker) |l| &l.rename_table else null);
        defer allocator.free(var_name);

        // An arrow would read the bundle's `this` instead of the module's.
        const host_uses = try @import("../../../parser/ast_walk.zig").hostFunctionUses(arena_alloc, transformer.ast);
        const factory_is_arrow = !options.unsupported.arrow and !host_uses.this_value and !host_uses.arguments;
        // Only this body sees the five arguments Node passes, so only it pays for them.
        const node_function: ?struct { open: []const u8, close: []const u8 } = if (host_uses.arguments) .{
            .open = try std.fmt.allocPrint(arena_alloc, "(function({s}, require, {s}, __filename, __dirname) {{\n", .{ cjs_ex_name, cjs_mod_name }),
            .close = try std.fmt.allocPrint(arena_alloc, "\n}}).call(this, {s}, typeof require === \"undefined\" ? void 0 : require, {s}, typeof __filename === \"undefined\" ? void 0 : __filename, typeof __dirname === \"undefined\" ? void 0 : __dirname);", .{ cjs_ex_name, cjs_mod_name }),
        } else null;

        var wrapped: std.ArrayList(u8) = .empty;
        defer wrapped.deinit(allocator);

        const wrapper: rt.Wrapper = .{
            .variable = var_name,
            .factory = cjs_factory_name,
            // param 이름은 codegen 합성/free-ref 와 동일 소스(cjs_ex_name/cjs_mod_name).
            // kill-switch OFF 면 default `exports`/`module` (Node/Metro 호환 유지).
            .params = &.{ cjs_ex_name, cjs_mod_name },
            .id = if (options.dev_mode) module.wrapperId() else null,
            .number = module.dev_number,
            .arrow = factory_is_arrow,
            .shorthand = !options.unsupported.object_extensions,
            .minify = options.minify_whitespace,
        };
        try wrapper.open(&wrapped, allocator);
        const meta_body = if (options.metafile) |r| r.start(module.index) else null;
        if (options.minify_whitespace) {
            if (preamble_code) |p| try wrapped.appendSlice(allocator, p);
            if (node_function) |f| try wrapped.appendSlice(allocator, f.open);
            // body 의 trailing `;` 제거 — 다음 `})` 가 block close 라 ASI 안전.
            const body_trimmed = if (code.len > 0 and code[code.len - 1] == ';') code[0 .. code.len - 1] else code;
            text_moves.placeMappings(mappings, (text_moves.TextPosition{}).after(wrapped.items), false);
            try wrapped.appendSlice(allocator, body_trimmed);
            if (meta_body) |b| b.add(module.index, wrapped.items, body_trimmed.len);
            if (node_function) |f| try wrapped.appendSlice(allocator, f.close);
        } else {
            if (preamble_code) |p| try appendIndented(&wrapped, allocator, p);
            if (node_function) |f| try appendIndented(&wrapped, allocator, f.open);
            text_moves.placeMappings(mappings, (text_moves.TextPosition{}).after(wrapped.items), true);
            try wrapped.appendSlice(allocator, code);
            if (meta_body) |b| b.add(module.index, wrapped.items, code.len);
            if (node_function) |f| try appendIndented(&wrapped, allocator, f.close);
        }
        try wrapper.close(&wrapped, allocator, null);

        return try allocator.dupe(u8, wrapped.items);
    }

    // __esm 래핑은 emitEsmWrappedModule()에서 처리 (early return)

    // CJS import preamble + final exports를 하나의 concat으로 합침 (중간 할당 누수 방지)
    const preamble = if (metadata) |md| md.cjs_import_preamble else null;
    const final_export_entries = if (metadata) |md| md.final_export_entries else null;
    const raw_final_exports = if (metadata) |md| md.final_exports else null;

    var star_sources: []const @import("../linking/star_sources.zig").Source = &.{};
    // A chunk of a split script has `exports` like a CommonJS file.
    if ((options.format == .cjs or options.iife_split_factory) and options.output_exports != .none and (is_entry or options.preserve_modules)) if (linker) |l| {
        star_sources = try @import("../linking/star_sources.zig").collect(arena_alloc, l, module);
    };
    // A script returns the exports of its entry as an object.
    const returned_copies: []const u8 = if (is_entry and module.tla_iife_stmt == null and !options.iife_split_factory and options.format.isWrappedFormat() and
        (options.format != .iife or options.global_name != null))
    copies: {
        const l = linker orelse break :copies "";
        const sources = try @import("../linking/star_sources.zig").collect(arena_alloc, l, module);
        break :copies if (sources.len == 0) "" else try entry_exports.emitStarCopies(arena_alloc, l, sources, "e", false);
    } else "";

    // 래핑 포맷 (IIFE/UMD/AMD): entry export entries → factory 반환값.
    // 래핑 + globalName 없음: export 구문은 syntax error → 제거.
    // CJS: export 구문은 불필요 (CJS 래핑이 exports 처리).
    var final_exports_buf: ?[]const u8 = null;
    defer if (final_exports_buf) |buf| allocator.free(buf);

    const exported: @TypeOf(final_export_entries) = final_export_entries orelse if (returned_copies.len > 0) &.{} else null;
    const final_exports = if (exported) |entries| blk: {
        if (options.defer_async_entry_exports) |deferred| {
            if (is_entry) {
                if (deferred.module_index != module.index.toU32() or deferred.value != null) return error.InvalidAsyncEntryExportContext;
                const ready = if (module.tla_iife_stmt != null)
                    resolveTlaPromiseName(module, linker) orelse return error.MissingTlaPromiseIdentity
                else
                    null;
                deferred.needs_ready_marker = try entry_exports.readyNamespaceNeedsMarker(allocator, entries, deferred.cjs_value, options.output_exports);
                deferred.value = entry_exports.emitReadyEntryExports(allocator, entries, ready, deferred.cjs_value, options.output_exports, deferred.assign_cjs, try readyEntryMarkerName(allocator, entries, deferred.cjs_value, options.output_exports, linker)) catch |err| switch (err) {
                    error.OutputExportsDefaultRequiresSingleDefault => {
                        if (linker) |l| try emitOutputExportsConflictDiag(l, module.path, options.output_exports);
                        break :blk @as(?[]const u8, null);
                    },
                    else => return err,
                };
                break :blk @as(?[]const u8, null);
            }
        }
        // The module-owned promise is captured by the TLA producer, never
        // rediscovered from a generated spelling. The existing async IIFE
        // delegation already returns its namespace after evaluation.
        if (is_entry and module.tla_iife_stmt != null and !module.tla_delegated_to_chunk and
            options.format != .esm and !options.iife_split_factory)
        {
            const ready = resolveTlaPromiseName(module, linker) orelse return error.MissingTlaPromiseIdentity;
            if (options.format == .cjs or
                (options.format.isWrappedFormat() and (options.format != .iife or options.global_name != null)))
            {
                final_exports_buf = entry_exports.emitReadyEntryExports(allocator, entries, ready, options.format == .cjs, options.output_exports, options.format == .cjs, try readyEntryMarkerName(allocator, entries, options.format == .cjs, options.output_exports, linker)) catch |err| switch (err) {
                    error.OutputExportsDefaultRequiresSingleDefault => {
                        if (linker) |l| try emitOutputExportsConflictDiag(l, module.path, options.output_exports);
                        break :blk @as(?[]const u8, null);
                    },
                    else => return err,
                };
                break :blk final_exports_buf;
            }
        }
        // IIFE splitting: 청크 factory 가 `exports`/`module`/`require` 를 주므로
        // CJS 와 동일 모델 — wrapped `return{}`(레지스트리가 버림) 대신 아래
        // emitCjsEntryExports 경로로 factory-bound exports(default/__esModule
        // interop 포함)를 emit. global_name 은 chunks.zig bootstrap 이 처리.
        if (options.format.isWrappedFormat() and !options.iife_split_factory) {
            if (options.format != .iife or options.global_name != null) {
                final_exports_buf = if (is_entry and module.tla_delegated_to_chunk)
                    try entry_exports.emitReadyEntryExports(allocator, entries, null, false, options.output_exports, false, null)
                else
                    try emitWrappedEntryExports(allocator, entries, returned_copies, options.minify_whitespace);
                break :blk final_exports_buf;
            }
            // 래핑 포맷 (globalName 없음, IIFE): export는 syntax error이므로 제거
            break :blk @as(?[]const u8, null);
        }
        if (options.format == .cjs or options.iife_split_factory) {
            // (#4532 증상4) unwrapped pm-cjs 는 function-decl named export 를 require 앞에 hoist
            // (chunks.zig)하므로 여기 bottom 방출에서 제외(중복 방지). 같은 predicate 공유.
            var hoisted_fn_names: std.StringHashMapUnmanaged(void) = .empty;
            defer hoisted_fn_names.deinit(allocator);
            if (options.preserve_modules and options.format == .cjs and module.wrap_kind == .none and
                (options.output_exports == .auto or options.output_exports == .named))
            {
                if (@import("pm_cjs_exports.zig").publishes(module, options)) {
                    for (entries) |entry| {
                        if (entry.materialize == null) try hoisted_fn_names.put(allocator, entry.exported, {});
                    }
                }
            }
            // mode (auto/named/default_/none) 별 emit 분기는 emitCjsEntryExports 에서 결정.
            // 실행해야 아는 이름이 더 있으면 default 하나뿐이어도 `exports` 를 그대로 쓴다.
            const mode = if (star_sources.len > 0 and options.output_exports == .auto) .named else options.output_exports;
            final_exports_buf = emitCjsEntryExports(allocator, entries, mode, &hoisted_fn_names, if (try entry_exports.needsCjsEntryDescriptors(allocator, entries, mode)) try (linker orelse return error.MissingCjsEntryDescriptorIdentity).esmInteropRuntimeHelperName(.def_prop) else null, options.configurable_exports) catch |err| switch (err) {
                error.OutputExportsDefaultRequiresSingleDefault => {
                    // default mode 인데 named 섞임 — Rollup 도 동일 케이스 throw.
                    // graph diagnostic 으로 emit (result.errors 노출, 사용자 fail-fast).
                    if (linker) |l| try emitOutputExportsConflictDiag(l, module.path, options.output_exports);
                    break :blk @as(?[]const u8, null);
                },
                else => return err,
            };
            break :blk final_exports_buf;
        }
        final_exports_buf = try emitEsmEntryExports(allocator, entries, options.minify_whitespace);
        break :blk final_exports_buf;
    } else raw_final_exports;

    if (preamble != null or final_exports != null or star_sources.len > 0) {
        if (chunk_body != null) mappings = try copyModuleMap(allocator, &cg, mappings_out, names_out);
        // RSC: 디렉티브가 preamble보다 위에 와야 인식 (preserve-modules에서 자체 파일이 되는 경우).
        var dir_buf: std.ArrayList(u8) = .empty;
        defer dir_buf.deinit(allocator);
        const code_no_dir = chunks.extractLeadingDirectives(code, &dir_buf, allocator) catch code;
        if (mappings.len > 0) {
            var moved: text_moves.MovedMappings = .{ .allocator = arena_alloc };
            moved.reset(mappings);
            const start = try std.mem.concat(arena_alloc, u8, &.{ dir_buf.items, preamble orelse "" });
            try moved.replaceStart(code, code.len - code_no_dir.len, start);
            if (moved.copied) {
                const kept = try allocator.dupe(SourceMap.Mapping, moved.items);
                allocator.free(mappings);
                mappings_out.?.* = kept;
            }
        }
        return try std.mem.concat(allocator, u8, &.{
            dir_buf.items,
            preamble orelse "",
            code_no_dir,
            final_exports orelse "",
            if (star_sources.len > 0) try entry_exports.emitStarCopies(arena_alloc, linker.?, star_sources, "exports", options.configurable_exports) else "",
        });
    }

    if (chunk_body) |body| return try body.publish(allocator, names_out.?.borrow, code, &cg.sm_builder.?, mappings_out.?, names_out.?.items);
    return try allocator.dupe(u8, code);
}

fn copyModuleMap(
    allocator: std.mem.Allocator,
    cg: *const Codegen,
    mappings_out: ?*?[]const SourceMap.Mapping,
    names_out: ?ModuleNameOutput,
) ![]SourceMap.Mapping {
    const sm = if (cg.sm_builder) |*builder| builder else return &.{};
    var mappings: []SourceMap.Mapping = &.{};
    if (mappings_out) |out| {
        if (sm.mappings.items.len != 0) {
            mappings = try allocator.dupe(SourceMap.Mapping, sm.mappings.items);
            out.* = mappings;
        }
    }
    if (names_out) |out| try out.copy(allocator, sm.names.items);
    return mappings;
}

// --- #2159 output.exports CJS 변환 ---
const emitOutputExportsConflictDiag = entry_exports.emitOutputExportsConflictDiag;
const emitEsmEntryExports = entry_exports.emitEsmEntryExports;
const emitWrappedEntryExports = entry_exports.emitWrappedEntryExports;
const emitCjsEntryExports = entry_exports.emitCjsEntryExports;

// --- CJS wrap functions (emitter/cjs_wrap.zig) ---
const cjs_wrap = @import("cjs_wrap.zig");
const emitDisabledModule = cjs_wrap.emitDisabledModule;
const emitAssetModule = cjs_wrap.emitAssetModule;
pub const emitCjsWrapper = cjs_wrap.emitCjsWrapper;
pub const appendJsStringLiteral = cjs_wrap.appendJsStringLiteral;

/// 런타임 헬퍼 문자열을 ArrayList에 주입한다 (re-export for backward compat).
pub const appendRuntimeHelpers = rt.appendRuntimeHelpers;

pub const emitChunkRuntimeHelpers = emitter_runtime.emitChunkRuntimeHelpers;

/// 노드 인덱스에 대해 rename이 적용된 최종 이름을 반환한다.
/// metadata의 symbol_ids → renames 조회. rename이 없으면 fallback 반환.
pub fn resolveNodeName(md: ?*const LinkingMetadata, node_idx: u32, fallback: []const u8) []const u8 {
    if (md) |m| {
        if (node_idx < m.symbol_ids.len) {
            if (m.symbol_ids[node_idx]) |sid| {
                if (m.renames.get(sid)) |renamed| {
                    // Keep the existing malformed-start guard, but a UTF-8
                    // lead byte can be the linker's valid Unicode binding name.
                    // Hoisted declarations must use the same selected SID name
                    // as their assignments and references.
                    if (renamed.len == 0 or renamed[0] < 0x21) return fallback;
                    if (renamed[0] >= 0x80) {
                        const unicode = @import("../../../lexer/unicode.zig");
                        const decoded = unicode.decodeUtf8(renamed);
                        if (decoded.len == 1 or !unicode.isIdentifierStart(decoded.codepoint)) return fallback;
                    }
                    return renamed;
                }
            }
        }
    }
    return fallback;
}

/// import_declaration 노드에서 binding 이름을 수집한다 (호이스팅용).
pub fn collectImportBindingNames(
    esm_ast: *const Ast,
    stmt_node: anytype,
    md: ?*const LinkingMetadata,
    allocator: std.mem.Allocator,
    name_arena: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
) !void {
    const ie = stmt_node.data.extra;
    if (ie + 2 >= esm_ast.extra_data.items.len) return;
    const iextras = esm_ast.extra_data.items[ie .. ie + 3];
    const ispecs_start = iextras[0];
    const ispecs_len = iextras[1];
    if (ispecs_len == 0) return;
    // NOTE: 두 dupe 모두 #2429 dangling 회피 — `getText` 의 string_table slice 와
    // `resolveNodeName` 의 metadata.renames borrowed slice 가 후속 처리에서 freed 가능.
    const ispecs = esm_ast.extra_data.items[ispecs_start .. ispecs_start + ispecs_len];
    for (ispecs) |spec_raw| {
        const spec_node = esm_ast.nodes.items[spec_raw];
        switch (spec_node.tag) {
            .import_default_specifier, .import_namespace_specifier => {
                const name = try name_arena.dupe(u8, esm_ast.getText(spec_node.data.string_ref));
                const resolved = try name_arena.dupe(u8, resolveNodeName(md, spec_raw, name));
                try out.append(allocator, resolved);
            },
            .import_specifier => {
                const local_idx = spec_node.data.binary.right;
                if (!local_idx.isNone()) {
                    const local_node = esm_ast.nodes.items[@backingInt(local_idx)];
                    const name = try name_arena.dupe(u8, esm_ast.getText(local_node.data.string_ref));
                    const resolved_raw = resolveNodeName(md, @backingInt(local_idx), name);
                    // namespace 접근 패턴 rename (__ns_N.prop)은 var 선언에 넣을 수 없음.
                    // namespace 변수는 dev_ns_vars로 별도 호이스팅됨.
                    if (std.mem.indexOfScalar(u8, resolved_raw, '.') != null) continue;
                    const resolved = try name_arena.dupe(u8, resolved_raw);
                    try out.append(allocator, resolved);
                }
            },
            else => {},
        }
    }
}

/// __esm 래핑 모듈의 코드를 생성한다 (rolldown 방식: function 호이스팅 + live binding).
///
/// 출력 구조:
///   var exports_xxx = {};
///   var hoisted_var1;                      ← var/class 이름 호이스팅
///   function hoisted_fn() { ... }          ← function 선언 호이스팅 (canonical 변수 직접 참조)
///   __export(exports_xxx, { ... });        ← lazy getter (래퍼 밖)
// --- ESM wrap functions (emitter/esm_wrap.zig) ---
const esm_wrap = @import("esm_wrap.zig");
const emitEsmWrappedModule = esm_wrap.emitEsmWrappedModule;

/// source 등록 + (선택) sourcesContent 등록을 한 번에. source_index 반환.
/// `\x00zntc:runtime/...` 같은 virtual module ID 는 NULL byte 가 sourcemap JSON 으로
/// 새지 않도록 `runtime-...` 형태로 sanitize (#1961).
fn addIdentitySource(sm: *SourceMap.SourceMapBuilder, path: []const u8, content: []const u8, include_content: bool) !u32 {
    const helper_modules = @import("../../../runtime_helper_modules.zig");
    const idx = if (helper_modules.isVirtualId(path)) blk: {
        const sanitized = try helper_modules.sanitizeId(sm.allocator, path);
        defer sm.allocator.free(sanitized);
        break :blk try sm.addSource(sanitized);
    } else try sm.addSource(path);
    if (include_content) try sm.addSourceContent(content);
    return idx;
}

/// generated_line[gen_start..gen_start+count)를 (col=0, source_idx, original_line=orig_start+i, col=0)로 매핑.
fn addIdentityMappings(sm: *SourceMap.SourceMapBuilder, source_idx: u32, gen_start: u32, count: u32, orig_start: u32) !void {
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        try sm.addMapping(.{
            .generated_line = gen_start + i,
            .generated_column = 0,
            .source_index = source_idx,
            .original_line = orig_start + i,
            .original_column = 0,
        });
    }
}

// --- 포맷별 래핑 (prologue/epilogue) ---
const strict_output = @import("strict_output.zig");
const emitFormatPrologue = format_wrapper.emitFormatPrologue;
const emitFormatEpilogue = format_wrapper.emitFormatEpilogue;

/// fatal_diagnostics 결정성 정렬 키 (#3564): severity → file_path → span.start → message.
fn diagnosticLessThan(_: void, a: types.BundlerDiagnostic, b: types.BundlerDiagnostic) bool {
    const a_sev = @backingInt(a.severity);
    const b_sev = @backingInt(b.severity);
    if (a_sev != b_sev) return a_sev < b_sev;
    const path_order = std.mem.order(u8, a.file_path, b.file_path);
    if (path_order != .eq) return path_order == .lt;
    if (a.span.start != b.span.start) return a.span.start < b.span.start;
    return std.mem.lessThan(u8, a.message, b.message);
}

test "diagnosticLessThan: severity → path → span.start → message" {
    const Span = @import("../../../lexer/token.zig").Span;
    const d1: types.BundlerDiagnostic = .{
        .code = .unresolved_import,
        .severity = .@"error",
        .message = "msg",
        .file_path = "z.ts",
        .span = Span{ .start = 10, .end = 20 },
        .step = .resolve,
    };
    const d2: types.BundlerDiagnostic = .{
        .code = .unresolved_import,
        .severity = .@"error",
        .message = "msg",
        .file_path = "a.ts",
        .span = Span{ .start = 10, .end = 20 },
        .step = .resolve,
    };
    // path 사전순 — a.ts 가 z.ts 보다 우선
    try std.testing.expect(diagnosticLessThan({}, d2, d1));
    try std.testing.expect(!diagnosticLessThan({}, d1, d2));
}
