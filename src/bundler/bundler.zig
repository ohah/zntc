//! ZNTC Bundler — Orchestrator
//!
//! 번들러의 최상위 공개 API. ResolveCache → ModuleGraph → Emitter 파이프라인을 조율.
//!
//! 사용법:
//!   var bundler = Bundler.init(allocator, .{
//!       .entry_points = &.{"src/index.ts"},
//!       .format = .esm,
//!   });
//!   defer bundler.deinit();
//!   const result = try bundler.bundle();
//!   defer result.deinit(allocator);

const std = @import("std");
const plugin_mod = @import("plugin.zig");
const types = @import("types.zig");
const fs = @import("fs.zig");
const BundlerDiagnostic = types.BundlerDiagnostic;
const ModuleIndex = types.ModuleIndex;
const ModuleGraph = @import("graph.zig").ModuleGraph;
const EmitStore = @import("emit_store.zig").EmitStore;
const ResolveCache = @import("resolve_cache.zig").ResolveCache;
const Platform = @import("resolve_cache.zig").Platform;
const emitter = @import("emitter.zig");
const EmitOptions = emitter.EmitOptions;
const OutputFile = emitter.OutputFile;
const graph_assets = @import("graph/assets.zig");
pub const RnAssetMetadata = graph_assets.RnAssetMetadata;
const chunk_mod = @import("chunk.zig");
const linker_mod = @import("linker.zig");
const Linker = linker_mod.Linker;
const MangleReportCollector = linker_mod.MangleReportCollector;
const TreeShaker = @import("tree_shaker.zig").TreeShaker;
const module_store = @import("module_store.zig");
const runtime_polyfills = @import("runtime_polyfills.zig");
const transpile_mod = @import("../transpile.zig");
const compat = @import("../transformer/transformer.zig").TransformOptions.compat;

/// These transforms intentionally retain their source on failure. Their graph
/// diagnostics must become API errors before linking/emitting any partial AST.
fn rejectUnsupportedLoopPublication(graph: *const ModuleGraph) !void {
    for (graph.diagnostics.items) |diagnostic| {
        if (diagnostic.severity != .@"error") continue;
        switch (diagnostic.code) {
            .loop_dynamic_scope => return error.LoopDynamicScope,
            .class_heritage_eval => return error.ClassHeritageEval,
            .generator_native_lexical_resume => return error.GeneratorNativeLexicalResume,
            .generator_native_lexical_nesting => return error.GeneratorNativeLexicalNesting,
            else => {},
        }
    }
}

/// `--platform=react-native` 프리셋 부울 플래그.
/// CLI(main.zig)와 NAPI(napi_entry.zig) 양쪽에서 단일 소스로 참조되어
/// 향후 플래그 추가/변경 시 한 곳만 수정하면 된다.
pub const ReactNativeBoolPreset = struct {
    flow: bool = true, // RN .js 파일은 Flow + JSX 혼용
    jsx_in_js: bool = true,
    configurable_exports: bool = true, // RN/Hermes: defineProperty에 configurable: true 필요
    strict_execution_order: bool = true, // Babel worklet 호환: 함수 호이스팅 방지
    worklet_transform: bool = true, // Reanimated worklet 네이티브 변환
    entry_error_guard: bool = true, // Metro guardedLoadModule 호환: entry trigger throw → ErrorUtils
    codegen_transform: bool = true, // RN view config inline (#2348) — Fabric early-register race 회피
};
pub const RN_BOOL_PRESET: ReactNativeBoolPreset = .{};

/// RN 프리셋에서 asset_registry 미지정 시 사용할 기본 AssetRegistry 모듈 경로.
/// RN 코어가 제공하는 표준 경로 (Metro와 동일).
pub const RN_DEFAULT_ASSET_REGISTRY: []const u8 = "react-native/Libraries/Image/AssetRegistry";

/// RN 프리셋의 기본 blockList 패턴. Metro의 `metro-config/defaults/exclusionList.js`와 동등.
/// 사용자가 추가 패턴 주면 이 기본값에 append된다.
pub const RN_DEFAULT_BLOCK_LIST: []const []const u8 = &.{
    "\\/android\\/app\\/build\\/",
    "\\/ios\\/Pods\\/",
    "\\/ios\\/build\\/",
    "\\/__tests__\\/",
    "\\/__fixtures__\\/",
};

/// CJS / UMD 출력 시 entry export 형식 — Rollup `output.exports` 호환 (#2159).
///
///  - `auto` (default): default-only → `module.exports = X` 단일, named-only → `exports.X = X`,
///                       mixed → 양쪽 + `__esModule` flag (interop)
///  - `named`         : 항상 named (`exports.X = X` + `__esModule` flag if has default)
///  - `default_`      : `module.exports = X` 단일 — default-only 일 때만, named 섞이면 에러
///  - `none`          : export 출력 안 함
///
/// ESM 출력에서는 무시 (`export { ... }` 그대로 emit). `default_` trailing underscore 는 Zig keyword 회피.
pub const OutputExports = enum {
    auto,
    named,
    default_,
    none,

    /// CLI / NAPI string 입력을 enum 으로 변환. invalid 면 null.
    /// `default` ↔ `.default_` 매핑은 Zig keyword 회피 (`SourceMapMode.inline_` 동일 패턴).
    pub fn fromString(s: []const u8) ?OutputExports {
        if (std.mem.eql(u8, s, "auto")) return .auto;
        if (std.mem.eql(u8, s, "named")) return .named;
        if (std.mem.eql(u8, s, "default")) return .default_;
        if (std.mem.eql(u8, s, "none")) return .none;
        return null;
    }
};

/// Module Federation 번들 옵션 (#3318 P1-1). 정의는 `types.zig`
/// (federation.zig ↔ bundler.zig circular import 회피, types 는 양쪽 공통).
pub const MfBundleConfig = types.MfBundleConfig;

/// 기본(--jobs 미지정) worker 풀 상한. graph discovery 가 같은 디렉토리의 모듈 파일을
/// 여러 워커로 동시 `openat` 하면 **커널 디렉토리 vnode 락에서 직렬화**된다(macOS `sample`
/// 실증: 단일 dir 5000파일에서 jobs=15 의 `__openat` 누적 시간이 jobs=4 대비 17×, 50개
/// dir 로 분산하면 7× 감소). 이전 기본 상한 8도 고코어 환경에서 경합을 남겼다. 2026-10-14
/// macOS fast 동일 10/100/200/1000/5000-module splitting fixture를 9쌍 교차 측정:
/// cap 8→4가 각각 1.01×/1.11×/1.15×/1.40×/1.52× 빨랐고 출력 해시는 모두 같았다. 별도
/// jobs sweep 에서 jobs=2는 5000 modules에서 jobs=4와 비슷했지만, jobs=4가 100~1000 modules
/// 에서 더 빨라 4를 기본 총 스레드 수로 선택한다. cpu ≤ 4이면 기존 기본(cpu 수) 그대로;
/// 명시 --jobs 는 계속 존중한다.
const DEFAULT_THREAD_CAP = 4;

/// 기본(--jobs 미지정) async_limit *값* 을 cpu 수로 계산. null = 기본(cpu-1) 유지.
/// 순수 함수라 머신 독립적으로 단위 테스트 가능(아래 test). 총 스레드 = async_limit+1.
fn defaultAsyncLimitValue(cpu_count: usize) ?u32 {
    if (cpu_count <= DEFAULT_THREAD_CAP) return null; // 총 cpu ≤ cap → 기본 유지(무변경)
    return DEFAULT_THREAD_CAP - 1; // 메인 + (cap-1) 워커 = 총 DEFAULT_THREAD_CAP
}

/// `--jobs`(max_threads) → io 의 `async_limit` 매핑 (#4004). `bundle(io)` 는 io 를
/// 인터페이스로만 받아 동시성을 못 바꾸므로, io 를 *소유* 한 진입점(CLI main / NAPI
/// common)에서 빌드 전 `Threaded.setAsyncLimit` 으로 적용한다. async_limit 은 "메인 스레드
/// 제외 최대 풀 크기"라(총 스레드 = async_limit+1):
///   --jobs=0(미지정) → high-core 면 [[DEFAULT_THREAD_CAP]] 로 cap, 아니면 기본(cpu-1) 유지
///   --jobs=1 → `.nothing`(=0, inline 순차, 디버깅) / --jobs=N → `.limited(N-1)`.
/// 명시 `--jobs` 는 그대로 존중한다(cap 미적용 — 사용자가 의도적으로 고른 값).
pub fn asyncLimitForJobs(max_threads: u32) ?std.Io.Limit {
    if (max_threads != 0) return .limited(max_threads - 1);
    // 기본: vnode open 경합 회피로 총 스레드를 cap. getCpuCount 실패 시 기본 유지.
    const cpu = std.Thread.getCpuCount() catch return null;
    const val = defaultAsyncLimitValue(cpu) orelse return null;
    return .limited(val);
}

test "asyncLimitForJobs: 명시 --jobs 매핑 (#4004)" {
    try std.testing.expectEqual(@as(?std.Io.Limit, .limited(3)), asyncLimitForJobs(4));
    try std.testing.expectEqual(@as(?std.Io.Limit, .limited(0)), asyncLimitForJobs(1)); // inline 순차
}

test "defaultAsyncLimitValue: high-core 만 cap (vnode open 경합 회피)" {
    // 총 cpu ≤ cap(4) → 무변경(null). cap 초과 → 총 4 스레드(async_limit=3) 로 제한.
    try std.testing.expectEqual(@as(?u32, null), defaultAsyncLimitValue(2));
    try std.testing.expectEqual(@as(?u32, null), defaultAsyncLimitValue(4)); // 전형적 CI 러너
    try std.testing.expectEqual(@as(?u32, DEFAULT_THREAD_CAP - 1), defaultAsyncLimitValue(5));
    try std.testing.expectEqual(@as(?u32, DEFAULT_THREAD_CAP - 1), defaultAsyncLimitValue(8));
    try std.testing.expectEqual(@as(?u32, DEFAULT_THREAD_CAP - 1), defaultAsyncLimitValue(9));
    try std.testing.expectEqual(@as(?u32, DEFAULT_THREAD_CAP - 1), defaultAsyncLimitValue(16));
    try std.testing.expectEqual(@as(?u32, DEFAULT_THREAD_CAP - 1), defaultAsyncLimitValue(64));
}

pub const BundleOptions = struct {
    entry_points: []const []const u8,
    format: EmitOptions.Format = .esm,
    platform: Platform = .browser,
    external: []const []const u8 = &.{},
    /// Module Federation (#3318 P1-1). null = 비-MF 빌드(영향 0).
    mf: ?MfBundleConfig = null,
    minify_whitespace: bool = false,
    minify_identifiers: bool = false,
    minify_syntax: bool = false,
    /// 스코프 호이스팅 활성화 (import/export 제거 + 변수 리네임). false면 기존 동작.
    scope_hoist: bool = true,
    /// tree-shaking 활성화 (미사용 export/모듈 제거). scope_hoist가 true일 때만 동작.
    tree_shaking: bool = true,
    /// code splitting 활성화. true이면 dynamic import 경계에서 청크를 분리하고
    /// 공유 모듈을 공통 청크로 추출한다. 결과는 BundleResult.outputs에 다중 파일로 반환.
    code_splitting: bool = false,
    /// Rollup `output.inlineDynamicImports` — dynamic import target 을 importer 와 같은
    /// chunk 로 흡수하고 `import("./x")` 호출을 `__esm` 래퍼 init/exports 호출로 재작성.
    /// `code_splitting=true` 와 조합해야 의미 있음. 결과 번들은 단일 파일로 실행 가능.
    /// 보존 보장: namespace identity (`(await import(x)) === (await import(x))`),
    /// top-level side effect 1회 실행, live binding.
    inline_dynamic_imports: bool = false,
    /// 작은 common 청크 자동 병합 임계(바이트, 모듈 source 합 추정). 0=비활성.
    /// Rollup `output.experimentalMinChunkSize` 류. src.bits⊆dst.bits 인 경우만
    /// 병합해 over-fetch 없음. entry/manual/dynamic 청크는 보존.
    min_chunk_size: usize = 0,
    /// 사용자 정의 청크 분할 (Rollup `manualChunks` 호환 Phase 1 / #1027).
    /// code_splitting=true 일 때만 동작. 매칭된 모듈은 pseudo-entry 로 BFS 에 참여
    /// → transitive dependency 도 같은 청크로, dynamic import target 도 manual 우선.
    manual_chunks: []const types.ManualChunkEntry = &.{},
    /// Rollup `manualChunks(id)` 함수 시그니처 호환 (#1027 Phase 2).
    /// 모듈 경로마다 호출해 반환한 이름으로 동적 manual 청크 생성. null 반환이면 auto.
    /// resolver + record 공존 시 **resolver 결과 우선**.
    manual_chunks_resolver: ?types.ManualChunksResolveFn = null,
    /// resolver 에 전달할 user context (TSFN 핸들, 상태 포인터 등).
    manual_chunks_ctx: ?*anyopaque = null,
    /// dev mode: 각 모듈을 __zntc_register() 팩토리로 래핑하고
    /// HMR 런타임을 주입한다. import.meta.hot API 지원.
    dev_mode: bool = false,
    /// Lazy compilation (dev 전용, 온디맨드 청크 컴파일) — 브라우저가 실제로 요청하는
    /// 청크만 transform/codegen/emit 한다. `dev_mode + code_splitting` 조합 위에서 동작.
    /// 현재는 스캐폴딩(미소비) — 동작은 RFC `docs/RFC_LAZY_COMPILATION.md` 의 PR-2~ 에서 추가.
    lazy_compilation: bool = false,
    /// PR-3b-ii primitive: lazy_compilation 이어도 *이 경로들* 의 동적 import 타겟은 미파싱
    /// seed 로 deferred 하지 않고 즉시 parse(eager) 한다. 빈 slice(기본)면 기존 lazy 동작.
    /// 경로는 **resolver 가 내는 resolved 절대경로**와 정확히 일치(exact eql)해야 매칭된다
    /// (불일치 시 silent no-op=lazy 유지). on-demand caller 는 `graph.lazy_seeds[].path`
    /// (= 같은 resolved 경로)로 넘기면 일치. 슬라이스 borrow(caller 소유).
    /// 주의: 이 primitive 만으론 on-demand 가 완성되지 않는다 — 전체 (B) 는 shared-splitting-off
    /// + entry export-all-by-local 까지 필요(RFC §2.1/§6.3, PR-3b-ii 잔여).
    lazy_force_parse: []const []const u8 = &.{},
    /// dev mode에서 모듈 ID 생성 시 기준 경로 (상대 경로 계산용).
    root_dir: ?[]const u8 = null,
    /// React Fast Refresh 활성화. $RefreshReg$/$RefreshSig$ 주입.
    react_refresh: bool = false,
    /// styled-components 1st-party transform (compiler.styledComponents).
    styled_components: bool = false,
    /// styled-components.ssr 옵션 — false 면 componentId 생략 (displayName 만).
    /// `@next/swc` 의 compiler.styledComponents.ssr 와 동일.
    styled_components_ssr: bool = true,
    /// styled-components.minify 옵션 — CSS template whitespace collapse.
    styled_components_minify: bool = false,
    /// styled-components.fileName 옵션 — displayName 에 `<basename>__` prefix.
    styled_components_file_name: bool = true,
    /// styled-components.pure 옵션 — `/* @__PURE__ */` annotation 추가 (tree-shaking).
    styled_components_pure: bool = false,
    /// styled-components.namespace 옵션 — componentId 에 `<namespace>__` prefix.
    styled_components_namespace: []const u8 = "",
    /// styled-components.meaninglessFileNames 옵션 — displayName fallback basename list.
    styled_components_meaningless_file_names: []const []const u8 = &.{"index"},
    /// styled-components.topLevelImportPaths 옵션 — vendored fork import source list.
    styled_components_top_level_import_paths: []const []const u8 = &.{},
    /// styled-components.cssProp 옵션 — `<div css={...}>` extract (후속 PR 에서 transform 구현).
    styled_components_css_prop: bool = false,
    /// emotion 1st-party transform (compiler.emotion). 활성 시 css 템플릿에 autoLabel 적용.
    emotion: bool = false,
    /// emotion.autoLabel 모드 — `.never` / `.always` (default) / `.dev_only`.
    emotion_auto_label: @import("../transformer/transformer.zig").AutoLabelMode = .always,
    /// emotion.sourceMap 옵션 — true 면 css 템플릿 끝에 inline sourceMap 주석을 append.
    emotion_source_map: bool = false,
    /// emotion.labelFormat 옵션 — label 이름 포맷 템플릿 (e.g. `[filename]--[local]`).
    emotion_label_format: []const u8 = "",
    /// emotion.importMap re-export 케이스 단순화 — vendored emotion css source list.
    emotion_extra_css_sources: []const []const u8 = &.{},
    /// emotion.importMap re-export 케이스 단순화 — vendored emotion styled source list.
    emotion_extra_styled_sources: []const []const u8 = &.{},
    /// dev mode에서 per-module codes 수집 (HMR rebuild용). 초기 빌드에서는 false로 메모리 절감.
    collect_module_codes: bool = false,
    /// dev_mode + collect_module_codes incremental rebuild 의 풀 bundle output (`output`)
    /// concat 과 sourcemap finalize 를 skip 한다. RN HMR client 는 module_dev_codes 만
    /// 사용하므로 풀 bundle 은 첫 빌드에서만 필요. wall ~57ms 절감 (565 module fixture
    /// 측정). caller 가 outfile 을 dev server 에서 file-based serve 하면 활성화 금지.
    skip_bundle_output: bool = false,
    /// `watch()` API 의 *initial* 빌드 결과를 outdir 에 쓰지 않는다 (#3779 follow-up).
    /// caller 가 이미 별도 `build()` 로 outdir 를 채워 둔 상태에서 watch handle 만 띄울 때
    /// 사용 — runServe 가 그 패턴 (`runBundle` 1회 + `watch()`). incremental rebuild 의 출력
    /// 동작은 `skip_bundle_output` (incremental 자동 설정) 으로 별도 제어되므로, 본 옵션은
    /// 오직 initial 단계만 영향. caller 가 outdir 를 미리 준비하지 않으면 dev server 가
    /// 404 — 위험은 caller 책임. bundler 자체는 이 옵션을 보지 않고 watch.zig 만 사용.
    skip_initial_output: bool = false,
    /// define 글로벌 치환 (--define:KEY=VALUE)
    define: []const @import("../transformer/transformer.zig").DefineEntry = &.{},
    /// legacy decorator 변환 (--experimental-decorators / tsconfig)
    experimental_decorators: bool = false,
    /// emitDecoratorMetadata: __metadata 호출 주입 (NestJS/Angular DI)
    emit_decorator_metadata: bool = false,
    /// `import { x } from 'mod'` cherry-pick 분해 매핑. babel-plugin-lodash 동등 (#2393).
    module_specifier_map: []const @import("../transformer/transformer.zig").ModuleSpecifierMapEntry = &.{},
    /// useDefineForClassFields=false (tsconfig)
    use_define_for_class_fields: bool = true,
    /// verbatimModuleSyntax=true (tsconfig/CLI): unused value import를 elide하지 않음.
    verbatim_module_syntax: bool = false,
    /// Unsupported features bitmask (ES/엔진 타겟에서 변환됨)
    unsupported: compat.UnsupportedFeatures = .{},
    /// --rn-version 으로 지정된 RN 버전별 정밀 다운레벨 매트릭스 (진실 소스 = RN 문서).
    /// null 이면 applyPlatformPreset 가 blunt fromHermesPreset 적용(기존 동작),
    /// non-null 이면 이 값을 unsupported 로 사용.
    rn_version_matrix: ?compat.UnsupportedFeatures = null,
    /// package.json exports 커스텀 조건 (--conditions, esbuild 호환)
    conditions: []const []const u8 = &.{},
    /// symlink를 따라가지 않고 링크 자체 경로로 해석 (--preserve-symlinks)
    preserve_symlinks: bool = false,
    /// 일반 node_modules 탐색 실패 시 source_dir 의 realpath 디렉토리로 한 번 더 탐색
    /// (RN/pnpm peer sibling fallback). `preserve_symlinks` 와 직교.
    resolve_symlink_siblings: bool = false,
    /// Metro `resolver.disableHierarchicalLookup` 호환 — parent dir walk-up 차단.
    /// monorepo 에서 dependency hoisting 강제 또는 워크스페이스 루트 외부의
    /// `node_modules` 가 탐색되는 것을 차단할 때 사용.
    disable_hierarchical_lookup: bool = false,
    /// import 경로 별칭 (--alias:K=V). resolve 시 specifier 앞부분을 치환.
    alias: []const types.AliasEntry = &.{},
    /// external 지정자를 **다른 이름으로 방출** (--external-alias:K=V, #4616).
    /// rollup `output.paths` / webpack object-form `externals` 대응. 해석은 건드리지 않고
    /// emit 시점의 지정자만 바꾼다.
    external_alias: []const types.AliasEntry = &.{},
    /// tsconfig `paths` (절대 경로로 정규화된 형태). `*` wildcard + 다중 후보 순차 시도.
    /// alias 보다 먼저 매칭되며, resolver 가 파일 존재 확인까지 수행.
    ts_paths: []const @import("../config.zig").TsConfig.PathEntry = &.{},
    /// Fallback (webpack resolve.fallback / Metro extraNodeModules). 해석 실패 시에만 적용.
    fallback: []const types.FallbackEntry = &.{},
    /// Metro resolver.blockList 호환 — 매칭되는 절대 경로는 해석 차단.
    block_list: []const []const u8 = &.{},
    /// Metro AssetRegistry 모듈 경로. null이면 일반 URL 문자열 export (웹/esbuild 방식).
    /// 설정 시 file/copy 로더가 `module.exports = require("<path>").registerAsset({...})` 형태로 래핑.
    /// RN 플랫폼 프리셋에서 "react-native/Libraries/Image/AssetRegistry"로 자동 설정.
    asset_registry: ?[]const u8 = null,
    /// Metro `projectRoot` 호환 — asset httpServerLocation 계산의 기준 디렉토리.
    /// 미설정 시 entry_dir에서 위로 올라가며 첫 package.json 위치를 자동 감지.
    /// 모노레포의 packages/app/처럼 entry가 깊을 때 정확한 패키지 루트를 잡는다.
    project_root: []const u8 = "",
    /// 에셋/청크 URL prefix (--public-path). 동적 import 경로에 적용.
    public_path: []const u8 = "",
    /// 번들 출력 앞에 삽입할 텍스트 (--banner:js)
    banner_js: ?[]const u8 = null,
    /// 번들 출력 뒤에 삽입할 텍스트 (--footer:js)
    footer_js: ?[]const u8 = null,
    /// 포맷 wrapper 내부 코드 앞에 삽입할 텍스트 (Rollup output.intro)
    intro_js: ?[]const u8 = null,
    /// 포맷 wrapper 내부 코드 뒤에 삽입할 텍스트 (Rollup output.outro)
    outro_js: ?[]const u8 = null,
    /// IIFE 포맷에서 export를 바인딩할 글로벌 변수명 (--global-name)
    global_name: ?[]const u8 = null,
    /// IIFE external → 전역 식별자 매핑 (--globals, rollup `output.globals` 호환, #1824).
    /// emitter 가 IIFE factory 호출 인자로 사용. 매핑되지 않은 external 은 에러.
    globals: []const types.GlobalEntry = &.{},
    /// rollup 식 `output: [...]` multi-format emit 설정. 빈 슬라이스면 기존
    /// `format`/`globals` 를 fallback 으로 단일 default 합성. 길이 ≥ 2 시 같은
    /// module graph 를 N format 으로 reemit (후속 활성). 본 epic 단계에서는 dormant
    /// — bundler 가 항상 단일 emit 경로 사용.
    output: []const types.OutputConfig = &.{},
    /// 출력 파일 확장자 오버라이드 (--out-extension:.js=.mjs)
    out_extension_js: ?[]const u8 = null,
    /// 소스맵 관련 옵션 묶음 (enable/debug_ids/function_map/lazy/source_root/sources_content).
    /// 정의는 `src/codegen/sourcemap.zig` 의 `SourceMapOptions`.
    sourcemap: @import("../codegen/sourcemap.zig").SourceMapOptions = .{},
    /// 출력 파일명 (소스맵 참조용)
    output_filename: []const u8 = "bundle.js",
    /// 출력 디렉터리 (#3795). `watch()` worker 가 outputs[].path 를 outdir-relative 로
    /// 받아도 outdir 정보가 없으면 cwd 기준 fallback — JS 측 caller 가 명시한 outdir 와
    /// 어긋날 위험. 기본 빈 문자열 = "디렉터리 명시 없음". bundler 자체는 path 생성 시
    /// 이 필드를 보지 않고 (entry-relative 그대로), `watch.zig` 의 createFile 호출에서
    /// outdir 와 join 한다.
    outdir: []const u8 = "",
    /// UTF-8 문자를 이스케이프하지 않고 그대로 출력 (--charset=utf8)
    charset_utf8: bool = false,
    /// 엔트리 청크 파일명 패턴 (--entry-names, 기본: "[dir]/[name]")
    /// PR B-4b sub-2 (breaking): default 가 `[name]` 에서 `[dir]/[name]` 로
    /// 변경 (esbuild parity). 두 entry 가 같은 stem (예: pages/a/index.tsx +
    /// pages/b/index.tsx) 일 때 entry_dir 기준 상대 디렉토리(`pages/a`, `pages/b`)
    /// 가 자동으로 출력 경로에 prefix → 청크 path collision 자동 회피. 사용자가
    /// 명시적으로 `--entry-names=[name]` 을 지정하면 옛 평면 동작.
    /// `[dir]` 토큰은 sanitize 거친 entry_dir-relative dir (chunk.zig:
    /// entryRelativeDir) — 빈 dir 이면 leading-slash skip(esbuild parity).
    entry_names: []const u8 = "[dir]/[name]",
    /// 공통 청크 파일명 패턴 (--chunk-names, 기본: "[name]-[hash]")
    /// 일반·manual chunk 는 entry 가 아니라 dir 정보가 없어 `[dir]` 토큰 미사용.
    chunk_names: []const u8 = "[name]-[hash]",
    /// 에셋 파일명 패턴 (--asset-names, 기본: "[name]-[hash]")
    asset_names: []const u8 = "[name]-[hash]",
    /// 이 크기(byte) 이하의 asset 은 별도 파일 대신 data URL 로 인라인
    /// (--asset-inline-limit, 기본 4096 = Vite assetsInlineLimit). 0 = 인라인 끔.
    /// 확장자 기본 테이블로 `.file` 이 된 자산에만 적용 (#4466).
    asset_inline_limit: u32 = types.default_asset_inline_limit,
    /// CSS 출력 파일명 패턴 (--css-names, 기본: "[dir]/[name]")
    /// PR B-4b sub-2: entry_names 와 일관성을 위해 같이 `[dir]/[name]`. CSS
    /// 측 [dir] 토큰 처리는 PR B-2 / B-3 의 applyCssChunkNameWithDir 가 담당.
    css_names: []const u8 = "[dir]/[name]",
    /// 확장자별 로더 오버라이드 (--loader:.png=file)
    loader_overrides: []const types.LoaderOverride = &.{},
    /// legal comments 처리 모드 (--legal-comments)
    legal_comments: types.LegalComments = .default,
    /// metafile JSON 생성 (--metafile)
    metafile: bool = false,
    /// `--mangle-report=<path>` — mangler property 측정 JSON 저장 (#1760).
    /// `minify_identifiers=true` 일 때만 의미 있음 (그 외에는 빈 report).
    mangle_report_path: ?[]const u8 = null,
    /// #3423 P2-3: MF 무결성 sidecar Ed25519 서명 키(raw 32B seed base64
    /// 파일). null=서명 미산출(opt-in).
    mf_sign_key_path: ?[]const u8 = null,
    /// 번들 분석 출력 (--analyze). metafile을 내부적으로 강제 활성화.
    analyze: bool = false,
    /// 모든 모듈에 자동 import (--inject:./file.js). 절대 경로 목록.
    inject: []const []const u8 = &.{},
    /// 엔트리 모듈 직전에 실행할 모듈 (--run-before-main). 절대 경로 목록.
    /// Metro의 runBeforeMainModule과 동일 역할. inject와 같은 메커니즘으로
    /// 엔트리 의존성에 추가되어 먼저 실행된다.
    run_before_main: []const []const u8 = &.{},
    /// core-js runtime polyfill graph plan. JS wrapper computes target candidates,
    /// native graph selects usage-mode roots after parse/semantic.
    runtime_polyfills: ?runtime_polyfills.Plan = null,
    /// 번들 시작 시 즉시 실행 폴리필 (--polyfill). 절대 경로 목록.
    /// 파일 내용을 IIFE로 감싸서 런타임 헬퍼 앞에 인라인. 모듈 그래프에 미포함.
    polyfills: []const []const u8 = &.{},
    /// 예약 전역 식별자 (--global-identifier). scope hoisting 시 이 이름을 모듈 변수로
    /// 사용하지 않도록 리네이밍. RN의 polyfillGlobal()로 등록되는 이름 충돌 방지.
    global_identifiers: []const []const u8 = &.{},
    /// --shim-missing-exports: 존재하지 않는 export를 import할 때 에러 대신 undefined 제공.
    /// 롤다운 호환 — missing export에 대해 `var xxx = void 0;` shim 변수를 생성.
    shim_missing_exports: bool = false,
    /// --keep-names: minify 시 함수/클래스의 .name 프로퍼티 보존
    keep_names: bool = false,
    /// 플러그인 배열 (resolveId, load, transform, renderChunk, generateBundle 훅)
    plugins: []const plugin_mod.Plugin = &.{},
    /// 최대 워커 스레드 수. 0이면 기본값(CPU 코어 수). 1이면 단일 스레드.
    max_threads: u32 = 0,
    /// Flow 모드 강제 활성화 (--flow). @flow pragma 없이도 .js/.jsx를 Flow로 파싱.
    flow: bool = false,
    /// .js 파일에서도 JSX 파싱 활성화 (--platform=react-native 프리셋).
    jsx_in_js: bool = false,
    /// JSX 런타임 모드 (--jsx=classic|automatic|automatic-dev)
    jsx_runtime: @import("../codegen/codegen.zig").JsxRuntime = .classic,
    /// classic 모드 JSX factory (--jsx-factory)
    jsx_factory: []const u8 = "React.createElement",
    /// classic 모드 Fragment factory (--jsx-fragment)
    jsx_fragment: []const u8 = "React.Fragment",
    /// automatic 모드 import source (--jsx-import-source)
    jsx_import_source: []const u8 = "react",
    /// 커스텀 확장자 탐색 순서 (--resolve-extensions). 비어있으면 기본값 사용.
    resolve_extensions: []const []const u8 = &.{},
    /// package.json 필드 해석 순서 (--main-fields). 비어있으면 기본 (module → main).
    main_fields: []const []const u8 = &.{},
    /// Object.defineProperty에 configurable: true 추가 (RN/Hermes 호환).
    /// --platform=react-native에서 자동 활성화.
    configurable_exports: bool = false,
    /// strict execution order: __esm factory 밖으로 함수 호이스팅 금지.
    /// Babel worklet 등이 function → var로 변환하면 init 순서가 깨지므로,
    /// 모든 코드를 factory 안에 유지. --platform=react-native에서 자동 활성화.
    strict_execution_order: bool = false,
    /// Metro `guardedLoadModule` 호환: entry trigger 호출을 try/catch +
    /// `ErrorUtils.reportFatalError(e)` 로 wrap. 자세한 설명은
    /// `EmitOptions.entry_error_guard`. RN preset 자동 활성.
    entry_error_guard: bool = false,
    /// Prologue 에 `console.error` setter intercept 주입 — RegExp source string 배열 의
    /// 어느 하나라도 match 하면 silent swallow. `entry_error_guard` 와 직교. consumer 가
    /// 환경 (e.g. expo) 감지 후 패턴 주입. 비어있으면 wrap 자체 emit X.
    silent_console_error_patterns: []const []const u8 = &.{},
    /// Reanimated worklet 네이티브 변환. --platform=react-native에서 자동 활성화.
    worklet_transform: bool = false,
    /// worklet의 `__pluginVersion` 값. null이면 ZNTC 기본 상수 사용.
    /// Reanimated dev mode runtime이 jsVersion과 대조하므로 사용자의 react-native-worklets
    /// 패키지 버전을 그대로 전달해야 런타임 mismatch 에러 없음.
    worklet_plugin_version: ?[]const u8 = null,
    /// RN view config codegen — `*NativeComponent.{js,ts}` 의 codegenNativeComponent
    /// 호출을 inline view config 로 교체 (#2348). --platform=react-native 에서 자동 활성.
    codegen_transform: bool = false,
    /// PR-3: HMR 위상 보존에서 plugin 게이트를 완화하는 opt-in 신호 — 이 빌드의 모든 user
    /// plugin 이 결정적·모듈별 순수임을 호출자(RN preset)가 보장. graph.preserve_safe_plugins 로 mirror.
    preserve_safe_plugins: bool = false,
    /// 증분 빌드용 모�� 파싱 캐시. null이면 매번 전체 파싱.
    /// IncrementalBundler가 소유하고 빌드 간 보존한다.
    module_store: ?*@import("module_store.zig").PersistentModuleStore = null,
    /// Watcher 가 이번 rebuild 동안 변경됐다고 보고한 절대경로 set (Issue #1727 §3).
    /// 주입되면 `graph.buildIncremental` 이 set 에 없는 모듈의 mtime stat syscall 을 skip
    /// — cached mtime 을 신뢰. 수백 모듈 규모에서 graphDiscover 주 병목이었음.
    /// null 이면 initial build / CLI / 변경 정보 없음 → 전체 stat (기존 동작).
    changed_files: ?*const std.StringHashMapUnmanaged(void) = null,
    /// Compiled output cache. HMR/watch 에서 변경 안 된 모듈의 emit 을 스킵.
    /// IncrementalBundler 가 소유.
    compiled_cache: ?*@import("compiled_cache.zig").CompiledOutputCache = null,
    /// #4438 디스크 캐시 모듈 store(parse/semantic 영속화) — 테스트/직접 주입용 포인터(caller 소유).
    /// 일반 경로는 아래 `disk_cache_dir` 로 bundler 가 내부 store(`owned_disk_cache`)를 생성/소유한다.
    disk_module_cache: ?*@import("disk_module_store.zig").DiskModuleStore = null,
    /// #4438 디스크 캐시 디렉토리(opt-in, 정식 표면). non-null 이면 bundler 가 그 경로에
    /// DiskModuleStore 를 생성해 parse/semantic 을 영속화 → 다음 cold build 가 parse 스킵(hit).
    /// CLI `--disk-cache`(기본 node_modules/.cache/zntc) / `--cache-dir <path>`, config·NAPI `cache`.
    /// `disk_module_cache`(직접 주입)보다 우선.
    disk_cache_dir: ?[]const u8 = null,
    /// HMR rename 재사용 활성 (perf/hmr-link-rename-reuse). true + `preserved_renames`
    /// present + 가드 통과 시 `computeRenames`(전체 모듈 top-level 이름 deconflict, ~106ms)
    /// 를 skip 하고 초기 빌드의 rename_table 을 재주입한다. IncrementalBundler 가
    /// HMR-incremental 브랜치에서만 set — 초기/비-dev/splitting 경로는 영향 0(additive+gated).
    reuse_renames: bool = false,
    /// 재사용할 보존 스냅샷 (borrowed, IncrementalBundler 소유). `reuse_renames=true`
    /// 일 때만 의미. null 이면 가드 평가 없이 기존 computeRenames.
    preserved_renames: ?*const @import("symbol.zig").PreservedRenames = null,
    /// perf/hmr-graph-topology-reuse Phase B — 위상(topology) 보존 모드.
    /// `external_graph` (initWithGraph) 와 함께일 때만 의미. true 면 (1) bundle() 이 매
    /// 빌드 graph 를 전량 clear(prepareForPreservedRebuild)하지 않고 graph.buildIncrementalPreserved
    /// 가 변경 모듈만 선택 재파싱(edge-reuse short-circuit, 위상 변화 시 내부 full fallback),
    /// (2) `transferModulesToStore` 를 비활성(graph 가 parse_arena 단독 owner — store 양도 0).
    /// IncrementalBundler.enable_persistence / RN watch worker 가 set. default false → Phase A 동작.
    preserve_topology: bool = false,
    /// 활성화할 디버그 로그 카테고리 (ZNTC_DEBUG env 와 합집합).
    /// 예: `&.{"compiled_cache", "hmr"}`. 카테고리 enum 은 `src/debug_log.zig` 참조.
    debug: []const []const u8 = &.{},
    /// --outbase: 엔트리 포인트 공통 기준 경로
    outbase: ?[]const u8 = null,
    /// --packages=external: 모든 bare import를 external 처리
    packages_external: bool = false,
    /// --ignore-annotations: @__PURE__, sideEffects 등 어노테이션 무시
    ignore_annotations: bool = false,
    /// --jsx-side-effects: 미사용 JSX를 tree-shake하지 않음
    jsx_side_effects: bool = false,
    /// --drop-labels: 제거할 labeled statement의 라벨 이름 목록
    drop_labels: []const []const u8 = &.{},
    /// `--drop=console` (#2155). console 호출 expression statement 를 transformer 에서 제거.
    drop_console: bool = false,
    /// `--drop=debugger` (#2155). `debugger;` statement 를 transformer 에서 제거.
    drop_debugger: bool = false,
    /// CJS / UMD entry export 출력 형식 (#2159). ESM 출력에서는 무시.
    output_exports: OutputExports = .auto,
    /// --pure:NAME: 순수 함수로 마킹할 글로벌 함수명 목록
    pure: []const []const u8 = &.{},
    /// --tsconfig-raw: tsconfig.json 인라인 오버라이드 JSON
    tsconfig_raw: ?[]const u8 = null,
    /// --node-paths: NODE_PATH 추가 탐색 경로
    node_paths: []const []const u8 = &.{},
    /// --line-limit: 줄 길이 제한 (0=무제한)
    line_limit: u32 = 0,
    /// --preserve-modules: 모듈 1개 = 출력 파일 1개 (라이브러리 빌드용).
    /// code_splitting과 동일한 다중 파일 출력 경로를 사용한다.
    preserve_modules: bool = false,
    /// --preserve-modules-root: 출력 디렉토리 구조의 기준 경로.
    /// 이 경로를 기준으로 상대 경로를 계산하여 출력 파일 구조를 결정한다.
    /// null이면 엔트리 포인트들의 공통 부모 디렉토리를 자동 계산.
    preserve_modules_root: ?[]const u8 = null,

    pub const AliasEntry = types.AliasEntry;
};

pub const BundleResult = struct {
    /// Only module updates and assets are publishable when the emitter skipped concatenation.
    module_delta: bool = false,
    /// 번들 출력 내용 (단일 파일). code_splitting=false일 때 사용. allocator 소유.
    output: []const u8,
    /// 소스맵 JSON (V3). null이면 소스맵 미생성 혹은 lazy 경로. allocator 소유.
    sourcemap: ?[]const u8 = null,
    /// Lazy 번들 sourcemap builder (Issue #1727 Phase B).
    /// `BundleOptions.lazy_sourcemap = true` 일 때 `sourcemap` 대신 이 포인터로 builder 를 이관.
    /// NAPI handle 이 보관하고 `getBundleSourceMap()` 호출 시 `generateJSON` 수행.
    /// `BundleResult.deinit` 시 builder.deinit() + destroy.
    sourcemap_builder: ?*@import("../codegen/sourcemap.zig").SourceMapBuilder = null,
    /// 다중 출력 파일. code_splitting=true일 때 사용. allocator 소유.
    /// null이면 단일 파일 모드 (output 필드 사용).
    outputs: ?[]OutputFile = null,
    /// Multi-format emit 결과 (`BundleOptions.output.len >= 2` 시 사용). allocator 소유.
    /// null 이면 단일 format 모드 (`output`/`outputs` 필드 사용). 첫 entry 의 결과가
    /// `output` 필드에 alias 로 노출되어 backward-compat.
    outputs_by_format: ?[]types.FormatOutput = null,
    /// 빌드 중 발생한 진단 메시지들. deep copy — 내부 문자열도 allocator 소유.
    diagnostics: ?[]OwnedDiagnostic,
    /// 번들에 포함된 모든 모듈의 절대 경로. allocator 소유. dev server watch용.
    module_paths: ?[]const []const u8 = null,
    /// PR-3b-iii (lazy compilation): 이 빌드에서 미파싱 lazy seed 로 남은 동적 import
    /// 타겟들의 절대 경로(`graph.lazy_seeds[].path`). `lazy_compilation` 빌드에서만 채워짐
    /// (아니면 null). dev server 가 on-demand 라우트의 *역참조* 에 쓴다 — 요청된 청크 이름
    /// `<stem>-<pathhash>.js` 의 pathhash(=truncate(Wyhash(path))) 를 이 목록과 매칭해
    /// force-parse 할 seed 경로를 찾는다. allocator 소유 — `deinit` 이 해제.
    lazy_seed_paths: ?[]const []const u8 = null,
    /// dev mode: JS 모듈별 __zntc_register(...) 코드. HMR 모듈 단위 업데이트용.
    /// id로 매칭 (module_paths와 인덱스 대응 아님). allocator 소유.
    module_dev_codes: ?[]const ModuleDevCode = null,
    /// asset 파일 출력 (file/copy 로더). allocator 소유.
    /// JS 청크와 별도로 출력 디렉토리에 복사해야 하는 파일들.
    asset_outputs: ?[]OutputFile = null,
    /// RN AssetRegistry.registerAsset 호출에 emit 된 asset metadata.
    /// `rn-asset-copy` 가 bundle string 파싱 없이 직접 사용.
    /// allocator 소유 (strings + scales slice).
    rn_asset_metadata: ?[]RnAssetMetadata = null,
    /// metafile JSON (--metafile). allocator 소유.
    metafile_json: ?[]const u8 = null,
    /// 파이프라인 단계별 타이밍 (ns). 항상 측정 — 워치 모드 관측성용.
    timings: BundleTimings = .{},
    /// 증분 빌드에서 실제로 재파싱된 모듈 수.
    /// non-incremental 빌드에서는 `null` (전체 파싱). HMR 관측성용.
    reparsed_modules: ?usize = null,
    /// 재파싱된 모듈의 path 목록. allocator 소유, `BundleResult.deinit` 이 해제.
    /// HMR 페이로드에서 cache-hit 모듈을 필터링할 때 사용 — canonical-name
    /// 비결정성으로 rebuild 간 emit 이 달라지는 phantom update 방지.
    reparsed_paths: ?[]const []const u8 = null,

    /// HMR rename 재사용 스냅샷 (perf/hmr-link-rename-reuse). `computeRenames` 가
    /// **실제로 실행된** 빌드(초기 빌드 / 가드 fallback)에서만 채워진다 — 재사용-hit
    /// 빌드는 새 deconflict 를 안 했으니 기존 스냅샷을 그대로 유지(여기 null)한다.
    /// 소유권은 caller(IncrementalBundler)로 이전 — `result.deinit` 전에 move 하지 않으면
    /// `deinit` 이 arena 를 해제한다. `rename_snapshot.?.deinit()` 으로 정리.
    rename_snapshot: ?@import("symbol.zig").PreservedRenames = null,

    /// F5 보수적 fail-safe: `computeRenames` 가 실제로 실행됐으나(초기/fallback)
    /// `buildRenameSnapshot` 이 불완전 스냅샷을 폐기(null 반환)한 빌드를 표시한다.
    /// 이 경우 `rename_snapshot` 은 null 이지만 **reuse-hit 의 null 과 의미가 정반대** —
    /// reuse-hit 은 "새 deconflict 없음 → 기존 보존본 유지", invalidated 는 "fallback
    /// 재계산했는데 capture 실패 → 기존(stale) 보존본을 **drop** 해야 함"이다. caller
    /// (IncrementalBundler/watch)가 이 둘을 구분해, invalidated 면 preserved_renames 를
    /// 버려 다음 빌드가 또 fallback→capture 를 시도하게 한다. 이 플래그가 없으면 stale
    /// 보존본이 살아남아 다음 reuse-hit 에 잘못 주입될 수 있다(silent wrong-binding).
    rename_snapshot_invalidated: bool = false,

    /// 단계별 빌드 시간 (나노초).
    pub const BundleTimings = struct {
        /// resolve + parse + finalize (graph build)
        graph_ns: u64 = 0,
        /// scope hoisting + linking
        link_ns: u64 = 0,
        /// tree-shaking
        shake_ns: u64 = 0,
        /// transform + codegen
        emit_ns: u64 = 0,
    };

    /// ns → ms 변환 헬퍼 (타이밍 노출 공용).
    pub fn nsToMs(ns: u64) f64 {
        return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
    }

    /// dev mode에서 모듈별 HMR 업데이트 코드. types.ModuleDevCode의 별칭.
    pub const ModuleDevCode = types.ModuleDevCode;

    /// 문자열 필드를 소유하는 diagnostic (graph 해제 후에도 유효).
    pub const OwnedDiagnostic = struct {
        blocks_output: bool = false,
        /// Optional byte span; EMPTY producer spans keep the legacy file-only shape.
        span: ?@import("../lexer/token.zig").Span = null,
        /// Human-readable one-based line and zero-based byte column.
        line: ?u32 = null,
        column: ?u32 = null,
        code: BundlerDiagnostic.ErrorCode,
        severity: BundlerDiagnostic.Severity,
        message: []const u8,
        file_path: []const u8,
        step: BundlerDiagnostic.Step,
        suggestion: ?[]const u8,
    };

    pub fn deinit(self: *const BundleResult, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
        if (self.sourcemap) |sm| allocator.free(sm);
        if (self.sourcemap_builder) |sm| sm.destroy(allocator);
        if (self.outputs) |outs| {
            for (outs) |o| o.deinit(allocator);
            allocator.free(outs);
        }
        if (self.outputs_by_format) |by| {
            for (by) |fo| {
                // 첫 entry 의 output/sourcemap 은 result.output/sourcemap 으로 move 됐을 수 있음 —
                // 빈 슬라이스 (len 0) free 는 allocator 별 동작 차이 회피.
                if (fo.output.len > 0) allocator.free(fo.output);
                if (fo.sourcemap) |sm| allocator.free(sm);
            }
            allocator.free(by);
        }
        if (self.diagnostics) |diags| {
            for (diags) |d| {
                allocator.free(d.message);
                allocator.free(d.file_path);
                if (d.suggestion) |s| allocator.free(s);
            }
            allocator.free(diags);
        }
        if (self.module_paths) |paths| {
            for (paths) |p| allocator.free(p);
            allocator.free(paths);
        }
        if (self.lazy_seed_paths) |paths| {
            for (paths) |p| allocator.free(p);
            allocator.free(paths);
        }
        if (self.reparsed_paths) |paths| {
            for (paths) |p| allocator.free(p);
            allocator.free(paths);
        }
        if (self.module_dev_codes) |codes| {
            ModuleDevCode.freeAll(codes, allocator);
        }
        if (self.asset_outputs) |outs| {
            for (outs) |o| {
                allocator.free(o.path);
                allocator.free(o.contents);
            }
            allocator.free(outs);
        }
        if (self.rn_asset_metadata) |metas| {
            for (metas) |m| graph_assets.freeRnAssetMetadata(allocator, m);
            allocator.free(metas);
        }
        if (self.metafile_json) |mf| allocator.free(mf);
        if (self.rename_snapshot) |snap| {
            // arena 소유 — caller 가 move 하지 않았으면 여기서 해제. const-self 라 로컬
            // 복사본에 대고 deinit (arena 핸들은 값이라 복사돼도 같은 backing 을 가리킴).
            var s = snap;
            s.deinit();
        }
    }

    pub fn hasErrors(self: *const BundleResult) bool {
        const diags = self.diagnostics orelse return false;
        for (diags) |d| {
            if (d.severity == .@"error") return true;
        }
        return false;
    }

    pub fn getDiagnostics(self: *const BundleResult) []const OwnedDiagnostic {
        return self.diagnostics orelse &[_]OwnedDiagnostic{};
    }
};

/// react-refresh/runtime 의 entry 모듈(`react-refresh/runtime.js`) 경로인지 판별한다.
/// RN 의 setUpReactRefresh 가 `require('react-refresh/runtime')` 로 로드하는 바로 그 모듈이라,
/// 이 모듈의 dev_id 를 __zntc_resolveRefresh 에 넘겨야 동일 인스턴스를 공유할 수 있다.
/// (pnpm `.pnpm/react-refresh@.../node_modules/react-refresh/runtime.js` 도 endsWith 로 매칭.)
fn isReactRefreshRuntimePath(path: []const u8) bool {
    if (std.mem.indexOf(u8, path, "react-refresh") == null) return false;
    return std.mem.endsWith(u8, path, "/react-refresh/runtime.js") or
        std.mem.endsWith(u8, path, "\\react-refresh\\runtime.js");
}

fn diagnosticSpanBelongsToSource(span: @import("../lexer/token.zig").Span, source_len: usize) bool {
    return span.end >= span.start and span.end <= source_len and (span.start != 0 or span.end != 0);
}

test "owned diagnostic coordinates reject invalid and out of source spans" {
    try std.testing.expect(diagnosticSpanBelongsToSource(.{ .start = 2, .end = 5 }, 5));
    try std.testing.expect(diagnosticSpanBelongsToSource(.{ .start = 5, .end = 5 }, 5));
    try std.testing.expect(!diagnosticSpanBelongsToSource(.{ .start = 0, .end = 0 }, 5));
    try std.testing.expect(!diagnosticSpanBelongsToSource(.{ .start = 4, .end = 3 }, 5));
    try std.testing.expect(!diagnosticSpanBelongsToSource(.{ .start = 2, .end = 6 }, 5));
}

test "owned diagnostic nonmodule span stays absent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var cache = ResolveCache.init(alloc, .{});
    var graph = ModuleGraph.init(alloc, &cache);
    const diagnostics = [_]types.BundlerDiagnostic{.{
        .code = .arrow_private_dynamic_scope,
        .severity = .@"error",
        .message = "unsupported retained private syntax",
        .step = .transform,
        .file_path = "not-a-source-module.cjs",
        .span = .{ .start = 2, .end = 5 },
    }};
    var dest: [1]BundleResult.OwnedDiagnostic = undefined;
    var filled: usize = 0;
    try copyDiagnostics(alloc, &dest, &diagnostics, &filled, &graph);
    try std.testing.expectEqual(@as(usize, 1), filled);
    try std.testing.expect(dest[0].span == null);
    try std.testing.expect(dest[0].line == null and dest[0].column == null);
    var module = @import("module.zig").Module.init(@fromBackingInt(0), "source.cjs");
    module.source = "value";
    try graph.modules.append(alloc, module);
    try graph.path_to_module.put(alloc, "source.cjs", @fromBackingInt(0));
    for ([_]@import("../lexer/token.zig").Span{
        .{ .start = 4, .end = 3 },
        .{ .start = 2, .end = 6 },
        .{ .start = 0, .end = 0 },
    }) |invalid_span| {
        var diagnostic = diagnostics[0];
        diagnostic.file_path = "source.cjs";
        diagnostic.span = invalid_span;
        filled = 0;
        try copyDiagnostics(alloc, &dest, &.{diagnostic}, &filled, &graph);
        try std.testing.expect(dest[0].span == null);
        try std.testing.expect(dest[0].line == null and dest[0].column == null);
    }
}

/// BundlerDiagnostic 을 allocator-owned OwnedDiagnostic 으로 deep copy 해 `dest` 에 채운다.
/// `filled` 는 이미 채워진 item 수 — 루프 내부에서 매 entry 성공 후 증가한다 (호출자의
/// errdefer 가 부분 할당분을 정확히 해제할 수 있도록).
fn copyDiagnostics(
    allocator: std.mem.Allocator,
    dest: []BundleResult.OwnedDiagnostic,
    src: []const types.BundlerDiagnostic,
    filled: *usize,
    graph: *ModuleGraph,
) !void {
    for (src) |d| {
        var validated_span: ?@import("../lexer/token.zig").Span = null;
        var line: ?u32 = null;
        var column: ?u32 = null;
        if (d.span.end >= d.span.start and (d.span.start != 0 or d.span.end != 0)) {
            if (d.captured_location) |captured| {
                if (std.meta.eql(captured.span, d.span) and
                    diagnosticSpanBelongsToSource(d.span, captured.source_length) and
                    captured.line > 0 and captured.line <= captured.source_length +| 1 and
                    captured.column <= captured.source_length)
                {
                    validated_span = d.span;
                    line = captured.line;
                    column = captured.column;
                }
            } else if (graph.path_to_module.get(d.file_path)) |module_index| {
                const module = graph.modules.at(module_index.toU32());
                if (diagnosticSpanBelongsToSource(d.span, module.source.len)) {
                    validated_span = d.span;
                }
                if (validated_span != null and module.line_offsets.len > 0) {
                    const source_info: @import("../rich_diagnostic.zig").SourceInfo = .{ .source = module.source, .line_offsets = module.line_offsets };
                    const location = source_info.getLineColumn(d.span.start);
                    line = location.line + 1;
                    column = location.column;
                }
            }
        }
        const message = try allocator.dupe(u8, d.message);
        errdefer allocator.free(message);
        const file_path = try allocator.dupe(u8, d.file_path);
        errdefer allocator.free(file_path);
        const suggestion = if (d.suggestion) |text| try allocator.dupe(u8, text) else null;
        errdefer if (suggestion) |text| allocator.free(text);
        dest[filled.*] = .{
            .blocks_output = d.blocks_output,
            .span = validated_span,
            .line = line,
            .column = column,
            .code = d.code,
            .severity = d.severity,
            .message = message,
            .file_path = file_path,
            .step = d.step,
            .suggestion = suggestion,
        };
        filled.* += 1;
    }
}

/// `ZNTC_DEBUG=module_stats` 진단: 모듈 분류 히스토그램 (docs/DEBUG.md §1).
/// node_modules dep 중 JSX/decorator/TS-feature 없는 모듈이 얼마나 되고 그 중 semantic 데이터를
/// 들고 있는지 = 모듈당 작업(semantic/metadata)이 어디 쏠려있는지 파악용.
fn dumpModuleStats(graph: *ModuleGraph) void {
    var total: usize = 0;
    var nm: usize = 0; // node_modules
    var has_sem: usize = 0;
    var prepass_ran: usize = 0; // transform_cache != null
    var w_none: usize = 0;
    var w_cjs: usize = 0;
    var w_esm: usize = 0;
    var jsx: usize = 0;
    var deco: usize = 0;
    var ts_feat: usize = 0;
    var plain_cjs_nm: usize = 0;
    var plain_esm_nm: usize = 0;
    var plain_none_nm: usize = 0;
    var plain_nm_has_sem: usize = 0;
    var type_hist: std.StringHashMapUnmanaged(usize) = .empty;
    defer type_hist.deinit(graph.allocator);

    var it = graph.modulesIterator();
    while (it.next()) |m| {
        total += 1;
        const is_nm = std.mem.indexOf(u8, m.path, "/node_modules/") != null;
        if (is_nm) nm += 1;
        if (m.semantic != null) has_sem += 1;
        if (m.transform_cache != null) prepass_ran += 1;
        switch (m.wrap_kind) {
            .none => w_none += 1,
            .cjs => w_cjs += 1,
            .esm => w_esm += 1,
        }
        var has_jsx_f = false;
        var has_deco_f = false;
        var has_ts_f = false;
        if (m.ast) |ast| {
            has_jsx_f = ast.has_jsx;
            has_deco_f = ast.has_decorator;
            has_ts_f = ast.has_ts_namespace_or_enum or ast.has_ts_import_equals or ast.has_ts_export_equals;
        }
        if (has_jsx_f) jsx += 1;
        if (has_deco_f) deco += 1;
        if (has_ts_f) ts_feat += 1;
        const is_plain = !has_jsx_f and !has_deco_f and !has_ts_f;
        if (is_nm and is_plain) {
            switch (m.wrap_kind) {
                .none => plain_none_nm += 1,
                .cjs => plain_cjs_nm += 1,
                .esm => plain_esm_nm += 1,
            }
            if (m.semantic != null) plain_nm_has_sem += 1;
        }
        const e = type_hist.getOrPut(graph.allocator, @tagName(m.module_type)) catch continue;
        if (!e.found_existing) e.value_ptr.* = 0;
        e.value_ptr.* += 1;
    }

    const debug_log = @import("../debug_log.zig");
    const pct = @as(f64, @floatFromInt(nm)) * 100.0 / @as(f64, @floatFromInt(@max(total, 1)));
    debug_log.print(
        .module_stats,
        "module stats\n" ++
            "  total={d}  node_modules={d} ({d:.0}%)  has_semantic={d}  prepass_ran(transform_cache)={d}\n" ++
            "  wrap_kind: none={d} cjs={d} esm={d}\n" ++
            "  features: jsx={d} decorator={d} ts(ns|enum|import=|export=)={d}\n" ++
            "  plain(no jsx/deco/ts) in node_modules: none={d} cjs={d} esm={d}  | of which has_semantic={d}\n" ++
            "  module_type:",
        .{ total, nm, pct, has_sem, prepass_ran, w_none, w_cjs, w_esm, jsx, deco, ts_feat, plain_none_nm, plain_cjs_nm, plain_esm_nm, plain_nm_has_sem },
    );
    var hit = type_hist.iterator();
    while (hit.next()) |e| std.debug.print(" {s}={d}", .{ e.key_ptr.*, e.value_ptr.* });
    std.debug.print("\n", .{});
}

pub const Bundler = struct {
    allocator: std.mem.Allocator,
    options: BundleOptions,
    resolve_cache: ResolveCache,
    /// 외부 소유 ResolveCache 포인터. non-null이면 이것을 사용하고 resolve_cache 필드는 무시.
    resolve_cache_ref: ?*ResolveCache = null,
    /// 외부 소유 ModuleGraph 포인터 (RFC #3933 Sub-PR-B.2). non-null이면 bundle() 가
    /// graph instance 를 init/deinit 하지 않고 그대로 재사용. caller (IncrementalBundler)
    /// 가 빌드 사이 graph 보존 → cache hit 모듈의 replay 단계 short-circuit 가능.
    /// 호출자 wire-up 은 Sub-PR-B.3 에서 — 현재는 API skeleton 만.
    external_graph: ?*ModuleGraph = null,
    /// #3318 ④: MF seam(shared/remote external + 글로벌)을 옵션 레이어가
    /// 아닌 번들러 단일 지점(bundle() 초입)에서 `opts.mf` 로부터 유도한
    /// combined 버퍼. self.allocator 소유 → **deinit 가 유일 free 지점**
    /// (필드 set 이후 errdefer 잔존 0 → bundle() 후속 try 실패+deinit
    /// 이중해제 없음). 원소는 borrow(opts.mf/static). mf 없으면 null.
    /// watch(persistent ResolveCache): 매 bundle() 가 resolve *전*
    /// setExternalPatterns 를 **무조건** 재주입(mf=sx / non-mf=options.
    /// external) → deinit 가 sx 를 free 해도 persistent cache 가 freed
    /// 포인터를 parking 하지 않음(mf→non-mf 전환·조기 resolve 안전).
    mf_eff_external: ?[]const []const u8 = null,
    mf_eff_globals: ?[]const types.GlobalEntry = null,
    /// #4438 `disk_cache_dir` 가 주어지면 bundler 가 생성/소유하는 DiskModuleStore. graph 에
    /// 포인터로 주입되고 deinit 가 유일 free 지점. `disk_module_cache`(직접 주입)보다 우선.
    owned_disk_cache: ?@import("disk_module_store.zig").DiskModuleStore = null,

    /// platform=react-native → Hermes unsupported matrix로 덮어쓰기.
    /// 사용자가 --target으로 지정한 값은 무시된다 (Hermes는 ES 버전으로 표현 불가능한
    /// 부분 지원 조합이라 target 직교성이 깨짐). 관련 이슈: #1283.
    fn applyPlatformPreset(opts: *BundleOptions) void {
        // 불변식: rn_version_matrix 는 platform==react_native 일 때만 적용된다. rnVersion 은
        // 모든 진입점(CLI/NAPI)에서 platform=react_native 를 함의하므로, 비-RN 플랫폼에
        // rn_version_matrix 가 실린 조합은 도달 불가 — 만약 그렇게 호출되면 매트릭스는 무시된다.
        if (opts.platform == .react_native) {
            // --rn-version 이 있으면 버전별 정밀 매트릭스, 없으면 기존 blunt 프리셋.
            opts.unsupported = opts.rn_version_matrix orelse compat.fromHermesPreset();
        }

        // (#4595) production 단일 번들 경로(!code_splitting && !preserve_modules && !dev_mode)
        // 에서는 dynamic import 를 처리할 방법이 인라인밖에 없다 — 청크로 분리할 chunk graph 가
        // 애초에 없다. inline_dynamic_imports 를 켜지 않으면 emitter(rewriteDynamicImportsSingleFile)
        // 가 `import("./x")` 를 원문 그대로 흘려보내 청크 분리·경로 재작성·진단이 셋 다 빠진 채
        // 런타임에 반드시 깨진다(빌드는 성공 보고 → 무증상 실패). esbuild(splitting:false)·
        // rolldown(codeSplitting:false) 모두 이 경우 dynamic import 를 인라인한다.
        //
        // 이 승격은 그동안 CLI(cli/options.zig) 프론트엔드에만 있어 NAPI/app 빌더 경로에서
        // 누락됐다(프론트엔드별 발산 → #4595). 모든 진입점(init/initWithResolveCache/
        // initWithGraph)이 통과하는 여기를 **단일 권위 지점**으로 삼아 드리프트를 원천 차단한다.
        // (CLI 의 중복 승격은 제거했고, `--no-inline-dynamic-imports` 명시 에러만 남겼다.)
        //
        // 게이트 근거:
        //  - code_splitting / preserve_modules: 각자 chunk 재작성 경로가 있어 건드리지 않는다.
        //  - dev_mode: dev 단일 번들은 HMR 레지스트리(__zntc_modules)를 쓰는 별도 lowering 이
        //    있어 인라인과 상호작용이 다르다. 현재 dev 의 dynamic import 처리는 이 fix 범위 밖
        //    (#4595 는 production build() 이슈) — dev 는 기존 동작을 그대로 보존한다.
        //  - external dynamic import 는 resolved==.none 이라 인라인 대상에서 자연히 제외된다.
        //
        // 참고: 단일 번들에서 inline_dynamic_imports=false 는 "처리 불가능한 상태"이지 존중할
        // preference 가 아니다(어떤 번들러도 청크 없이 raw import 를 유지하지 못한다). 따라서
        // 여기서 true 로 정규화하는 것은 옵션을 override 하는 게 아니라 invalid 조합을 유일한
        // 유효값으로 normalize 하는 것이다. CLI 는 이 조합에 친절한 에러를 추가로 낸다.
        if (!opts.code_splitting and !opts.preserve_modules and !opts.dev_mode) {
            opts.inline_dynamic_imports = true;
        }
    }

    pub fn initResolveCacheFromOptions(allocator: std.mem.Allocator, options: BundleOptions) ResolveCache {
        return ResolveCache.init(allocator, .{
            .platform = options.platform,
            .external_patterns = options.external,
            .external_alias = options.external_alias,
            .custom_conditions = options.conditions,
            .preserve_symlinks = options.preserve_symlinks,
            .resolve_symlink_siblings = options.resolve_symlink_siblings,
            .disable_hierarchical_lookup = options.disable_hierarchical_lookup,
            .alias = options.alias,
            .ts_paths = options.ts_paths,
            .fallback = options.fallback,
            .block_list = options.block_list,
            .resolve_extensions = options.resolve_extensions,
            .main_fields = options.main_fields,
            .packages_external = options.packages_external,
            .node_paths = options.node_paths,
        });
    }

    pub fn init(allocator: std.mem.Allocator, options: BundleOptions) Bundler {
        var opts = options;
        applyPlatformPreset(&opts);
        @import("../debug_log.zig").addCategories(opts.debug);
        return .{
            .allocator = allocator,
            .options = opts,
            .resolve_cache = initResolveCacheFromOptions(allocator, opts),
        };
    }

    /// 외부에서 소유하는 ResolveCache를 사용하는 생성자.
    /// resolve_cache_ref 포인터를 저장하므로 얕은 복사 없이 원본을 직접 참조한다.
    pub fn initWithResolveCache(allocator: std.mem.Allocator, options: BundleOptions, rc: *ResolveCache) Bundler {
        var opts = options;
        applyPlatformPreset(&opts);
        @import("../debug_log.zig").addCategories(opts.debug);
        return .{
            .allocator = allocator,
            .options = opts,
            .resolve_cache = rc.*, // resolve_cache_ref가 우선이므로 이 값은 사용 안 됨
            .resolve_cache_ref = rc,
        };
    }

    /// RFC #3933 Sub-PR-B.2 — 외부 owned ModuleGraph + ResolveCache 를 받는 생성자.
    /// bundle() 가 graph 를 init/deinit 하지 않고 그대로 재사용. caller (IncrementalBundler)
    /// 가 빌드 사이 graph 보존하면 cache hit 모듈의 replay 단계 short-circuit 가능 (Sub-PR-B.3).
    /// 사용 전제: caller 가 graph 의 옵션 mirror (dev_mode, defines 등) 가 빌드 사이 일관 유지.
    pub fn initWithGraph(
        allocator: std.mem.Allocator,
        options: BundleOptions,
        rc: *ResolveCache,
        graph: *ModuleGraph,
    ) Bundler {
        var b = initWithResolveCache(allocator, options, rc);
        b.external_graph = graph;
        return b;
    }

    /// 실제 사용할 ResolveCache 포인터를 반환.
    fn getResolveCache(self: *Bundler) *ResolveCache {
        return self.resolve_cache_ref orelse &self.resolve_cache;
    }

    pub fn deinit(self: *Bundler) void {
        if (self.resolve_cache_ref == null) {
            self.resolve_cache.deinit();
        }
        // #3318 ④ combined seam 버퍼(컨테이너만; 원소 borrow).
        if (self.mf_eff_external) |x| self.allocator.free(x);
        if (self.mf_eff_globals) |x| self.allocator.free(x);
        if (self.owned_disk_cache) |*s| s.deinit();
    }

    /// #4598: TLA 다운레벨을 청크 async factory 에 위임할지. **모듈이 변환될 때 기준이 되는
    /// format 이 인자**다 — `self.options.format` 을 직접 보면 안 된다. worker 서브빌드는
    /// 부모가 esm/cjs 여도 자기 자신은 `workerFormat()` (= 거의 항상 iife) 으로 방출하므로,
    /// 부모 format 으로 판정하면 청크가 async factory 인데 모듈은 래핑된 채로 남는다.
    ///
    /// 위임의 전제는 "이 모듈의 await 를 감싸 줄 **async factory 가 실제로 생긴다**" 이다.
    /// 전제가 깨지는 위상은 아래처럼 명시적으로 뺀다 — 빼면 모듈 단위 래핑(여전히 #4598 로
    /// 깨져 있음)으로 돌아가지만, 적어도 **파싱은 되는** 산물이 나온다.
    /// 최상위 await 는 ES 모듈에서만 합법이다. cjs·iife·umd·amd 출력은 타겟이 es2022+ 여도
    /// 네이티브 TLA 를 그대로 둘 수 없다 — cjs 는 Node 가 ESM 으로 오인해야만 돌고, umd 는
    /// 동기 factory 안이라 SyntaxError 였다 (#4598). 이 포맷에서는 TLA 를 미지원으로 보고
    /// es2017 과 같은 낮추기 경로(청크 async factory / async 초기화 함수)를 태운다.
    /// webpack 도 출력 포맷과 무관하게 async 모듈 런타임으로 평가 순서를 지킨다.
    fn unsupportedForFormat(self: *const Bundler, format: EmitOptions.Format) compat.UnsupportedFeatures {
        var unsupported = self.options.unsupported;
        if (format != .esm) unsupported.top_level_await = true;
        return unsupported;
    }

    fn tlaChunkWrapped(self: *const Bundler, format: EmitOptions.Format) bool {
        // code splitting 의 IIFE 청크는 async factory 가 아니라
        // `__zntc_register({"m.js": function(exports, module, require) {...}})` — plain
        // function 이다. 위임하면 bare `await` 가 non-async function 안에 떨어져
        // **청크 전체가 SyntaxError** 로 파싱조차 안 된다 (#4625 회귀).
        if (self.options.code_splitting) return false;
        return format == .iife and !self.options.unsupported.async_await;
    }

    /// BundleOptions → TransformOptions base 변환 (#1961 PR 1f). graph 와 emitter
    /// 양쪽이 동일 base 를 시작점으로 transformer.init 호출 — drift hot spot 단일화.
    /// per-module override (react_refresh / plugins / jsx_transform / jsx_filename /
    /// emit_runtime_helper_imports / borrow_source_ast) 만 caller 가 추가.
    ///
    /// `format` 은 **이 base 로 변환한 모듈이 실제로 방출될 format**. 대부분
    /// `self.options.format` 이지만 worker 서브빌드는 다르다 (위 `tlaChunkWrapped` 주석).
    fn buildTransformOptionsBase(self: *const Bundler, format: EmitOptions.Format) @import("../transformer/transformer.zig").TransformOptions {
        return .{
            // #4598: IIFE + async 지원 타겟만 (근거는 TransformOptions 필드 주석).
            .tla_chunk_wrapped = self.tlaChunkWrapped(format),
            // #4598: 기다려 줄 기계가 있는 위상에서만 export 초기화식을 옮긴다.
            // ⚠️ `promoteAsyncConeToEsmWrap` 의 빌드-단위 조건과 **정확히 같아야** 한다.
            .tla_export_decl_deferrable = self.options.unsupported.top_level_await and
                !self.options.unsupported.async_await and
                !self.options.code_splitting and
                !self.options.preserve_modules and
                format == .esm,
            // #5575: without async functions the module stays scope-hoisted and
            // the single-file emitter awaits its wrapper promise (emitter.zig).
            // RN(Hermes)은 출력의 async 를 그대로 못 돌릴 수 있어 제외한다.
            .tla_async_init_fallback = self.options.unsupported.async_await and
                self.options.platform != .react_native and
                format != .esm and
                !self.options.code_splitting and
                !self.options.preserve_modules,
            // Non-ESM entry publication waits for the registered readiness
            // value; preserve-modules and split entries use the same ABI.
            .tla_entry_exports_awaited = format == .cjs or format == .umd or format == .amd or
                (format == .iife and (self.options.global_name != null or self.options.code_splitting)),
            .tla_module_awaited = self.options.unsupported.top_level_await and
                self.options.unsupported.async_await and
                !self.options.code_splitting and
                !self.options.preserve_modules and
                format == .esm,
            .native_async_module_boundaries = format == .esm and !self.options.dev_mode and
                !self.options.code_splitting and !self.options.preserve_modules and
                !self.options.unsupported.using and !self.options.unsupported.top_level_await and
                !self.options.unsupported.async_await and !self.options.unsupported.generator,
            .define = self.options.define,
            .experimental_decorators = self.options.experimental_decorators,
            .emit_decorator_metadata = self.options.emit_decorator_metadata,
            .module_specifier_map = self.options.module_specifier_map,
            .use_define_for_class_fields = self.options.use_define_for_class_fields,
            .verbatim_module_syntax = self.options.verbatim_module_syntax,
            .unsupported = self.unsupportedForFormat(format),
            .drop_labels = self.options.drop_labels,
            .drop_console = self.options.drop_console,
            .drop_debugger = self.options.drop_debugger,
            .jsx_side_effects = self.options.jsx_side_effects,
            .ignore_annotations = self.options.ignore_annotations,
            .jsx_runtime = self.options.jsx_runtime,
            .jsx_factory = self.options.jsx_factory,
            .jsx_fragment = self.options.jsx_fragment,
            .jsx_import_source = self.options.jsx_import_source,
            .worklet_plugin_version = self.options.worklet_plugin_version,
            .minify_syntax = self.options.minify_syntax,
            .minify_whitespace = self.options.minify_whitespace,
            .keep_names = self.options.keep_names,
        };
    }

    /// BundleOptions → EmitOptions 변환. 3개 경로(단일/splitting/dev)에서 공용.
    /// transformer 옵션 mirror 필드는 모두 `transform_options_base` 에서 derived —
    /// `self.options` 와 `base` 양쪽이 single source 두 곳이 되는 drift 위험 제거 (#1961 후속).
    /// `format` 은 **모듈이 변환된 기준 format** (= 그래프의 `transform_options_base` 를
    /// 만들 때 쓴 값). 보통 방출 format 과 같지만 multi-format 은 하나의 그래프를 여러
    /// format 으로 방출하므로 다르다 — 그 경우 이 인자는 그래프 기준값을 그대로 넘기고
    /// `emit_opts.format` 만 덮어쓴다. #4598 게이트가 그래프의 변환 결과를 따라가야 하기
    /// 때문이다 (emit 만 다른 값으로 계산하면 변환된 모듈과 어긋난다).
    fn makeEmitOptions(self: *const Bundler, format: EmitOptions.Format) EmitOptions {
        const base = self.buildTransformOptionsBase(format);
        return .{
            .transform_options_base = base,
            .format = format,
            // transformer-mirror 필드는 base 에서 derived (single source).
            .minify_whitespace = base.minify_whitespace,
            .minify_syntax = base.minify_syntax,
            .define = base.define,
            .experimental_decorators = base.experimental_decorators,
            .emit_decorator_metadata = base.emit_decorator_metadata,
            .use_define_for_class_fields = base.use_define_for_class_fields,
            .verbatim_module_syntax = base.verbatim_module_syntax,
            .unsupported = base.unsupported,
            .keep_names = base.keep_names,
            .drop_labels = base.drop_labels,
            .pure = self.options.pure,
            .output_exports = self.options.output_exports,
            .jsx_runtime = base.jsx_runtime,
            .jsx_factory = base.jsx_factory,
            .jsx_fragment = base.jsx_fragment,
            .jsx_import_source = base.jsx_import_source,
            .worklet_plugin_version = base.worklet_plugin_version,
            // emit-only 필드 (transformer 와 무관) — BundleOptions 직접 read.
            .minify_identifiers = self.options.minify_identifiers,
            .platform = self.options.platform,
            .public_path = self.options.public_path,
            .banner_js = self.options.banner_js,
            .footer_js = self.options.footer_js,
            .intro_js = self.options.intro_js,
            .outro_js = self.options.outro_js,
            .global_name = self.options.global_name,
            .globals = self.options.globals,
            .out_extension_js = self.options.out_extension_js,
            .sourcemap = self.options.sourcemap,
            .output_filename = self.options.output_filename,
            .charset_utf8 = self.options.charset_utf8,
            .entry_names = self.options.entry_names,
            .chunk_names = self.options.chunk_names,
            .asset_names = self.options.asset_names,
            .legal_comments = self.options.legal_comments,
            .line_limit = self.options.line_limit,
            .root_dir = self.options.root_dir,
            .plugins = self.options.plugins,
            .polyfills = &.{}, // 호출자가 loadPolyfills()로 설정
            .run_before_main = self.options.run_before_main,
            .configurable_exports = self.options.configurable_exports,
            .strict_execution_order = self.options.strict_execution_order,
            .entry_error_guard = self.options.entry_error_guard,
            .silent_console_error_patterns = self.options.silent_console_error_patterns,
            .worklet_transform = self.options.worklet_transform,
            // codegen_transform 은 graph 만 사용 (load 시점). emitter 에는 전파 안 함.
            .compiled_cache = self.options.compiled_cache,
            .code_splitting = self.options.code_splitting,
        };
    }

    const WorkerBuildResult = struct {
        filename: []const u8,
        contents: []const u8,
        assets: ?[]OutputFile,
    };

    fn cloneAsset(self: *Bundler, path: []const u8, bytes: []const u8) !OutputFile {
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        return .{ .path = owned_path, .contents = try self.allocator.dupe(u8, bytes) };
    }

    fn collectGraphAssets(self: *Bundler, graph: *ModuleGraph) !?[]OutputFile {
        var files: std.ArrayList(OutputFile) = .empty;
        errdefer {
            for (files.items) |file| {
                self.allocator.free(file.path);
                self.allocator.free(file.contents);
            }
            files.deinit(self.allocator);
        }
        var it = graph.modulesIterator();
        while (it.next()) |module| {
            if (module.asset_data) |asset| {
                try files.ensureUnusedCapacity(self.allocator, 1 + asset.scale_variants.len);
                files.appendAssumeCapacity(try self.cloneAsset(asset.output_name, asset.raw_content));
                for (asset.scale_variants) |variant|
                    files.appendAssumeCapacity(try self.cloneAsset(variant.output_name, variant.raw_content));
            }
        }
        if (files.items.len == 0) return null;
        return try files.toOwnedSlice(self.allocator);
    }

    fn forwardWorkerDiagnostics(parent: *ModuleGraph, child: *ModuleGraph, items: []const BundlerDiagnostic) !bool {
        var fatal = false;
        diagnostics: for (items) |diagnostic| {
            fatal = fatal or diagnostic.severity == .@"error";
            for (parent.diagnostics.items) |*existing| {
                if (existing.code == diagnostic.code and existing.severity == diagnostic.severity and
                    existing.step == diagnostic.step and std.meta.eql(existing.span, diagnostic.span) and
                    std.mem.eql(u8, existing.file_path, diagnostic.file_path) and
                    std.mem.eql(u8, existing.message, diagnostic.message) and
                    ((existing.suggestion == null and diagnostic.suggestion == null) or
                        (existing.suggestion != null and diagnostic.suggestion != null and
                            std.mem.eql(u8, existing.suggestion.?, diagnostic.suggestion.?))))
                {
                    // A shared dependency can fail in both the parent and
                    // the worker. Deduplication must retain the stricter policy.
                    if (diagnostic.severity == .@"error") existing.blocks_output = true;
                    continue :diagnostics;
                }
            }
            var owned = diagnostic;
            if (diagnostic.severity == .@"error") owned.blocks_output = true;
            if (child.path_to_module.get(diagnostic.file_path)) |index| {
                const module = child.modules.at(index.toU32());
                if (diagnosticSpanBelongsToSource(diagnostic.span, module.source.len)) {
                    if (module.line_offsets.len == 0)
                        module.line_offsets = try @import("../lexer/scanner.zig").Scanner.computeLineOffsets(child.allocator, module.source);
                    const info: @import("../rich_diagnostic.zig").SourceInfo = .{ .source = module.source, .line_offsets = module.line_offsets };
                    const location = info.getLineColumn(diagnostic.span.start);
                    owned.captured_location = .{ .span = diagnostic.span, .source_length = module.source.len, .line = location.line + 1, .column = location.column };
                }
            }
            try parent.addOwnedDiagnostic(owned);
        }
        return fatal;
    }

    /// Worker chunk 의 출력 포맷. Node CJS 빌드일 때만 CJS, 그 외엔 IIFE (브라우저 호환).
    fn workerFormat(self: *const Bundler) EmitOptions.Format {
        return if (self.options.platform == .node and self.options.format == .cjs) .cjs else .iife;
    }

    /// `new Worker(url, { type: 'module' })` 로만 참조되는 worker 는 ESM 으로 방출한다 (#4603).
    /// classic(IIFE) 은 `import` 를 표현할 수 없어 external import 가 진단 없이 사라지고 참조만
    /// 남았다. module worker 는 브라우저가 `import` 를 지원하므로 그대로 보존한다 — Vite 도 worker
    /// 출력이 `es` 일 때 `type: 'module'` 과 짝을 맞춘다.
    fn workerFormatFor(self: *const Bundler, module_worker: bool) EmitOptions.Format {
        // Node selects its loader from the output file, not WorkerOptions.type.
        if (self.options.platform == .node and self.options.format == .esm) return .esm;
        const classic = self.workerFormat();
        if (classic == .cjs) return classic;
        return if (module_worker) .esm else classic;
    }

    fn workerExtension(self: *const Bundler, format: EmitOptions.Format) []const u8 {
        return switch (format) {
            .cjs => ".cjs",
            .esm => if (self.options.platform == .node) ".mjs" else ".js",
            else => ".js",
        };
    }

    /// Worker 파일을 별도 번들로 빌드한다.
    fn buildWorker(self: *Bundler, io: std.Io, worker_path: []const u8, format: EmitOptions.Format, parent_graph: *ModuleGraph, explicit_run_before_main: []const []const u8, inline_polyfills: []const EmitOptions.PolyfillEntry) !?WorkerBuildResult {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const arena_alloc = arena.allocator();

        // Keep a separate worker cache. Borrow only verified policy slices
        // from the actual parent resolver, including injected caches (#4603).
        var worker_resolve_cache = ResolveCache.init(arena_alloc, .{
            .platform = self.getResolveCache().platform,
            // Preserve the actual parent resolver's ordered replacement policy,
            // including caches supplied through initWithGraph (#4603).
            .resolve_extensions = self.getResolveCache().resolver.custom_extensions,
            .node_paths = self.getResolveCache().resolver.node_paths,
            .block_list = self.getResolveCache().resolver.block_list,
            .external_patterns = self.getResolveCache().external_patterns,
            .packages_external = self.getResolveCache().packages_external,
            .external_alias = self.getResolveCache().external_alias,
            .alias = self.getResolveCache().resolver.alias,
            .fallback = self.getResolveCache().resolver.fallback,
            .ts_paths = self.getResolveCache().resolver.ts_paths,
            .main_fields = self.getResolveCache().resolver.main_fields,
            .preserve_symlinks = self.getResolveCache().resolver.preserve_symlinks,
            .resolve_symlink_siblings = self.getResolveCache().resolver.resolve_symlink_siblings,
            .disable_hierarchical_lookup = self.getResolveCache().resolver.disable_hierarchical_lookup,
        });

        try worker_resolve_cache.cloneEffectiveConditionsFrom(self.getResolveCache());

        // A worker asset has one physical output even when its parent chunks.
        // Reuse the ordinary options/base producers for that actual layout.
        var worker_options = self.options;
        worker_options.format = format;
        worker_options.code_splitting = false;
        worker_options.preserve_modules = false;
        worker_options.inline_dynamic_imports = true;
        var worker_context = Bundler.initWithResolveCache(arena_alloc, worker_options, &worker_resolve_cache);
        defer worker_context.deinit();

        var worker_graph = ModuleGraph.init(arena_alloc, &worker_resolve_cache);
        // Dependency scanning evaluates require.context arguments and dead branches
        // before the transform applies defines (#4603).
        worker_graph.defines = self.options.define;
        // Inject roots execute independently in each worker realm (#4603).
        worker_graph.inject_files = parent_graph.inject_files;
        // Parent automatic polyfill roots belong to its own usage plan.
        worker_graph.run_before_main_files = explicit_run_before_main;
        worker_graph.runtime_polyfills = parent_graph.runtime_polyfills;
        worker_graph.loader_overrides = self.options.loader_overrides;
        worker_graph.public_path = self.options.public_path;
        // asset 관련 옵션이 worker graph 에 빠져 있으면 worker 번들만 ModuleGraph 의
        // 하드코딩 기본값으로 되돌아간다 — `--asset-inline-limit=0` 을 줘도 worker
        // 안에서는 인라인되고, `--asset-names` 패턴도 무시된다 (#4466).
        worker_graph.asset_names = self.options.asset_names;
        worker_graph.asset_inline_limit = self.options.asset_inline_limit;
        worker_graph.asset_registry = self.options.asset_registry;
        worker_graph.project_root = self.options.project_root;
        worker_graph.pure = self.options.pure;
        worker_graph.ignore_annotations = self.options.ignore_annotations;
        worker_graph.plugins = self.options.plugins;
        worker_graph.max_threads = self.options.max_threads;
        worker_graph.flow = self.options.flow;
        worker_graph.jsx_in_js = self.options.jsx_in_js;
        worker_graph.jsx_runtime = self.options.jsx_runtime;
        worker_graph.jsx_import_source = self.options.jsx_import_source;
        // #1961: worker 모듈도 transformer pre-pass 가 동일 옵션 사용 — drift 방지.
        worker_graph.worklet_transform = self.options.worklet_transform;
        worker_graph.codegen_transform = self.options.codegen_transform;
        worker_graph.preserve_safe_plugins = self.options.preserve_safe_plugins;
        worker_graph.react_refresh = self.options.react_refresh;
        worker_graph.styled_components = self.options.styled_components;
        worker_graph.styled_components_ssr = self.options.styled_components_ssr;
        worker_graph.styled_components_minify = self.options.styled_components_minify;
        worker_graph.styled_components_file_name = self.options.styled_components_file_name;
        worker_graph.styled_components_pure = self.options.styled_components_pure;
        worker_graph.styled_components_namespace = self.options.styled_components_namespace;
        worker_graph.styled_components_meaningless_file_names = self.options.styled_components_meaningless_file_names;
        worker_graph.styled_components_top_level_import_paths = self.options.styled_components_top_level_import_paths;
        worker_graph.styled_components_css_prop = self.options.styled_components_css_prop;
        worker_graph.emotion = self.options.emotion;
        worker_graph.emotion_auto_label = self.options.emotion_auto_label;
        worker_graph.emotion_source_map = self.options.emotion_source_map;
        worker_graph.emotion_label_format = self.options.emotion_label_format;
        worker_graph.emotion_extra_css_sources = self.options.emotion_extra_css_sources;
        worker_graph.emotion_extra_styled_sources = self.options.emotion_extra_styled_sources;
        worker_graph.code_splitting = worker_context.options.code_splitting;
        worker_graph.preserve_modules = worker_context.options.preserve_modules;
        worker_graph.pm_cjs_module_environments = worker_context.options.preserve_modules and format == .cjs;
        worker_graph.pm_cjs_default_bindings = worker_context.options.preserve_modules and format == .cjs and
            (worker_context.options.output_exports == .auto or worker_context.options.output_exports == .default_);
        worker_graph.inline_dynamic_imports = worker_context.options.inline_dynamic_imports;
        worker_graph.minify_identifiers = self.options.minify_identifiers;
        // #4598: worker 는 자기 자신의 방출 format(`workerFormat()`) 으로 판정해야 한다.
        worker_graph.transform_options_base = worker_context.buildTransformOptionsBase(format);
        defer worker_graph.deinit();

        const entry_path = try arena_alloc.dupe(u8, worker_path);
        const entry_arr: [1][]const u8 = .{entry_path};
        worker_graph.build(io, &entry_arr) catch |err| {
            if (err == error.OutOfMemory) return err;
            _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items);
            return err;
        };
        try rejectUnsupportedLoopPublication(&worker_graph);
        if (try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items)) return null;

        const worker_run_before_main = if (worker_graph.runtime_polyfill_roots.items.len == 0)
            explicit_run_before_main
        else blk: {
            const roots = worker_graph.runtime_polyfill_roots.items;
            const merged = try arena_alloc.alloc([]const u8, roots.len + explicit_run_before_main.len);
            @memcpy(merged[0..roots.len], roots);
            @memcpy(merged[roots.len..], explicit_run_before_main);
            break :blk merged;
        };
        worker_graph.run_before_main_files = worker_run_before_main;

        // 링킹
        var worker_linker = Linker.initWithGlobalIdentifiers(arena_alloc, &worker_graph, format, worker_context.options.global_identifiers);
        // #1621: worker 청크도 minify 시 preamble 축약 이름 사용.
        worker_linker.minify_whitespace = self.options.minify_whitespace;
        worker_linker.keep_names = self.options.keep_names;
        worker_linker.configurable_exports = self.options.configurable_exports;
        worker_linker.iife_globals = worker_context.options.globals;
        worker_linker.shim_missing_exports = worker_context.options.shim_missing_exports or worker_context.options.platform == .react_native;
        worker_linker.strict_execution_order = worker_context.options.strict_execution_order;
        worker_linker.verbatim_module_syntax = worker_context.options.verbatim_module_syntax;
        worker_linker.inline_requires = self.options.platform == .react_native;
        if (self.options.mf) |*m| worker_linker.mf_remotes = m.remotes; // PR-1 (#3459) 일관
        defer worker_linker.deinit();
        linkAndLowerLegacy(&worker_linker) catch |err| {
            if (err == error.OutOfMemory) return err;
            _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items);
            _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_linker.fatal_diagnostics.items);
            return err;
        };
        worker_linker.finalize(.{
            .compute_renames = true,
            .compute_mangling = self.options.minify_identifiers,
        }) catch |err| {
            if (err == error.OutOfMemory) return err;
            _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_linker.fatal_diagnostics.items);
            return err;
        };
        const graph_fatal = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items);
        const linker_fatal = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_linker.fatal_diagnostics.items);
        if (graph_fatal or linker_fatal) return null;

        // emit
        var emit_opts = worker_context.makeEmitOptions(format);
        emit_opts.run_before_main = worker_run_before_main;
        emit_opts.polyfills = inline_polyfills;
        // Workers use this single emitter even when the parent plans chunks.
        // Do not claim a physical native module boundary from parent options.
        var worker_layout = emit_opts;
        worker_layout.code_splitting = false;
        worker_layout.preserve_modules = false;
        if (try @import("native_async_disposal_publication.zig").diagnose(&worker_graph, &worker_layout, null, null)) {
            _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items);
            return null;
        }
        // No-binding runtime imports also require a representable classic host.
        // Named imports are diagnosed by the existing metadata producer.
        if (format == .iife) {
            var modules = worker_graph.modulesIterator();
            while (modules.next()) |module| {
                for (module.import_records) |record| {
                    if (record.kind != .side_effect or !record.is_external or record.ts_elided or
                        types.GlobalEntry.lookup(worker_linker.iife_globals, record.specifier) != null) continue;
                    const message = try std.fmt.allocPrint(arena_alloc, "unresolved import \"{s}\" cannot be emitted in IIFE format (no require/import available in factory scope)", .{record.specifier});
                    try worker_graph.addOwnedDiagnostic(.{
                        .code = .unresolved_import,
                        .severity = .@"error",
                        .file_path = module.path,
                        .span = record.span,
                        .step = .resolve,
                        .message = message,
                        .suggestion = null,
                    });
                }
            }
            if (try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items)) return null;
        }
        // Final worker filenames are content-derived. Generate the full map,
        // including function maps, but attach its compiler-owned URL afterwards.
        const worker_map_options = emit_opts.sourcemap;
        if (emit_opts.sourcemap.enable) {
            emit_opts.sourcemap.mode = .external;
            emit_opts.sourcemap.lazy = false;
        }
        const worker_result = emitter.emitWithTreeShaking(
            io,
            arena_alloc,
            &worker_graph,
            &emit_opts,
            &worker_linker,
            null,
        ) catch |err| {
            if (err == error.OutOfMemory) return err;
            _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items);
            _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_linker.fatal_diagnostics.items);
            return err;
        };
        const emitted_graph_fatal = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items);
        const emitted_linker_fatal = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_linker.fatal_diagnostics.items);
        if (emitted_graph_fatal or emitted_linker_fatal) return null;
        const worker_output = worker_result.output;

        // content hash로 파일명 생성
        var content_hash = std.hash.Crc32.init();
        content_hash.update(worker_output);
        if (worker_result.sourcemap) |json| content_hash.update(json);
        const hash = content_hash.final();
        const basename = std.fs.path.stem(std.fs.path.basename(worker_path));
        const filename = try std.fmt.allocPrint(self.allocator, "{s}-{x:0>8}{s}", .{ basename, hash, self.workerExtension(format) });
        errdefer self.allocator.free(filename);
        var finalized_output: std.ArrayList(u8) = .empty;
        try finalized_output.appendSlice(arena_alloc, worker_output);
        var map_json: ?[]const u8 = null;
        if (worker_result.sourcemap) |json| {
            var parsed = try std.json.parseFromSlice(std.json.Value, arena_alloc, json, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidWorkerSourceMap;
            try parsed.value.object.put(arena_alloc, "file", .{ .string = filename });
            map_json = try std.json.Stringify.valueAlloc(arena_alloc, parsed.value, .{});
            try @import("../codegen/sourcemap.zig").appendSourceMappingURLComment(
                &finalized_output,
                arena_alloc,
                .{ .mode = worker_map_options.mode, .output_filename = filename, .inline_json = map_json },
                &map_json,
            );
        }
        const contents = try self.allocator.dupe(u8, finalized_output.items);
        errdefer self.allocator.free(contents);
        var assets = try self.collectGraphAssets(&worker_graph);
        errdefer if (assets) |files| {
            for (files) |file| {
                self.allocator.free(file.path);
                self.allocator.free(file.contents);
            }
            self.allocator.free(files);
        };
        if (map_json) |json| {
            const map_path = try std.fmt.allocPrint(arena_alloc, "{s}.map", .{filename});
            const old_count = if (assets) |files| files.len else 0;
            const joined = try self.allocator.alloc(OutputFile, old_count + 1);
            errdefer self.allocator.free(joined);
            if (assets) |files| @memcpy(joined[0..old_count], files);
            joined[old_count] = try self.cloneAsset(map_path, json);
            if (assets) |files| self.allocator.free(files);
            assets = joined;
        }
        return .{ .filename = filename, .contents = contents, .assets = assets };
    }

    /// 번들 파이프라인 실행: resolve → graph → emit.
    pub fn bundle(self: *Bundler, io: std.Io) !BundleResult {
        const profile = @import("../profile.zig");

        var t_graph: u64 = 0;
        var t_link: u64 = 0;
        var t_shake: u64 = 0;
        var t_emit: u64 = 0;

        // Plugin lifecycle (#2156): buildStart 즉시, buildEnd 는 정상 path 끝 또는 errdefer.
        // closeBundle 은 NAPI 경유 시 JS layer (writeOutputFiles 후) 가 dispatch — Rollup
        // 의미 ("write 완료 후") 보존. native Plugin 의 closeBundle 만 여기서 호출.
        // watch 모드 (incremental) 는 매 rebuild 마다 bundle() 재호출 → 자연스럽게 매번 dispatch.
        // errdefer 를 buildStart 호출 *전* 에 등록 — buildStart 가 throw 해도 cleanup 경로 실행.
        const lifecycle_runner = plugin_mod.PluginRunner.init(self.options.plugins);
        // catastrophic error path — build_error 추출 불가하므로 null 전달.
        errdefer {
            lifecycle_runner.runBuildEnd(null);
            lifecycle_runner.runCloseBundle();
        }
        var build_start_ctx: plugin_mod.HookContext = .{};
        defer build_start_ctx.deinit();
        try lifecycle_runner.runBuildStart(&build_start_ctx);

        // 타이머는 항상 동작 (watch 관측성용 — HMR phaseDurations 에 노출).
        // 추가로 `profile` 모듈 activation 시 같은 구간에 .graph/.link/.shake/.emit scope 가 기록된다.
        // 0.16: std.time.Timer 제거 → Io.Timestamp(.awake monotonic) 로 phase 경과 측정.
        // reset 패턴 = timer_last 를 현재 시각으로 재설정 (다음 phase 의 기준점).
        var timer_last: ?std.Io.Timestamp = std.Io.Timestamp.now(io, .awake);

        // 0. RN dev mode: InitializeCore prelude 자동 주입.
        // InitializeCore → setUpReactRefresh에서 injectIntoGlobalHook을 호출한다.
        // __ReactRefresh 글로벌은 HMR 런타임의 __zntc_resolveRefresh()가
        // $RefreshReg$ 첫 호출 시 lazy하게 require("react-refresh/runtime")으로 설정.
        const original_rbm = self.options.run_before_main;
        defer {
            if (self.options.run_before_main.ptr != original_rbm.ptr) {
                self.allocator.free(self.options.run_before_main);
                self.options.run_before_main = original_rbm;
            }
        }
        var auto_init_core_path: ?[]const u8 = null;
        defer if (auto_init_core_path) |p| self.allocator.free(p);

        if (self.options.dev_mode and self.options.react_refresh and
            self.options.platform == .react_native)
        {
            const entry_dir = if (self.options.entry_points.len > 0)
                std.fs.path.dirname(self.options.entry_points[0]) orelse "."
            else
                ".";
            const init_core_rel = "node_modules/react-native/Libraries/Core/InitializeCore.js";

            auto_init_core_path = blk: {
                const full = std.fs.path.join(self.allocator, &.{ entry_dir, init_core_rel }) catch break :blk null;
                // preserve_symlinks=true 에서는 runBeforeMain 도 Metro-style logical path 를
                // 써야 한다. 여기서 realpath 로 주입하면 entry/import 경로의 logical
                // react-native 와 별도 module id 가 되어 InitializeCore 가 중복 실행된다.
                if (self.options.preserve_symlinks) {
                    if (fs.statFile(io, full)) |stat| {
                        if (stat.kind == .file) break :blk full;
                    } else |_| {}
                }
                // 기본 경로는 fs.realpath 통과 (#1885: VirtualFS 호환).
                if (fs.realpath(io, self.allocator, full)) |real| {
                    self.allocator.free(full);
                    break :blk real;
                } else |_| {}
                self.allocator.free(full);
                // CWD 기준 탐색
                if (self.options.preserve_symlinks) {
                    if (fs.statFile(io, init_core_rel)) |stat| {
                        if (stat.kind == .file) {
                            break :blk self.allocator.dupe(u8, init_core_rel) catch break :blk null;
                        }
                    } else |_| {}
                }
                break :blk fs.realpath(io, self.allocator, init_core_rel) catch null;
            };

            if (auto_init_core_path) |init_path| {
                var already_present = false;
                const init_path_real = fs.realpath(io, self.allocator, init_path) catch null;
                defer if (init_path_real) |p| self.allocator.free(p);
                for (self.options.run_before_main) |rbm| {
                    if (std.mem.eql(u8, rbm, init_path)) {
                        already_present = true;
                        break;
                    }
                    if (init_path_real) |real| {
                        const rbm_real = fs.realpath(io, self.allocator, rbm) catch null;
                        defer if (rbm_real) |p| self.allocator.free(p);
                        if (rbm_real) |p| {
                            if (std.mem.eql(u8, p, real)) {
                                already_present = true;
                                break;
                            }
                        }
                    }
                }
                if (!already_present) {
                    const new_rbm = try self.allocator.alloc([]const u8, self.options.run_before_main.len + 1);
                    // InitializeCore를 맨 앞에 배치 (다른 run_before_main보다 먼저 실행)
                    new_rbm[0] = init_path;
                    @memcpy(new_rbm[1..], self.options.run_before_main);
                    self.options.run_before_main = new_rbm;
                }
            }
        }

        // --mangle-report (#1760) property harness. main linker path 에만 연결.
        // mangle_report_enabled=false 여도 storage 는 만들어 두지만 deinit/연결 skip.
        var mangle_collector: MangleReportCollector = .init(self.allocator);
        const mangle_report_enabled = self.options.mangle_report_path != null;
        defer if (mangle_report_enabled) mangle_collector.deinit();

        // PR-2 (#3459): 정적 remote import specifier 수집(metadata.zig 가
        // remote seam 합성 시 append) → emitHostInit async preload-gate.
        var mf_static_remotes: @import("federation.zig").MfStaticRemotes = .{};
        defer mf_static_remotes.deinit(self.allocator);

        // #3318 ④: MF seam 단일 적용점(옵션 레이어가 아닌 번들러 1곳).
        // 소유/수명·watch 불변식은 `mf_eff_external` 필드 doc, 주입이
        // resolve 전이라 안전한 근거는 setExternalPatterns doc 참조.
        // 실패 시 명시 free(잔존 errdefer 0 → 소유권이 필드로 이전된
        // *뒤* bundle() 후속 try 실패해도 이중해제 없음). mf 없으면 미진입.
        if (self.options.mf) |mfb| {
            const mfo = @import("mf_options.zig");
            const se = try mfo.seamExternals(self.allocator, mfb);
            const sx = std.mem.concat(self.allocator, []const u8, &.{ self.options.external, se }) catch |e| {
                self.allocator.free(se);
                return e;
            };
            self.allocator.free(se); // 이후 live = sx
            const sg = mfo.seamGlobals(self.allocator, mfb) catch |e| {
                self.allocator.free(sx);
                return e;
            };
            const gx = std.mem.concat(self.allocator, types.GlobalEntry, &.{ self.options.globals, sg }) catch |e| {
                self.allocator.free(sg);
                self.allocator.free(sx);
                return e;
            };
            self.allocator.free(sg);
            // 소유권을 필드로 이전 — 이후 sx/gx free 는 오직 deinit.
            self.mf_eff_external = sx;
            self.mf_eff_globals = gx;
            self.options.globals = gx; // emit/linker 가 self.options.globals 소비
        }
        // external_patterns 는 매 bundle() **무조건** 재주입(resolve 전):
        // mf 면 combined(sx), 아니면 self.options.external. persistent
        // ResolveCache(watch)가 이전 빌드의 freed sx 를 parking 하지
        // 않게 — mf→non-mf 전환·조기 resolve 에도 dangling 0.
        self.getResolveCache().setExternalPatterns(self.mf_eff_external orelse self.options.external);

        // 1. 모듈 그래프 구축
        var graph_scope = profile.begin(.graph);
        // RFC #3933 Sub-PR-B.2: external_graph 가 있으면 init/deinit skip — caller 보존.
        // 옵션 mirror 는 매 빌드 갱신 (caller 가 빌드 사이 옵션 변경 가능 — idempotent).
        var owned_graph_storage: ModuleGraph = undefined;
        const has_external_graph = self.external_graph != null;
        if (!has_external_graph) {
            owned_graph_storage = ModuleGraph.init(self.allocator, self.getResolveCache());
        }
        const graph: *ModuleGraph = if (self.external_graph) |g| g else &owned_graph_storage;
        // perf/hmr-graph-topology-reuse — 보존된 external_graph 재사용 훅.
        // external_graph 가 *이미 모듈을 가진* 상태(=직전 빌드의 결과)면, 이번 빌드 전에
        // stale 모듈/edge 가 새 빌드를 오염시키지 않도록 처리해야 한다. 두 모드:
        //
        // - **Phase A (preserve_topology=false)**: prepareForPreservedRebuild 로 모듈을 전량
        //   비워 매 빌드 fresh discovery → byte-identical(graph struct/backing/path_arena 만 재사용).
        //
        // - **Phase B (preserve_topology=true)**: 여기서 clear 하지 *않는다*. graph 가 직전 빌드의
        //   모듈/edge/parse_arena 를 그대로 보유한 채 buildIncrementalPreserved 로 진입 →
        //   변경 모듈만 선택 재파싱(edge-reuse). 위상 변화 가드 위반 시 그 함수 내부에서
        //   prepareForPreservedRebuild + full fresh discovery 로 fallback(byte-identical full).
        //   따라서 Phase B 에선 여기서 graph 를 비우면 안 된다(보존이 무효화됨).
        if (has_external_graph and graph.moduleCount() > 0 and !self.options.preserve_topology) {
            graph.prepareForPreservedRebuild();
        }
        graph.preserve_topology = self.options.preserve_topology;
        // this.emitFile (PR5): plugin 이 emit 한 asset 수집소. graph build 가 plugin hook 을
        // 호출하기 *전* 에 연결해야 한다. emit 된 asset 은 아래에서 OutputFile(kind=.asset)로
        // 복사되어 final_asset_outputs 에 합쳐지고, store 는 scratch 라 bundle() 종료 시 해제.
        var emit_store = EmitStore.init(self.allocator, self.options.asset_names);
        defer emit_store.deinit();
        graph.emit_store = @ptrCast(&emit_store);
        graph.dev_mode = self.options.dev_mode;
        graph.incremental_mode = self.options.module_store != null or
            self.options.changed_files != null or
            self.options.compiled_cache != null;
        // #4438 디스크 캐시: store 주입 시 키 dimension(옵션 해시·빌드 식별자)을 graph 에 배선.
        // 디스크 키는 source_hash 기반(mtime 무관)이라 incremental_mode(=fstat) 를 켜지 않는다.
        // 옵션 해시는 disk 전용(plugin 포인터 대신 이름+훅 — 프로세스 간 안정) 사용.
        // disk_cache_dir(문자열, 정식 opt-in) 우선 — bundler 가 store 를 생성/소유(owned_disk_cache).
        // 없으면 disk_module_cache(테스트 직접 주입). 둘 다 없으면 비활성.
        const disk_cache_ptr: ?*@import("disk_module_store.zig").DiskModuleStore = blk: {
            if (self.options.disk_cache_dir) |dir| {
                // #4438: dirty 빌드(zts 바이너리가 dirty tree 에서 컴파일됨)는 build_id 가 변경
                // 내용을 구분 못 해(<sha>-dirty 고정) stale 재사용 위험 → disk cache 비활성(정확성
                // 우선, 캐시는 perf-only). 릴리스(클린) 바이너리 사용자는 무관(항상 false).
                if (@import("../build_id.zig").isDirty()) break :blk null;
                if (self.owned_disk_cache == null) {
                    // build_id 네임스페이스(버전별 격리)+옛 버전 dir best-effort GC(디스크 bloat 방지).
                    self.owned_disk_cache = @import("disk_module_store.zig").DiskModuleStore.initVersioned(self.allocator, io, dir, @import("../build_id.zig").current()) catch null;
                }
                if (self.owned_disk_cache) |*s| break :blk s;
            }
            break :blk self.options.disk_module_cache;
        };
        if (disk_cache_ptr) |dc| {
            graph.disk_cache = dc;
            const eo = self.makeEmitOptions(self.options.format);
            graph.disk_options_hash = @import("compiled_cache.zig").computeDiskOptionsHash(&eo);
            graph.disk_compiler_build_id = @import("../build_id.zig").current();
            // load hit 게이트: effective legal_comments 가 load-안전(inline/none)일 때만 load 활성.
            // eof/linked/external 은 module.legal_comments 가 출력에 반영되나 load 는 scanner 없이
            // 재구성 못함 → load off(store 는 계속 = 다음 안전 모드 빌드가 hit). #4438 graph 통합 3.
            const lc = self.options.legal_comments.resolveDefault(self.options.minify_whitespace);
            graph.disk_load_enabled = lc == .@"inline" or lc == .none;
        }
        graph.inline_dynamic_imports = self.options.inline_dynamic_imports;
        // require.context 등 parser inline scan 의 build-time 정적 평가에 사용 (#1579 Phase 2.6)
        graph.defines = self.options.define;
        // #1961 PR 1f: minify_whitespace 는 graph.transform_options_base 에서 단일 source.
        // (#1621: binary loader 의 `$tb(...)` 축약 등 graph 자체 사용처도 base 에서 read)
        graph.loader_overrides = self.options.loader_overrides;
        graph.public_path = self.options.public_path;
        graph.project_root = self.options.project_root;
        graph.asset_names = self.options.asset_names;
        graph.asset_inline_limit = self.options.asset_inline_limit;
        graph.asset_registry = self.options.asset_registry;
        graph.inject_files = self.options.inject;
        graph.run_before_main_files = self.options.run_before_main;
        graph.runtime_polyfills = self.options.runtime_polyfills;
        graph.pure = self.options.pure;
        graph.ignore_annotations = self.options.ignore_annotations;
        graph.plugins = self.options.plugins;
        graph.max_threads = self.options.max_threads;
        graph.flow = self.options.flow;
        graph.jsx_in_js = self.options.jsx_in_js;
        graph.jsx_runtime = self.options.jsx_runtime;
        graph.jsx_import_source = self.options.jsx_import_source;

        // #1961: transformer pre-pass 옵션 — graph 와 emitter 가 동일한 base 사용
        // (drift hot spot 단일화). graph 가 직접 사용하는 일부 (worklet_transform /
        // react_refresh / code_splitting) 만 별도 mirror.
        graph.worklet_transform = self.options.worklet_transform;
        graph.codegen_transform = self.options.codegen_transform;
        graph.preserve_safe_plugins = self.options.preserve_safe_plugins;
        graph.react_refresh = self.options.react_refresh;
        graph.styled_components = self.options.styled_components;
        graph.styled_components_ssr = self.options.styled_components_ssr;
        graph.styled_components_minify = self.options.styled_components_minify;
        graph.styled_components_file_name = self.options.styled_components_file_name;
        graph.styled_components_pure = self.options.styled_components_pure;
        graph.styled_components_namespace = self.options.styled_components_namespace;
        graph.styled_components_meaningless_file_names = self.options.styled_components_meaningless_file_names;
        graph.styled_components_top_level_import_paths = self.options.styled_components_top_level_import_paths;
        graph.styled_components_css_prop = self.options.styled_components_css_prop;
        graph.emotion = self.options.emotion;
        graph.emotion_auto_label = self.options.emotion_auto_label;
        graph.emotion_source_map = self.options.emotion_source_map;
        graph.emotion_label_format = self.options.emotion_label_format;
        graph.emotion_extra_css_sources = self.options.emotion_extra_css_sources;
        graph.emotion_extra_styled_sources = self.options.emotion_extra_styled_sources;
        graph.code_splitting = self.options.code_splitting;
        graph.preserve_modules = self.options.preserve_modules;
        graph.pm_cjs_module_environments = self.options.preserve_modules and self.options.format == .cjs;
        if (self.options.module_store) |store| {
            store.pm_cjs_module_environments = graph.pm_cjs_module_environments;
        }
        graph.pm_cjs_default_bindings = self.options.preserve_modules and self.options.format == .cjs and
            (self.options.output_exports == .auto or self.options.output_exports == .default_);
        graph.minify_identifiers = self.options.minify_identifiers;
        // PR-3a: dev lazy compilation — discovery 가 동적 import 경계 정지(seed 등록).
        graph.lazy_compilation = self.options.lazy_compilation;
        graph.lazy_force_parse = self.options.lazy_force_parse;
        graph.transform_options_base = self.buildTransformOptionsBase(self.options.format);
        // RFC #3933 Sub-PR-B.2: external_graph 면 deinit skip (caller 보존).
        defer if (!has_external_graph) graph.deinit();

        // graph.build() 또는 buildIncremental() 호출.
        // reparsed_count: 증분 경로(=store 전달)일 때만 set — null은 전체 파싱을 의미.
        // reparsed_paths_out: 재파싱된 모듈의 경로 (self.allocator 소유).
        //   HMR 페이로드 필터링용 — cache-hit 모듈은 canonical-name 비결정성으로
        //   rebuild 간 emit 이 달라져도 HMR update 에서 제외.
        var reparsed_count: ?usize = null;
        var reparsed_paths_out: ?[]const []const u8 = null;
        errdefer if (reparsed_paths_out) |paths| {
            for (paths) |path| self.allocator.free(path);
            self.allocator.free(paths);
        };
        {
            var gb_scope = profile.begin(.graph_build);
            defer gb_scope.end();
            if (self.options.module_store) |store| {
                // Phase B: preserve_topology(+external_graph) 면 위상 보존 증분 빌드(edge-reuse).
                // 아니면 기존 buildIncremental(store cache-hit 기반). external_graph 없이
                // preserve_topology 만 켜는 건 무의미(graph 보존이 없으면 매 빌드 cold) — 그
                // 경우 owned graph 라 buildIncrementalPreserved 의 cold 분기가 full 로 처리.
                const inc_result = if (self.options.preserve_topology and has_external_graph)
                    try graph.buildIncrementalPreserved(io, self.options.entry_points, store, self.options.changed_files)
                else
                    try graph.buildIncremental(io, self.options.entry_points, store, self.options.changed_files);
                // 파싱을 건너뛴 모듈의 `def_format` 을 다시 구한다 — 입력이 소스가 아니라
                // 파일시스템 상태(package.json `"type"`)라 cache-hit 이어도 바뀔 수 있다 (#4665).
                @import("graph/package_info.zig").refreshDefFormats(graph, io, inc_result.reparsed_indices);
                reparsed_count = inc_result.reparsed_indices.len;
                if (inc_result.reparsed_indices.len > 0) {
                    const list = try self.allocator.alloc([]const u8, inc_result.reparsed_indices.len);
                    for (inc_result.reparsed_indices, 0..) |mod_idx, i| {
                        // HMR diff 의 source-of-truth — emit 의 `ModuleDevCode.id` (=
                        // `makeModuleId(m.path, root_dir)`) 와 동일 형식으로 채워야 napi_entry
                        // 의 `reparsed_set.contains(dc.id)` 필터가 매칭된다. root_dir 옵션이
                        // 적용된 후엔 절대 경로 (`m.path`) 와 module ID (`dc.id`) 가 달라져
                        // 모든 update 가 silent drop → "no code change" 로 관측됨.
                        const src = if (graph.getModule(mod_idx)) |m|
                            emitter.makeModuleId(m.path, self.options.root_dir)
                        else
                            "";
                        list[i] = try self.allocator.dupe(u8, src);
                    }
                    reparsed_paths_out = list;
                }
                self.allocator.free(inc_result.reparsed_indices);
            } else if (if (self.options.mf) |*mf| mf.exposes.len > 0 else false) {
                // P1-3: exposes 있는 remote → exposes 를 그래프 루트에 합류
                // (독립 루트). chunk gen entry_points 는 불변(exposes 는
                // 동적 lazy 청크로만). host(exposes 없음)는 경로 불변.
                const fed = @import("federation.zig");
                const mf = &self.options.mf.?;
                const be = try fed.entryWithExposes(io, self.allocator, mf, self.options.entry_points);
                defer fed.freeStrList(self.allocator, be);
                try graph.build(io, be);
            } else {
                try graph.build(io, self.options.entry_points);
            }
        }

        try rejectUnsupportedLoopPublication(graph);

        // Module Federation 연합 경계 식별 (#3318 P1-1). mf!=null 일 때만 —
        // 비-MF 빌드 영향 0. 표시·안정 ID 만(분석); wrap_kind/출력 불변.
        if (self.options.mf) |*mf| {
            const fed = @import("federation.zig");
            try fed.markBoundary(
                io,
                graph,
                mf,
                self.allocator,
                self.options.entry_points,
                self.options.preserve_modules_root,
            );
            // P3-4 (#3439): 소유권 경계 린트 — 경계 모듈이 host-owned
            // store/Provider 자체 생성 시 비-차단 경고. markBoundary 직후
            // (경계 플래그 완료, 동일 graph 순회). 빌드 영향 0(경고만).
            fed.lintOwnershipBoundary(graph);
        }

        if (graph.runtime_polyfill_roots.items.len > 0) {
            const current_rbm = self.options.run_before_main;
            const merged = try self.allocator.alloc([]const u8, graph.runtime_polyfill_roots.items.len + current_rbm.len);
            @memcpy(merged[0..graph.runtime_polyfill_roots.items.len], graph.runtime_polyfill_roots.items);
            @memcpy(merged[graph.runtime_polyfill_roots.items.len..], current_rbm);
            if (current_rbm.len > 0 and current_rbm.ptr != original_rbm.ptr) {
                self.allocator.free(current_rbm);
            }
            self.options.run_before_main = merged;
            // (#4586) graph.run_before_main_files 미러도 merged 로 갱신 — 위 1323 스냅샷은
            // 폴리필 merge *전* 값이라 stale. emitter/linker(appendRunBeforeMainCalls·
            // collectUnifiedInput 의 mangle 제외)는 이 미러를 authoritative 로 읽으므로,
            // 갱신하지 않으면 폴리필 RBM 의 래퍼 require/init 이 common 청크서 mangle 되고
            // entry 는 canonical 을 참조 → `require_core_js_... is not a function`.
            graph.run_before_main_files = merged;
        }

        // Worker 별도 빌드: new Worker(new URL(...)) 패턴에서 수집된 worker 경로를 독립 IIFE로 빌드
        var worker_output_map: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer {
            var it = worker_output_map.valueIterator();
            while (it.next()) |v| self.allocator.free(v.*);
            worker_output_map.deinit(self.allocator);
        }
        var worker_output_files: std.ArrayList(OutputFile) = .empty;
        defer worker_output_files.deinit(self.allocator);
        var worker_files_owned = true;
        errdefer if (worker_files_owned) {
            for (worker_output_files.items) |file| {
                self.allocator.free(file.path);
                self.allocator.free(file.contents);
            }
        };

        // codegen.emitNew lookup 용 per-module map. outer key = module 절대 경로 (graph 소유),
        // inner key = import_record specifier (graph 소유), value = worker chunk filename
        // (worker_output_map 소유). 본 map 은 reference 만 보관 — deinit 시 inner 만 정리.
        var worker_map_per_module: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged([]const u8)) = .empty;
        defer {
            var oit = worker_map_per_module.valueIterator();
            while (oit.next()) |inner| inner.deinit(self.allocator);
            worker_map_per_module.deinit(self.allocator);
        }

        if (timer_last) |last| {
            t_graph = @intCast(@max(0, last.untilNow(io, .awake).toNanoseconds()));
            timer_last = std.Io.Timestamp.now(io, .awake);
        }
        graph_scope.end();

        // ZNTC_DEBUG=module_stats → 모듈 분류 히스토그램 (docs/DEBUG.md §1).
        if (@import("../debug_log.zig").enabled(.module_stats)) dumpModuleStats(graph);

        // Candidate preparation does not create an entry root or execute any
        // helper. The live consumer pass activates it after tree-shaking.
        if (self.options.scope_hoist and !self.options.code_splitting and !self.options.preserve_modules and !self.options.dev_mode) {
            var may_need_interop = false;
            var modules = graph.modulesIterator();
            while (modules.next()) |module| {
                if (module.wrap_kind.isWrapped() or try @import("emitter/runtime_helpers.zig").cjsEntryDescriptorCandidate(graph, module, self.options.format, self.options.output_exports)) {
                    may_need_interop = true;
                    break;
                }
            }
            var may_need_dynamic = false;
            var dynamic_modules = graph.modulesIterator();
            while (dynamic_modules.next()) |module| {
                for (module.import_records) |record| {
                    if (record.kind == .dynamic_import and !record.resolved.isNone()) may_need_dynamic = true;
                }
            }
            if (may_need_dynamic) try @import("runtime_dynamic_import_ast.zig").installCandidate(graph, io);
            if (may_need_interop) try @import("runtime_interop_ast.zig").installCandidate(graph, io, .{
                .minify = self.options.minify_whitespace,
                .es5 = self.options.unsupported.arrow,
                .configurable_exports = self.options.configurable_exports,
            });
        }

        // Split ready namespaces consume the same registered descriptor role,
        // but the ordinary single-output candidate gate above excludes them.
        if (self.options.scope_hoist and self.options.code_splitting and
            !self.options.preserve_modules and self.options.format != .esm and !self.options.dev_mode)
        {
            var candidates = graph.modulesIterator();
            while (candidates.next()) |candidate| {
                if (!try @import("emitter/runtime_helpers.zig").asyncReadyMarkerCandidate(graph, candidate) and
                    !try @import("emitter/runtime_helpers.zig").cjsEntryDescriptorCandidate(graph, candidate, self.options.format, self.options.output_exports)) continue;
                try @import("runtime_interop_ast.zig").installCandidate(graph, io, .{
                    .minify = self.options.minify_whitespace,
                    .es5 = self.options.unsupported.arrow,
                    .configurable_exports = self.options.configurable_exports,
                });
                break;
            }
        }

        // First bounded self-namespace producer: main single-output path only.
        // The worker path intentionally retains the existing implementation.
        try @import("self_namespace_ast.zig").lower(graph, .{
            .format = self.options.format,
            .scope_hoist = self.options.scope_hoist,
            .minify_syntax = self.options.minify_syntax,
        });

        // 2. 링킹 (scope hoisting)
        // code_splitting=true일 때는 글로벌 computeRenames를 건너뛴다.
        // 각 청크가 독립된 네임스페이스이므로 emitChunks에서 per-chunk로 처리.
        // tree-shaking 이 돌면 mangling 은 tree-shake 이후로 미룬다 — dead 모듈의
        // binding 이 짧은 이름 풀(54자)을 잠식해 candidate-emit 비율이 떨어지는
        // 회귀 방지. TreeShaker 생성 조건과 동일 predicate.
        const will_tree_shake = !self.options.dev_mode and self.options.scope_hoist and self.options.tree_shaking;
        // perf/hmr-link-rename-reuse: computeRenames 가 *실제 실행* 되면 그 결과를 박제해
        // BundleResult 로 이전한다 (재사용-hit 빌드는 null — 기존 스냅샷 유지). 초기/fallback
        // 빌드에서만 채워진다.
        var rename_snapshot_out: ?@import("symbol.zig").PreservedRenames = null;
        errdefer if (rename_snapshot_out) |*s| s.deinit();
        // F5: computeRenames 가 돌았지만 buildRenameSnapshot 이 불완전 스냅샷을 폐기(null)
        // 했을 때 true. caller 가 stale preserved 를 drop 하도록 신호.
        var rename_snapshot_invalidated = false;
        var link_scope = profile.begin(.link);
        var linker: ?Linker = if (self.options.scope_hoist or self.options.dev_mode) blk: {
            var l = Linker.initWithGlobalIdentifiers(self.allocator, graph, self.options.format, self.options.global_identifiers);
            // Metro+Babel은 named import를 CommonJS property access로 낮추므로, export가
            // 실제로 없어도 런타임 값은 ReferenceError가 아니라 undefined가 된다.
            l.shim_missing_exports = self.options.shim_missing_exports or self.options.platform == .react_native;
            l.dev_mode = self.options.dev_mode;
            l.code_splitting = self.options.code_splitting;
            l.entry_error_guard = self.options.entry_error_guard;
            l.inline_requires = self.options.platform == .react_native;
            l.strict_execution_order = self.options.strict_execution_order;
            // #1621: preamble/metadata 가 __toESM/__toCommonJS 를 축약 이름으로 emit.
            l.minify_whitespace = self.options.minify_whitespace;
            l.keep_names = self.options.keep_names;
            l.configurable_exports = self.options.configurable_exports;
            // #1791 Phase D: value-ref 0 binding elision 정책을 transformer 와 동기화.
            l.verbatim_module_syntax = self.options.verbatim_module_syntax;
            // per-emit format-dependent state — setter 일원화로 emit 루프에서 매 format 마다 재호출 가능.
            const mf_opt = self.options.mf;
            l.setEmitFormat(self.options.format, .{
                .iife_globals = self.options.globals,
                .mf_remotes = if (mf_opt) |*m| m.remotes else &.{},
                .mf_static_remotes = if (mf_opt) |_| &mf_static_remotes else null,
                .inline_requires = self.options.platform == .react_native,
                .entry_error_guard = self.options.entry_error_guard,
            });
            if (mangle_report_enabled) l.mangle_report = &mangle_collector;
            l = try linkAndLowerLegacyOwned(l);
            errdefer l.deinit();
            if (self.options.code_splitting and !self.options.preserve_modules and !self.options.dev_mode and
                self.options.entry_error_guard and (self.options.format == .esm or self.options.format == .cjs))
                try @import("runtime_entry_guard_calls.zig").prepare(graph, io);
            if (self.options.preserve_modules and !self.options.dev_mode and
                self.options.entry_error_guard and (self.options.format == .esm or self.options.format == .cjs))
                try @import("runtime_entry_guard_calls.zig").prepareProvider(graph, io);

            try @import("guarded_import_callsite.zig").prepareClassicProvider(graph, &l, io);

            // perf/hmr-link-rename-reuse: HMR-incremental 경로에서 가드 통과 시
            // computeRenames 를 skip 하고 초기 빌드 rename_table 을 재주입한다.
            //
            // - capture_eligible: 스냅샷을 *만들* 수 있는 빌드(초기 dev 빌드 포함). 초기
            //   빌드는 `skip_bundle_output=false`(full output 필요)라 capture 는 여기서 허용하되
            //   reuse(inject)는 막는다. minify(prod-deconflict→mangle)는 rename_table 의미가
            //   달라 제외 — dev_mode 는 minify 비활성이라 실질 무관.
            // - reuse_eligible: 스냅샷을 *주입* 할 수 있는 빌드(skip_bundle_output=HMR-incremental).
            // 비-dev/splitting/RN prod 는 `reuse_renames=false` 라 두 경로 모두 비활성 →
            // 기존 computeRenames 경로 byte-identical(회귀 0).
            const capture_eligible = self.options.reuse_renames and
                self.options.dev_mode and
                self.options.collect_module_codes and
                !self.options.code_splitting and
                !self.options.minify_identifiers;
            const reuse_eligible = capture_eligible and self.options.skip_bundle_output;
            var can_reuse = false;
            if (reuse_eligible) {
                if (self.options.preserved_renames) |snap| {
                    const guard_ok = blk_guard: {
                        var g = profile.begin(.link_rename_reuse_guard);
                        defer g.end();
                        break :blk_guard l.renameReuseGuard(snap);
                    };
                    if (guard_ok) {
                        var inj = profile.begin(.link_inject_renames);
                        defer inj.end();
                        try l.injectPreservedRenames(snap);
                        can_reuse = true;
                    }
                }
            }

            // Phase 3b (#1328): populateReExportAliases 가 canonical_name 을 채우려면
            // computeRenames 이후여야 한다. populateImportSymbols / NamespaceAccesses /
            // SymbolRefCounts (tree-shaking companion metric) 까지 한 번에 묶어 emit.
            // 재사용 시 compute_renames=false — injectPreservedRenames 가 이미 rename_table 을
            // 채웠고, populate* 는 fresh graph 대상으로 그대로 실행(cross-module 이름 생성에 필요).
            const did_compute_renames = !self.options.code_splitting and !can_reuse;
            try l.finalize(.{
                .compute_renames = did_compute_renames,
                // (#4532 증상1 minify) preserve-modules 는 per-chunk computeChunkMangling(모든
                // 모듈이 자기 청크)이 mangle 을 전담하므로 finalize 의 전역 mangle 은 중복
                // (rename_table 을 청크마다 clear·재계산). code_splitting 이 did_compute_renames
                // 로 전역 pass 를 통째로 건너뛰는 것과 같은 이유 — 여기선 computeRenames 는 유지하고
                // (일부 populate* 가 canonical 을 참조) 낭비되는 mangle 만 끈다.
                .compute_mangling = self.options.minify_identifiers and !will_tree_shake and
                    !self.options.preserve_modules,
                // reuse-hit 만 ref_count populate skip. splitting(can_reuse=false)은 per-chunk
                // mangling 이 ref_count 를 소비하므로 반드시 populate(byte-identical 보존).
                .skip_ref_counts = can_reuse,
            });

            // computeRenames 가 실제 실행됐을 때만 스냅샷 박제(초기/fallback). 재사용-hit 는
            // 새 deconflict 가 없으니 caller 의 기존 스냅샷을 유지(여기 null).
            // F5: buildRenameSnapshot 이 null 을 반환하면(불완전 스냅샷 폐기) capture 실패다.
            // 이때 rename_snapshot_out 은 null 로 두되 invalidated 플래그를 켜, caller 가
            // reuse-hit(=유지)과 구분해 stale preserved 를 drop 하게 한다.
            if (did_compute_renames and capture_eligible) {
                if (try l.buildRenameSnapshot(self.allocator)) |snap| {
                    rename_snapshot_out = snap;
                } else {
                    rename_snapshot_invalidated = true;
                }
            }
            break :blk l;
        } else null;
        defer if (linker) |*l| l.deinit();

        if (timer_last) |last| {
            t_link = @intCast(@max(0, last.untilNow(io, .awake).toNanoseconds()));
            timer_last = std.Io.Timestamp.now(io, .awake);
        }
        link_scope.end();

        // 2.5. Tree-shaking (scope_hoist + tree_shaking 둘 다 켜져 있을 때)
        // dev_mode에서는 tree-shaking 스킵 (개발 중 모든 코드 필요)
        var shake_scope = profile.begin(.shake);
        var shaker: ?TreeShaker = if (will_tree_shake) blk: {
            var s = blk_init: {
                var init_scope = profile.begin(.shake_init);
                defer init_scope.end();
                break :blk_init try TreeShaker.init(self.allocator, graph, &(linker.?));
            };
            {
                var analyze_scope = profile.begin(.shake_analyze);
                defer analyze_scope.end();
                try s.analyze(self.options.entry_points);
            }
            var facade_guard_demand = false;
            if (linker) |*l| facade_guard_demand = try emitter.needsPreservedDefaultFacadeGuard(graph, l, self.options, &s);
            if (graph.entry_guard_invocations.items.len != 0 or facade_guard_demand)
                try @import("runtime_entry_guard_ast.zig").activate(graph, &s);

            // metadata builder + collectUnifiedInput 가 `Module.is_included` 를 신뢰해
            // tree-shake 된 모듈의 preamble emit + mangle candidate 를 건너뛸 수 있도록
            // plug. post-shake finalize 보다 먼저 켜 두어야 collectUnifiedInput 가드가
            // 활성화된다.
            if (linker) |*l| l.tree_shaker_active = true;
            if (linker) |*l| try @import("emitter/runtime_helpers.zig").activateSingleBundleInterop(graph, l, &s, self.options.format, self.options.output_exports);
            try @import("pm_dynamic_namespace.zig").lower(graph, self.options.format);
            if (linker) |*l| try @import("interop_callsite.zig").lower(graph, l, &s);
            if (linker) |*l| try @import("static_import_callsite.zig").lower(graph, l);
            if (linker) |*l| try @import("guarded_import_callsite.zig").lower(graph, l, &s);
            if (!self.options.code_splitting and self.options.format != .esm) {
                if (try @import("strict_function_context.zig").lower(graph, &s)) s.ast_mutated_after_link = true;
                if (linker) |*l| try l.publishCanonicalStrictFunctionReceipts();
            }

            // ast mutation 이 있었거나 mangle 을 일부러 미뤘던 경우 (will_tree_shake)
            // tree-shake 결과 (`is_included`) 를 반영해 한 번만 mangle 한다.
            const need_post_shake_finalize = !self.options.code_splitting and
                (s.ast_mutated_after_link or will_tree_shake);
            if (need_post_shake_finalize) {
                var post_link_scope = profile.begin(.shake_post_link_finalize);
                defer post_link_scope.end();
                if (self.options.minify_identifiers) {
                    // Mangling ranks depend on fresh semantic symbol IDs and ref counts.
                    try (&(linker.?)).finalize(.{
                        .compute_renames = true,
                        .compute_mangling = true,
                        .clear_first = true,
                        .populate_namespace_accesses = false,
                    });
                } else if (graph.dynamic_import_ast_provider != null and graph.dynamic_import_ast_provider.?.active) {
                    try (&(linker.?)).finalize(.{ .compute_renames = true, .compute_mangling = false, .clear_first = true });
                } else if (s.ast_mutated_after_link) {
                    // Tree-shake constant folding only removes/replaces references. Graph
                    // resync preserves existing canonical names, so emit only needs import
                    // and re-export metadata refreshed for the final AST snapshot.
                    const l = &(linker.?);
                    l.populateReExportAliases();
                    l.populateImportSymbols();
                    // Producer edits preserve the same semantic IDs; there
                    // is no post-analysis rename correspondence to apply.
                    // Semantic refresh can reassign graph-owned CJS runtime
                    // SymbolIds. Re-discover the factory and restore its
                    // helper-local rename entries after stale module entries
                    // have been replaced.
                    try l.prepareCjsRuntimeInternalNames();
                    // The ESM factory identity moves the same way (#5629).
                    try l.prepareEsmRuntimeName();
                }
            }
            break :blk s;
        } else null;
        if (!will_tree_shake) {
            var facade_guard_demand = false;
            if (linker) |*l| facade_guard_demand = try emitter.needsPreservedDefaultFacadeGuard(graph, l, self.options, null);
            if (graph.entry_guard_invocations.items.len != 0 or facade_guard_demand)
                try @import("runtime_entry_guard_ast.zig").activate(graph, null);
            if (linker) |*l| try @import("emitter/runtime_helpers.zig").activateSingleBundleInterop(graph, l, null, self.options.format, self.options.output_exports);
            if (linker) |*l| {
                try @import("pm_dynamic_namespace.zig").lower(graph, self.options.format);
                try @import("interop_callsite.zig").lower(graph, l, null);
                try @import("static_import_callsite.zig").lower(graph, l);
                try @import("guarded_import_callsite.zig").lower(graph, l, null);
                const strict_changed = if (!self.options.code_splitting and self.options.format != .esm) try @import("strict_function_context.zig").lower(graph, null) else false;
                try l.publishCanonicalStrictFunctionReceipts();
                if (strict_changed or (graph.dynamic_import_ast_provider != null and graph.dynamic_import_ast_provider.?.active)) try l.finalize(.{ .compute_renames = true, .compute_mangling = self.options.minify_identifiers, .clear_first = true });
            }
        }
        // tree_shaker pointer 를 linker 로 전달 — namespace force_inline 결정 (3 caller
        // in metadata.zig) 이 `isExportUsed` 로 transitively used 검사. unused
        // namespace re-export 의 X_ns inline literal 생성 skip.
        // clear defer 가 LIFO 로 shaker.deinit 보다 먼저 실행돼 dangling 방지.
        defer if (linker) |*l| {
            l.tree_shaker = null;
        };
        defer if (shaker) |*s| s.deinit();
        if (linker) |*l| if (shaker) |*s| {
            l.tree_shaker = s;
        };

        if (timer_last) |last| {
            t_shake = @intCast(@max(0, last.untilNow(io, .awake).toNanoseconds()));
            timer_last = std.Io.Timestamp.now(io, .awake);
        }
        shake_scope.end();

        // Only the post-shake selected, retained initializer can require a
        // waiter. Preserve the normal diagnostic result and emit no partial JS.
        var tla_publication_options = self.makeEmitOptions(self.options.format);
        // makeEmitOptions leaves PM selection to the physical chunk caller.
        // Publication must use that same selected layout before emission too.
        tla_publication_options.preserve_modules = self.options.preserve_modules;
        const lowered_tla_publication_blocked = try @import("lowered_tla_publication.zig").diagnose(graph, &tla_publication_options, if (shaker) |*value| value else null);
        var native_disposal_publication_blocked = try @import("native_async_disposal_publication.zig").diagnose(graph, &tla_publication_options, if (shaker) |*value| value else null, null);
        if (!native_disposal_publication_blocked and self.options.output.len > 1) {
            for (self.options.output) |config| {
                var layout = tla_publication_options;
                layout.format = config.format;
                if (try @import("native_async_disposal_publication.zig").diagnose(graph, &layout, if (shaker) |*value| value else null, null)) {
                    native_disposal_publication_blocked = true;
                    break;
                }
            }
        }

        var emit_scope = profile.begin(.emit);
        defer emit_scope.end();

        // 2.7. 폴리필 파일 내용 로딩 (--polyfill)
        var polyfill_entries: std.ArrayList(EmitOptions.PolyfillEntry) = .empty;
        defer {
            for (polyfill_entries.items) |e| {
                self.allocator.free(e.content);
                if (e.path) |p| self.allocator.free(p);
            }
            polyfill_entries.deinit(self.allocator);
        }
        var polyfill_scope = profile.begin(.emit_polyfill);
        for (self.options.polyfills) |poly_path| {
            const raw = std.Io.Dir.cwd().readFileAlloc(io, poly_path, self.allocator, std.Io.Limit.limited(10 * 1024 * 1024)) catch |err| {
                std.log.err("zntc: cannot read polyfill file '{s}': {}", .{ poly_path, err });
                continue;
            };
            const basename = std.fs.path.basename(poly_path);
            // 폴리필은 모듈 그래프를 우회해 여기서 직접 읽어 prepend 된다. Flow strip 과
            // (minify 빌드 시) whitespace minify 를 transpile 1회로 처리한다. 그렇지 않으면
            // 폴리필 원본 주석/들여쓰기/줄바꿈이 minify 번들에 그대로 남는다 (#3649).
            //
            // RN console.js 는 @noflow 이며 DevTools console callsite 의 기준 파일이다.
            // 변환하면 originalConsole bridge 의 generated line 이 원본 line 과 어긋나
            // `console.js:<generated>` 로 노출되므로, dev(비-minify) 에선 raw 로 둔다.
            // minify 빌드에선 sourcemap 자체가 단일 line 으로 minify 되어 callsite 보존
            // 의미가 없으므로 console.js 도 transpile 을 허용한다.
            // identifiers/syntax minify 는 폴리필 global 등록 안전성 때문에 제외 — whitespace 만.
            const minify_ws = self.options.minify_whitespace;
            const is_console = std.mem.eql(u8, basename, "console.js");
            const should_transpile = (self.options.flow or minify_ws) and (!is_console or minify_ws);
            const content = if (should_transpile) blk: {
                var result = transpile_mod.transpile(self.allocator, raw, poly_path, .{
                    .flow = self.options.flow,
                    .jsx_in_js = self.options.jsx_in_js,
                    // 폴리필도 verbatim 규칙을 따라야 함 — 그래야 번들 본체와 동일한 import 처리 정책.
                    .verbatim_module_syntax = self.options.verbatim_module_syntax,
                    .minify_whitespace = minify_ws,
                }) catch |err| {
                    // 트랜스파일 실패 시 원본 사용 — 단 진단 없이 조용히 넘어가면 minify 번들에
                    // 원본 주석/들여쓰기가 다시 새는 것을 알아챌 수 없으므로 경고를 남긴다(#3649 후속).
                    std.log.warn("zntc: polyfill '{s}' 트랜스파일 실패 ({s}), 원본 사용", .{ poly_path, @errorName(err) });
                    // raw 는 codegen 종결자(`;`) 보장이 없다. trailing newline 이 없으면 emitter 의
                    // minify IIFE wrap (`...content})();`) 에서 content 마지막 줄 주석/미종결 식이
                    // `})()` 를 같은 줄로 삼켜 SyntaxError 가 날 수 있어 개행을 보장한다.
                    if (raw.len > 0 and raw[raw.len - 1] != '\n') {
                        const padded = std.mem.concat(self.allocator, u8, &.{ raw, "\n" }) catch break :blk raw;
                        self.allocator.free(raw);
                        break :blk padded;
                    }
                    break :blk raw;
                };
                self.allocator.free(raw);
                // result.code 를 content 로 인계. TranspileResult.deinit 은 code 까지 free 하므로
                // code 를 복사해 content 로 쓰고 result 전체를 deinit 한다 — sourcemap/diagnostics/
                // line_offsets 누수 방지(#3649 후속). 직접 필드 free 는 누락 위험이 있어 deinit 에 일임.
                const code = self.allocator.dupe(u8, result.code) catch break :blk result.code;
                result.deinit(self.allocator);
                break :blk code;
            } else raw;
            try polyfill_entries.append(self.allocator, .{
                .name = basename,
                .content = content,
                .path = try self.allocator.dupe(u8, poly_path),
            });
        }
        polyfill_scope.end();

        // Worker subbuilds consume the parent's retained import edges. Dead
        // classic references must not change a live module worker's format.
        {
            // Resolution failures retain their exact source edge until reachability
            // is known, just like successfully resolved worker entries.
            var failed_modules = graph.modulesIterator();
            while (failed_modules.next()) |module| {
                for (module.resolved_deps.items) |dependency| {
                    if (dependency.target != .worker_failure) continue;
                    const record_index = dependency.record_index orelse return error.InvalidWorkerResolutionFailure;
                    if (dependency.kind != .worker or record_index >= module.import_records.len)
                        return error.InvalidWorkerResolutionFailure;
                    const record = module.import_records[record_index];
                    if (record.kind != .worker or record.resolved != .none or record.is_external or
                        !std.mem.eql(u8, dependency.path.bytes(), record.specifier))
                        return error.InvalidWorkerResolutionFailure;
                    if (shaker) |*active| if (!try active.isImportRecordLive(@backingInt(module.index), record_index)) continue;
                    const message = try std.fmt.allocPrint(self.allocator, "Cannot resolve worker module \"{s}\"", .{record.specifier});
                    defer self.allocator.free(message);
                    const diagnostic: BundlerDiagnostic = .{
                        .code = .unresolved_import,
                        .severity = .@"error",
                        .file_path = module.path,
                        .span = record.span,
                        .step = .resolve,
                        .message = message,
                        .suggestion = null,
                    };
                    _ = try forwardWorkerDiagnostics(graph, graph, &.{diagnostic});
                }
            }
            var gw_scope = profile.begin(.graph_worker);
            defer gw_scope.end();
            // 같은 worker 파일을 참조하는 `new Worker` 가 **모두** `type: 'module'` 일 때만 ESM 으로
            // 빌드한다 — classic 으로 로드하는 곳이 하나라도 있으면 ESM 은 거기서 SyntaxError.
            var classic_workers: std.StringHashMapUnmanaged(void) = .empty;
            defer classic_workers.deinit(self.allocator);
            for (graph.worker_entries.items) |we| {
                if (shaker) |*active| if (!try active.isImportRecordLive(@backingInt(we.source_module), we.record_index)) continue;
                const mod = graph.getModule(we.source_module) orelse continue;
                if (we.record_index >= mod.import_records.len or !mod.import_records[we.record_index].worker_module)
                    try classic_workers.put(self.allocator, we.resolved_path, {});
            }
            var failed_worker_paths: std.StringHashMapUnmanaged(void) = .empty;
            defer failed_worker_paths.deinit(self.allocator);
            for (graph.worker_entries.items) |we| {
                if (shaker) |*active| if (!try active.isImportRecordLive(@backingInt(we.source_module), we.record_index)) continue;
                // Failed paths also have one diagnostic publication despite
                // discovery/prepass replaying the same worker edge.
                if (failed_worker_paths.contains(we.resolved_path)) continue;
                // 같은 worker 파일이 여러 곳에서 참조되면 한 번만 빌드
                if (!worker_output_map.contains(we.resolved_path)) {
                    const worker_format = self.workerFormatFor(!classic_workers.contains(we.resolved_path));
                    const worker_result = try self.buildWorker(io, we.resolved_path, worker_format, graph, original_rbm, polyfill_entries.items) orelse {
                        try failed_worker_paths.put(self.allocator, we.resolved_path, {});
                        continue;
                    };
                    var result_owned = true;
                    defer if (result_owned) {
                        self.allocator.free(worker_result.filename);
                        self.allocator.free(worker_result.contents);
                        if (worker_result.assets) |assets| {
                            for (assets) |file| {
                                self.allocator.free(file.path);
                                self.allocator.free(file.contents);
                            }
                            self.allocator.free(assets);
                        }
                    };
                    const script_path = try self.allocator.dupe(u8, worker_result.filename);
                    errdefer if (result_owned) self.allocator.free(script_path);
                    const asset_count = if (worker_result.assets) |assets| assets.len else 0;
                    try worker_output_files.ensureUnusedCapacity(self.allocator, asset_count + 1);
                    try worker_output_map.put(self.allocator, we.resolved_path, worker_result.filename);
                    if (worker_result.assets) |assets| {
                        worker_output_files.appendSliceAssumeCapacity(assets);
                        self.allocator.free(assets);
                    }
                    worker_output_files.appendAssumeCapacity(.{
                        .path = script_path,
                        .contents = worker_result.contents,
                    });
                    result_owned = false;
                }

                const filename = worker_output_map.get(we.resolved_path) orelse continue;
                const mod = graph.getModule(we.source_module) orelse continue;
                if (we.record_index >= mod.import_records.len) continue;
                const spec = mod.import_records[we.record_index].specifier;

                const entry = try worker_map_per_module.getOrPut(self.allocator, mod.path);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.put(self.allocator, spec, filename);
            }
        }

        // 2.8. React Refresh 런타임 주입 (dev mode, 브라우저만)
        var refresh_scope = profile.begin(.emit_refresh);
        // RN: HMR 런타임의 __zntc_resolveRefresh()가 모듈 컨텍스트에서 lazy하게
        //      require("react-refresh/runtime")을 호출하여 __ReactRefresh 글로벌에 캐싱.
        //      polyfill 불필요 (polyfill 시점에는 모듈 시스템 미초기화).
        // 브라우저: react-refresh/runtime을 파일에서 읽어 polyfill로 주입.
        if (self.options.dev_mode and self.options.react_refresh and
            self.options.platform != .react_native)
        blk: {
            const entry_dir = if (self.options.entry_points.len > 0)
                std.fs.path.dirname(self.options.entry_points[0]) orelse "."
            else
                ".";
            const dev_path = "node_modules/react-refresh/cjs/react-refresh-runtime.development.js";
            const raw = blk2: {
                const full_path = std.fs.path.join(self.allocator, &.{ entry_dir, dev_path }) catch break :blk;
                defer self.allocator.free(full_path);
                // fs.realpath / fs.readFile 통과 → wasm VirtualFS 호환 (#1885 Phase 2).
                if (fs.realpath(io, self.allocator, full_path)) |real| {
                    defer self.allocator.free(real);
                    if (fs.readFile(io, self.allocator, real, 1024 * 1024)) |r| break :blk2 r.contents else |_| {}
                } else |_| {}
                if (fs.realpath(io, self.allocator, dev_path)) |real| {
                    defer self.allocator.free(real);
                    if (fs.readFile(io, self.allocator, real, 1024 * 1024)) |r| break :blk2 r.contents else |_| {}
                } else |_| {}
                std.log.warn("zntc: react-refresh not found — install react-refresh for HMR", .{});
                break :blk;
            };
            const preamble =
                "(function(){" ++
                "var exports = {};" ++
                "var module = { exports: exports };" ++
                "var process = { env: { NODE_ENV: \"development\" } };\n";
            const epilogue =
                "\nvar __r = module.exports;" ++
                "var __g = typeof globalThis !== \"undefined\" ? globalThis : typeof global !== \"undefined\" ? global : window;" ++
                "__g.__ReactRefresh = __r;" ++
                "__g.__REACT_REFRESH_RUNTIME__ = __r;" ++
                "if (__r.injectIntoGlobalHook) __r.injectIntoGlobalHook(__g);" ++
                "})();\n";
            const wrapped = std.mem.concat(self.allocator, u8, &.{ preamble, raw, epilogue }) catch break :blk;
            self.allocator.free(raw);
            try polyfill_entries.append(self.allocator, .{
                .name = "react-refresh-runtime",
                .content = wrapped,
            });
        }

        refresh_scope.end();

        // 3. 번들 출력 생성
        var output_scope = profile.begin(.emit_output);
        var output: []const u8 = "";
        var outputs: ?[]OutputFile = null;
        var outputs_by_format: ?[]types.FormatOutput = null;
        errdefer if (outputs_by_format) |by| {
            for (by) |fo| {
                self.allocator.free(fo.output);
                if (fo.sourcemap) |sm| self.allocator.free(sm);
            }
            self.allocator.free(by);
        };

        // multi-format emit: single 경로만 본 단계에서 지원. dev/splitting 와 조합은 후속.
        const multi_format = self.options.output.len > 1;
        if (multi_format) {
            if (self.options.dev_mode or self.options.code_splitting or self.options.preserve_modules) {
                return error.MultiFormatRequiresSinglePath;
            }
            // Module Federation 은 federation_emit.wrapContainer 가 splitting 경로 전용이라
            // single multi-emit 에서 host/remote container 가 누락 (사일런트 깨짐). MF host 는
            // 단일 IIFE/UMD/AMD 출력 한정.
            if (self.options.mf != null) {
                return error.MultiFormatNotSupportedWithModuleFederation;
            }
        }
        // #3318 P1-5: MF remote 의 mf-manifest.json (wrapContainer 산출,
        // asset_outputs 로 편입). errdefer 로 부분실패 누수 방지.
        var mf_manifest: ?[]const u8 = null;
        errdefer if (mf_manifest) |m| self.allocator.free(m);
        // code splitting 경로에서 청크별로 분리 emit 한 CSS (null = 비-splitting,
        // 이 경우 아래에서 entry 당 단일 CSS 로 fallback). 소비 후 null 로 되돌린다.
        var css_chunk_files: ?[]OutputFile = null;
        errdefer if (css_chunk_files) |f| {
            for (f) |o| {
                self.allocator.free(o.path);
                self.allocator.free(o.contents);
            }
            self.allocator.free(f);
        };

        // dev mode용 per-module codes + sourcemap
        var module_delta = false;
        var module_dev_codes_from_emit: ?[]const types.ModuleDevCode = null;
        var dev_sourcemap: ?[]const u8 = null;
        // Lazy sourcemap builder (Issue #1727) — emit 단계에서 JSON 생성을 skip 하고 builder 를
        // BundleResult 로 이관. NAPI handle 이 캐시하고 `/bundle.js.map` 요청 시 직렬화.
        var dev_sourcemap_builder: ?*@import("../codegen/sourcemap.zig").SourceMapBuilder = null;

        // Lazy compilation (RFC docs/RFC_LAZY_COMPILATION.md): dev_mode + code_splitting +
        // lazy_compilation 이면 단일 번들 경로 대신 아래 청크 경로로 우회한다. dev 의 단일번들
        // init lowering(__zntc_modules[dev_id])은 청크 경계를 못 넘으므로(issue #4038),
        // linker/emit 의 code_splitting 게이트가 splitting 시 프로덕션 init 으로 fallback 한다.
        // kill-switch — lazy_compilation=false(또는 code_splitting=false)면 기존 dev 단일 번들 100% 보존.
        const dev_split = self.options.dev_mode and self.options.code_splitting and self.options.lazy_compilation;
        if (lowered_tla_publication_blocked or native_disposal_publication_blocked) {
            output = try self.allocator.dupe(u8, "");
            outputs = try self.allocator.alloc(OutputFile, 0);
        } else if (self.options.dev_mode and !dev_split) {
            // Dev mode: 프로덕션 파이프라인 재사용 (__commonJS/__esm 래핑 + HMR 런타임).
            var dev_emit_opts = self.makeEmitOptions(self.options.format);
            dev_emit_opts.sourcemap.enable = true;
            dev_emit_opts.dev_mode = true;
            // 단일번들 dev 는 code_splitting=false 라 useDevModuleRegistry 가 lazy 와 무관히 true 지만,
            // 일관성 위해 전파(단일번들 경로에서도 dev lowering 유지).
            dev_emit_opts.lazy_compilation = self.options.lazy_compilation;
            dev_emit_opts.react_refresh = self.options.react_refresh;
            dev_emit_opts.collect_module_codes = self.options.collect_module_codes;
            dev_emit_opts.skip_bundle_output = self.options.skip_bundle_output;
            dev_emit_opts.polyfills = polyfill_entries.items;
            dev_emit_opts.run_before_main = self.options.run_before_main;
            dev_emit_opts.worker_map_per_module = &worker_map_per_module;

            // RN Fast Refresh: react-refresh/runtime 모듈의 dev_id 를 찾아 둔다.
            // __zntc_resolveRefresh 가 전역 require 대신 __zntc_modules[id] 로 이 runtime 을
            // 꺼내 setUpReactRefresh 와 동일 인스턴스를 공유한다(Metro 호환). 아래로 전파.
            const find_refresh_id = self.options.react_refresh and self.options.platform == .react_native;
            var refresh_runtime_id: ?[]const u8 = null;
            for (0..graph.moduleCount()) |i| {
                const idx = ModuleIndex.fromUsize(i);
                const m = graph.getModule(idx) orelse continue;
                const mid = emitter.makeModuleId(m.path, self.options.root_dir);
                graph.setDevId(idx, mid);
                if (find_refresh_id and refresh_runtime_id == null and isReactRefreshRuntimePath(m.path)) {
                    // mid 는 graph 소유 path 의 부분 slice — emit 동안 graph 유효(복사/free 금지, Arena 규칙).
                    refresh_runtime_id = mid;
                }
            }
            dev_emit_opts.react_refresh_runtime_dev_id = refresh_runtime_id;

            const emit_result = try emitter.emitWithTreeShaking(
                io,
                self.allocator,
                graph,
                &dev_emit_opts,
                if (linker) |*l| l else null,
                null, // dev mode: tree-shaking 비활성
            );
            output = emit_result.output;
            module_delta = emit_result.module_delta;
            module_dev_codes_from_emit = emit_result.module_codes;
            dev_sourcemap = emit_result.sourcemap;
            dev_sourcemap_builder = emit_result.sourcemap_builder;
        } else if (self.options.code_splitting or self.options.preserve_modules) {
            // Code splitting / preserve-modules 경로: 청크 그래프 생성 → 다중 파일 출력
            var chunk_graph = if (self.options.preserve_modules)
                try chunk_mod.generatePreserveModulesChunks(
                    self.allocator,
                    graph,
                    self.options.entry_points,
                    if (shaker) |*s| s else null,
                )
            else
                try chunk_mod.generateChunks(self.allocator, graph, self.options.entry_points, .{
                    .shaker = if (shaker) |*s| s else null,
                    .manual_chunks = self.options.manual_chunks,
                    .manual_resolver = self.options.manual_chunks_resolver,
                    .manual_resolver_ctx = self.options.manual_chunks_ctx,
                    .inline_dynamic_imports = self.options.inline_dynamic_imports,
                    .run_before_main = self.options.run_before_main,
                    .reg_split = self.options.format.isWrappedFormat() and !self.options.preserve_modules,
                });
            defer chunk_graph.deinit();
            try @import("runtime_entry_guard_calls.zig").place(graph, &chunk_graph);

            // 작은 common 청크 병합 (Rollup experimentalMinChunkSize 류).
            // computeCrossChunkLinks *전* — cross-chunk import 가 병합 후 기준 재계산.
            if (!self.options.preserve_modules and self.options.min_chunk_size > 0) {
                chunk_mod.mergeSmallChunks(&chunk_graph, graph, self.options.min_chunk_size);
            }

            // (#4532) preserve_modules(ESM/CJS 출력)의 cross-file 심볼 네이밍 게이트.
            // ESM 은 `import { X as global }` 로, CJS 는 forwarding 썽크(`let global; global =
            // m.global`, chunks.zig)로 전역명을 materialize 한다 — 소비자 본문·forwarding·provider
            // export 셋이 같은 전역명에 합의(증상1 동명 붕괴 `BB` 해소). CJS forwarding read 도
            // provider export 키(전역명 orelse export명)로 읽어야 provider 방출과 일치한다(chunks.zig).
            // minify 도 포함(증상1 minify): computeChunkMangling 을 preserve-modules 에도 열어
            // (linker.zig) per-chunk mangle 이 occupied_names(전역명)를 예약하므로, mangled nested
            // 로컬이 소비 전역명을 shadow 하지 않는다 — splitting 과 동일 메커니즘으로 통일.
            // ⚠️ `!dev_mode` 도 필수: dev 는 namespace member rewrite 가 wrapped local(`(init(),
            // exp.local)`)을 쓰고 negotiated 전역명 경로를 안 타 동명 멤버가 붕괴한다(code-review).
            const pm_xchunk_naming = self.options.preserve_modules and
                (self.options.format == .esm or self.options.format == .cjs) and
                !self.options.dev_mode;
            // (#4532 증상2) computeCrossChunkLinks 의 direct `import * as ns`(leaf ESM-wrap dep) fan-out
            // 을 이 게이트로 한정 — dep export 를 소비자 imports_from 에 등록해 아래 네이밍/provider
            // emit 이 발화한다(안 하면 평탄화된 bare 멤버 val/greet 가 미정의 → ReferenceError).
            chunk_graph.pm_xchunk_naming = pm_xchunk_naming;

            try chunk_mod.computeCrossChunkLinks(&chunk_graph, graph, self.allocator, if (linker) |*l| l else null);

            // (#4120/#4532) metadata 가 consumer↔canonical 청크 동일성을 판정하도록 module_to_chunk 를
            // 빌려준다(borrow, emit 동안 유효). preserve-modules(ESM)도 대여 — 없으면 isCrossChunkConsumer
            // 가 false 라 소비자 본문 rewrite 가 죽어 동명 심볼 붕괴(증상1). splitting 항의 `!preserve_modules`
            // 는 splitting+preserve+cjs 조합에서 새 네이밍 발화(ReferenceError) 회귀를 막으려 유지.
            // defer 로 scope 이탈 시 chunk_graph.deinit 전에 dangling 차단.
            if (linker) |*l| {
                if ((self.options.code_splitting and !self.options.preserve_modules) or pm_xchunk_naming)
                    l.module_to_chunk = chunk_graph.module_to_chunk;
            }
            defer if (linker) |*l| {
                l.module_to_chunk = null;
            };

            // RFC #3940 / #4101 — cross-chunk 전역 일관 네이밍 채우기. imports_from 확정 직후.
            // dev_split + production splitting 모두. dev 는 emitLazyEntryExportAll local-key +
            // override(lazy 전용)로, production 은 provider 가 전역명을 public 으로 노출(`export
            // { local as global }`) + 소비자 import key=global 로 일치(emit 측 분기). 단순 export
            // (local==export명)는 global==export명이라 byte-identical, 동명 충돌(global=`v$1`)·공유
            // default·renamed export 만 달라진다. (#4532) preserve_modules 도 포함한다 — provider
            // emit 측이 #4528 의 `pm_wrapped_esm_provider` 로 이미 전역명을 노출하므로 consumer 만
            // 바뀌는 mismatch 는 없다. 단 computeCrossChunkGlobalNames 안에서 **wrap 된 owner 로 한정**
            // 한다(non-wrap ESM provider 는 자연명 export → 전역명 붙이면 provider/consumer 어긋남).
            if (linker) |*l| {
                if ((self.options.code_splitting and !self.options.preserve_modules) or pm_xchunk_naming) {
                    try chunk_mod.computeCrossChunkGlobalNames(self.allocator, &chunk_graph, l);
                    try l.prepareCrossChunkRuntimeHelperNames();
                }
            }

            var emit_opts = self.makeEmitOptions(self.options.format);
            emit_opts.preserve_modules = self.options.preserve_modules;
            emit_opts.preserve_modules_root = self.options.preserve_modules_root;
            emit_opts.worker_map_per_module = &worker_map_per_module;
            // Lazy dev-splitting: emitModule 이 dev wrapping(minify skip 등)을 적용하도록
            // dev_mode 전파. cross-chunk static 해석은 production __zntc_require 가 담당(metadata
            // 게이트 emit_opts.code_splitting=true 로 production init 유지, issue #4038 회피).
            // RFC_LAZY_DEV_MODULE_HMR PR-2: setDevId 로 dev_id 를 채워 finalize wrap-all + 청크
            // 등록 prelude(chunks.zig)가 모듈을 글로벌 __zntc_modules 에 per-module 등록 →
            // cross-chunk hot-replace 의 *레지스트리 substrate* 완성. sourcemap 은 dev on.
            if (dev_split) {
                emit_opts.dev_mode = true;
                // dev_split = dev+splitting+lazy → useDevModuleRegistry()=true 라 esm_wrap 의
                // re-export/init/getter lowering 이 글로벌 레지스트리로 크로스청크 해석(#4038 잔재 해소).
                emit_opts.lazy_compilation = true;
                emit_opts.sourcemap.enable = true;
                // RFC_LAZY_DEV_MODULE_HMR PR-5: react_refresh 전파(단일번들 경로 1628 과 동일).
                // dev_split 도 wrap-all(.esm)이라 emitModule/esm_wrap 의 Fast Refresh 경로
                // (esm_wrap:960 has_refresh save/restore = 실제 $RefreshReg$ 바인딩 + emitter:1996
                // `__zntc_make_hot(id).accept()` 주입)가 게이트(`dev_mode and react_refresh`,
                // !code_splitting 아님)를 그대로 만족 → split 청크 컴포넌트가 Fast Refresh accept 를
                // 받아 hot-replace 시 리로드 대신 state 보존. $RefreshReg$/__zntc_make_hot/
                // __zntc_resolveRefresh 는 entry HMR_RUNTIME 가 글로벌 노출 → cross-chunk 동작.
                emit_opts.react_refresh = self.options.react_refresh;
                // TODO(RN Fast Refresh): dev_split 경로는 아직 react_refresh_runtime_dev_id 를
                // 전파하지 않는다 → RN(Hermes)에서 __zntc_resolveRefresh 가 __zntc_modules 레지스트리
                // 대신 전역 require fallback(Hermes 엔 없음)으로 빠져 Fast Refresh 가 무력화된다.
                // 단일번들 경로(~1652)처럼 아래 setDevId 루프에서 isReactRefreshRuntimePath 로
                // react-refresh/runtime dev_id 를 잡아 emit_opts.react_refresh_runtime_dev_id 에
                // 전파하는 후속 PR 필요. dev_split 은 code_splitting+lazy_compilation 동시일 때만이라
                // RN dev 에선 드물어 1차 PR scope 에서 제외.
                // RFC_LAZY_DEV_MODULE_HMR PR-1: emitChunks 가 per-module HMR code 를
                // 수집하도록 collect_module_codes 전파(단일번들 경로와 동일 게이트).
                emit_opts.collect_module_codes = self.options.collect_module_codes;
                // PR-2: dev_id 설정(단일번들 경로 1635~1640 과 동일). wrap-all 이 켜진
                // dev_split 에서 dev lowering 이 __zntc_modules[dev_id] 를 emit 하는데
                // dev_id 가 비면 __zntc_modules[""] 누출 → setDevId 로 모듈 ID 채움.
                for (0..graph.moduleCount()) |i| {
                    const idx = ModuleIndex.fromUsize(i);
                    const m = graph.getModule(idx) orelse continue;
                    graph.setDevId(idx, emitter.makeModuleId(m.path, self.options.root_dir));
                }
            }

            // CSS 코드스플리팅 계획을 emitChunks *전* 에 세워, 동적 청크가
            // 자기 CSS 를 런타임 <link> 로 로드하는 prologue 를 content-hash
            // 계산 전에 주입한다(JS 청크 해시 무결성). CSS 실패는 번들 실패로
            // 번지지 않게 흡수(기존 css emit 의 관용과 동일).
            const css_emit = @import("css_emitter.zig");
            var css_plan: ?[]css_emit.CssChunkPlanEntry = null;
            errdefer if (css_plan) |p| {
                for (p) |e| {
                    self.allocator.free(e.path);
                    self.allocator.free(e.contents);
                }
                self.allocator.free(p);
            };
            var css_hrefs: ?[]?[]const u8 = null;
            errdefer if (css_hrefs) |h| self.allocator.free(h);
            if (!self.options.preserve_modules) {
                css_plan = css_emit.planCssChunks(self.allocator, graph, &chunk_graph, self.options.css_names) catch null;
                if (css_plan) |p| {
                    css_hrefs = css_emit.planChunkHrefs(self.allocator, p, chunk_graph.chunkCount()) catch null;
                    emit_opts.chunk_css_hrefs = css_hrefs;
                }
            }

            if (try @import("native_async_disposal_publication.zig").diagnose(graph, &emit_opts, if (shaker) |*value| value else null, &chunk_graph)) {
                output = try self.allocator.dupe(u8, "");
                outputs = try self.allocator.alloc(OutputFile, 0);
            } else outputs = try emitter.emitChunksWithIo(
                io,
                self.allocator,
                graph,
                &chunk_graph,
                &emit_opts,
                if (linker) |*l| l else null,
            );
            errdefer if (outputs) |outs| {
                for (outs) |o| o.deinit(self.allocator);
                self.allocator.free(outs);
            };

            // dev+split per-module HMR code 평탄화 (RFC_LAZY_DEV_MODULE_HMR PR-1):
            // emitChunks 가 청크별로 수집한 module_dev_codes 를 단일 slice 로 모아
            // BundleResult.module_dev_codes 로 노출 → onRebuild 의 updates 계산이
            // 단일번들과 동일하게 동작. 각 OutputFile.module_dev_codes 의 소유 메모리는
            // 여기서 평탄화 slice 로 이전(항목 dupe 없이 move) 후 원본 필드는 비운다 —
            // OutputFile.deinit 의 이중 해제 방지. dev_split 아닐 땐 전부 null 이라 no-op.
            if (dev_split) {
                if (outputs) |outs| {
                    var flat: std.ArrayList(types.ModuleDevCode) = .empty;
                    errdefer {
                        types.ModuleDevCode.freeItems(flat.items, self.allocator);
                        flat.deinit(self.allocator);
                    }
                    for (outs) |*o| {
                        const codes = o.module_dev_codes orelse continue;
                        try flat.appendSlice(self.allocator, codes);
                        // 항목 소유권을 flat 으로 이전 — 백킹 slice 만 해제(항목은 move).
                        self.allocator.free(codes);
                        o.module_dev_codes = null;
                    }
                    if (flat.items.len > 0) {
                        module_dev_codes_from_emit = try flat.toOwnedSlice(self.allocator);
                    } else {
                        flat.deinit(self.allocator);
                    }
                }
            }

            // P1-3 (#3385): MF container emit — entry 청크 부트스트랩을
            // webpack-style container(init/get, globalName 대입)로 후처리
            // wrap. 게이트는 markBoundary(graph.build 후)와 동일 관례.
            if (self.options.mf) |*mf|
                // #3468: chunk_graph + css_hrefs(planChunkHrefs, 위에서
                // 계산) 전달 → expose CSS 산출을 manifest assets.css 게시.
                mf_manifest = try @import("federation_emit.zig").wrapContainer(io, self.allocator, outputs.?, mf, graph, &chunk_graph, css_hrefs, self.options.public_path);

            // emitChunks 가 href 를 청크 내용으로 복사 완료 → 이제 plan 의
            // path/contents 소유권을 OutputFile 로 이전(plan 컨테이너만 해제).
            if (css_plan) |p| {
                css_chunk_files = css_emit.planToOutputFiles(self.allocator, p) catch null;
                self.allocator.free(p);
                css_plan = null;
            }
            if (css_hrefs) |h| {
                self.allocator.free(h);
                css_hrefs = null;
            }

            // output은 빈 문자열 — code splitting 시 outputs를 사용
            output = try self.allocator.dupe(u8, "");
        } else if (multi_format) {
            // Multi-format single-path emit. 매 OutputConfig 마다 linker setEmitFormat 으로
            // format-dependent state 갱신, emit 결과 누적. 첫 entry 의 결과를 `output` /
            // `dev_sourcemap` 에 alias 로 노출 (backward-compat).
            //
            // 산출물 정책 (PR-H):
            //   - bundle.js 본문 = format 별 (outputs_by_format[*].output)
            //   - CSS / worker / asset = graph 기반이라 *format 무관, 공유*. result.asset_outputs
            //     가 모든 OutputConfig 와 공유 (한 번만 emit). 사용자가 per-format CSS 원하면
            //     build() 를 두 번 호출.
            //   - mf_manifest = MF + multi-format 거부 (위 validation) 라 항상 null.
            const by = try self.allocator.alloc(types.FormatOutput, self.options.output.len);
            errdefer self.allocator.free(by);
            const mf_opt2 = self.options.mf;
            var filled: usize = 0;
            errdefer {
                var k: usize = 0;
                while (k < filled) : (k += 1) {
                    if (by[k].output.len > 0) self.allocator.free(by[k].output);
                    if (by[k].sourcemap) |sm| self.allocator.free(sm);
                }
            }
            for (self.options.output, 0..) |cfg, i| {
                if (linker) |*l| {
                    l.setEmitFormat(cfg.format, .{
                        .iife_globals = cfg.globals,
                        .mf_remotes = if (mf_opt2) |*m| m.remotes else &.{},
                        .mf_static_remotes = if (mf_opt2) |_| &mf_static_remotes else null,
                        .inline_requires = self.options.platform == .react_native,
                        .entry_error_guard = self.options.entry_error_guard,
                    });
                    l.resetEmitTransients();
                }
                // 그래프는 `self.options.format` 기준으로 **한 번** 변환됐다. 게이트는 그
                // 변환을 따라가야 하므로 인자는 그래프 기준값, 방출 format 만 덮어쓴다.
                var emit_opts = self.makeEmitOptions(self.options.format);
                emit_opts.format = cfg.format;
                emit_opts.polyfills = polyfill_entries.items;
                emit_opts.worker_map_per_module = &worker_map_per_module;
                if (self.options.sourcemap.enable) emit_opts.sourcemap.enable = true;
                const emit_result = try emitter.emitWithTreeShaking(
                    io,
                    self.allocator,
                    graph,
                    &emit_opts,
                    if (linker) |*l| l else null,
                    if (shaker) |*s| s else null,
                );
                by[i] = .{
                    .format = cfg.format,
                    .output = emit_result.output,
                    .sourcemap = emit_result.sourcemap,
                };
                filled = i + 1;
            }
            // 첫 entry 의 output/sourcemap 을 result.output / dev_sourcemap 으로 *move* — 동일
            // 메모리 중복 alloc 회피. by[0] 의 슬라이스는 빈 슬라이스로 marker, deinit 의 가드가
            // 빈 슬라이스 free 를 skip. outputs_by_format = by 는 *마지막* statement 로 두어
            // 이후 try 가 없음을 보장 — outer errdefer 가 double-free 트리거하지 않음.
            output = by[0].output;
            by[0].output = &.{};
            if (by[0].sourcemap) |sm| {
                dev_sourcemap = sm;
                by[0].sourcemap = null;
            }
            outputs_by_format = by;
        } else {
            // 단일 파일 경로 (tree shaking + 소스맵 지원)
            var emit_opts = self.makeEmitOptions(self.options.format);
            emit_opts.polyfills = polyfill_entries.items;
            emit_opts.worker_map_per_module = &worker_map_per_module;
            if (self.options.sourcemap.enable) emit_opts.sourcemap.enable = true;
            const emit_result = try emitter.emitWithTreeShaking(
                io,
                self.allocator,
                graph,
                &emit_opts,
                if (linker) |*l| l else null,
                if (shaker) |*s| s else null,
            );
            output = emit_result.output;
            dev_sourcemap = emit_result.sourcemap;
            dev_sourcemap_builder = emit_result.sourcemap_builder;
        }
        errdefer self.allocator.free(output);

        if (timer_last) |last| {
            t_emit = @intCast(@max(0, last.untilNow(io, .awake).toNanoseconds()));
        }

        output_scope.end();

        // 파이프라인 단계별 타이밍 출력은 `--profile` 을 통해 `profile` 모듈이 담당.
        // 이 `t_graph/t_link/t_shake/t_emit` 은 `BundleResult.timings` 를 채워
        // NAPI `WatchRebuildEvent.phaseDurations` 로 노출 (HMR 관측성).

        // 4. 진단 메시지 deep copy (graph.deinit 후에도 문자열 유효하도록).
        // graph.diagnostics + linker.fatal_diagnostics (IIFE unresolved 등, #1791) 병합.
        const link_diag_len = if (linker) |*l| l.fatal_diagnostics.items.len else 0;
        const diagnostics: ?[]BundleResult.OwnedDiagnostic = if (graph.diagnostics.items.len > 0 or link_diag_len > 0) blk: {
            const total = graph.diagnostics.items.len + link_diag_len;
            const diags = try self.allocator.alloc(BundleResult.OwnedDiagnostic, total);
            errdefer self.allocator.free(diags);
            // M1 수정: 부분 할당 후 OOM 시 이미 복사한 문자열 해제
            var filled: usize = 0;
            errdefer for (diags[0..filled]) |d| {
                self.allocator.free(d.message);
                self.allocator.free(d.file_path);
                if (d.suggestion) |s| self.allocator.free(s);
            };
            try copyDiagnostics(self.allocator, diags, graph.diagnostics.items, &filled, graph);
            if (linker) |*l| {
                try copyDiagnostics(self.allocator, diags, l.fatal_diagnostics.items, &filled, graph);
            }
            break :blk diags;
        } else null;

        // 5. 모듈 경로 수집 (dev server watch용)
        const module_paths: ?[]const []const u8 = if (graph.moduleCount() > 0) blk: {
            const paths = try self.allocator.alloc([]const u8, graph.moduleCount());
            errdefer self.allocator.free(paths);
            var path_count: usize = 0;
            errdefer for (paths[0..path_count]) |p| self.allocator.free(p);
            var it = graph.modulesIterator();
            while (it.next()) |m| {
                // watcher 가 실제로 stat/감시할 **디스크 경로** 여야 한다 (#4467).
                // `?raw` / `?url` 모듈의 path 는 `/abs/x.txt?raw` 라 디스크에 없는
                // 이름이다 — 그대로 넘기면 watcher 가 존재하지 않는 파일을 감시하고
                // 진짜 `/abs/x.txt` 는 아무도 안 봐서, 편집해도 rebuild 가 안 걸린다.
                paths[path_count] = try self.allocator.dupe(u8, m.diskPath());
                path_count += 1;
            }
            break :blk paths;
        } else null;

        // PR-3b-iii: lazy seed 경로 스냅샷 — dev server on-demand 역참조용. lazy_compilation
        // 빌드에서만 채운다(graph 가 deinit 되기 전 dupe). seed 가 없으면 null.
        const lazy_seed_paths: ?[]const []const u8 = if (self.options.lazy_compilation and graph.lazy_seeds.items.len > 0) blk: {
            const paths = try self.allocator.alloc([]const u8, graph.lazy_seeds.items.len);
            errdefer self.allocator.free(paths);
            var seed_count: usize = 0;
            errdefer for (paths[0..seed_count]) |p| self.allocator.free(p);
            for (graph.lazy_seeds.items) |seed| {
                paths[seed_count] = try self.allocator.dupe(u8, seed.path);
                seed_count += 1;
            }
            break :blk paths;
        } else null;

        // 5.5. Asset 파일 수집 (file/copy 로더 — 출력 디렉토리에 복사할 파일들).
        // scale_variants가 있으면 base + @2x/@3x 각각 별개 OutputFile로 emit해서
        // RN 런타임이 해상도별 파일을 로드할 수 있게 한다.
        const asset_outputs = try self.collectGraphAssets(graph);
        var graph_assets_owned = true;
        errdefer if (graph_assets_owned) {
            if (asset_outputs) |files| {
                for (files) |file| {
                    self.allocator.free(file.path);
                    self.allocator.free(file.contents);
                }
                self.allocator.free(files);
            }
        };

        // 6. Dev mode: per-module codes (동일 타입이므로 변환 불필요)
        const module_dev_codes = module_dev_codes_from_emit;

        // 7. Metafile JSON 생성 (--metafile / --analyze)
        var metafile_scope = profile.begin(.emit_metafile);
        const metafile_json: ?[]const u8 = if (self.options.metafile or self.options.analyze)
            try generateMetafileJson(
                self.allocator,
                graph,
                output,
                outputs,
                if (self.options.mf) |*mf| mf else null,
                self.options.mf_sign_key_path != null,
            )
        else
            null;
        metafile_scope.end();

        // PR7-2c: emit chunk(this.emitFile type:'chunk')의 최종 출력 파일명을 emit_store 에
        // back-fill → generateBundle hook 의 this.getFileName(chunkRef) 가 확정된 [name]-[hash]
        // 파일명을 반환(명시 fileName 없는 auto chunk). emit chunk 모듈은 자기 chunk 의 entry 라
        // 그 chunk OutputFile.module_ids 에 chk.id 가 포함된다. 명시 fileName chunk 는 skip.
        if (emit_store.chunks.items.len > 0) {
            if (outputs) |outs| {
                for (emit_store.chunks.items) |chk| {
                    for (outs) |out| {
                        if (out.kind != .chunk) continue;
                        const matched = for (out.module_ids) |mid| {
                            if (std.mem.eql(u8, mid, chk.id)) break true;
                        } else false;
                        if (matched) {
                            emit_store.setChunkFileName(chk.id, out.path) catch {};
                            break;
                        }
                    }
                }
            }
        }

        // 8. Plugin: generateBundle 훅 — 번들 완료 후 모든 플러그인에 알림
        if (self.options.plugins.len > 0) {
            const runner = plugin_mod.PluginRunner.init(self.options.plugins);
            const gen_outputs: []const emitter.OutputFile = if (outputs) |outs|
                outs
            else
                &.{.{ .path = "bundle.js", .contents = output }};
            // PR7-2c: emit_store 를 hook_ctx 로 전달 → generateBundle 의 this.getFileName(chunkRef)
            // 가 back-fill 된 chunk 파일명을 반환(청킹 후라 확정).
            var gen_hook_ctx: plugin_mod.HookContext = .{ .emit_store = @ptrCast(&emit_store) };
            defer gen_hook_ctx.deinit();
            runner.runGenerateBundle(gen_outputs, &gen_hook_ctx);
        }

        // 5.6. CSS 번들 수집 (엔트리별 CSS 모듈 연결)
        var css_scope = profile.begin(.emit_css);
        defer css_scope.end();
        var css_output_files: std.ArrayList(OutputFile) = .empty;
        defer css_output_files.deinit(self.allocator);
        var css_files_owned = true;
        errdefer if (css_files_owned) {
            for (css_output_files.items) |file| {
                self.allocator.free(file.path);
                self.allocator.free(file.contents);
            }
        };
        {
            const css_emit = @import("css_emitter.zig");
            if (css_chunk_files) |files| {
                // code splitting: 청크별 CSS 를 그대로 사용 (소유권 이전).
                for (files) |f| {
                    css_output_files.append(self.allocator, f) catch {
                        self.allocator.free(f.path);
                        self.allocator.free(f.contents);
                    };
                }
                self.allocator.free(files);
                css_chunk_files = null;
            } else {
                // 비-splitting / preserve-modules: entry 당 단일 CSS (기존 동작).
                for (self.options.entry_points) |ep| {
                    const resolved = graph.path_to_module.get(ep) orelse continue;
                    if (css_emit.emitCssBundle(self.allocator, graph, resolved, self.options.css_names)) |css_out| {
                        css_output_files.append(self.allocator, css_out) catch {};
                    }
                }
                // 두 entry 가 같은 stem(예: pages/a/index.tsx + pages/b/index.tsx)
                // 이면 emitCssBundle 가 둘 다 같은 path 의 OutputFile 을 반환 →
                // writeFileSync 가 한쪽을 overwrite (silent CSS 손실). splitting
                // 경로(planCssChunks 내부 disambiguatePathCollisions)와 같은
                // 정책으로 비-splitting 경로도 충돌 그룹에 한해 content-hash
                // disambiguator 를 자동 부여한다. CSS 실패는 번들 실패로 번지지
                // 않게 흡수(기존 css emit 의 관용과 동일).
                css_emit.disambiguateOutputFilePaths(self.allocator, css_output_files.items) catch {};
            }
        }

        // this.emitFile (PR5): plugin 이 emit 한 asset 을 OutputFile(kind=.asset)로 변환.
        // path/contents 를 새로 dupe — emit_store 는 scratch 로 deinit 되므로 OutputFile 이
        // 자기 복사본을 소유해야 한다(OutputFile.deinit 이 path+contents 해제).
        var emit_asset_files: std.ArrayList(OutputFile) = .empty;
        defer emit_asset_files.deinit(self.allocator);
        var emit_files_owned = true;
        errdefer if (emit_files_owned) {
            for (emit_asset_files.items) |file| {
                self.allocator.free(file.path);
                self.allocator.free(file.contents);
            }
        };
        for (emit_store.assets.items) |a| {
            const path = try self.allocator.dupe(u8, a.file_name);
            errdefer self.allocator.free(path);
            const contents = try self.allocator.dupe(u8, a.source);
            errdefer self.allocator.free(contents);
            try emit_asset_files.append(self.allocator, .{ .path = path, .contents = contents, .kind = .asset });
        }
        // 결정성(#3564): emit 순서는 worker 스케줄링(병렬 transform) 의존이라 path 로 정렬해
        // outputFiles 의 asset 순서를 run 간 안정화한다. (MVP 는 fileName 중복 검출 안 함 —
        // 같은 fileName 을 두 번 emit 하면 동일 path OutputFile 2개. Rollup 은 throw, follow-up.)
        std.mem.sort(OutputFile, emit_asset_files.items, {}, struct {
            fn lessThan(_: void, a: OutputFile, b: OutputFile) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lessThan);

        // Worker + CSS + emit asset + mf-manifest 출력 파일을 asset_outputs에 합침
        const final_asset_outputs: ?[]OutputFile = if (worker_output_files.items.len > 0 or asset_outputs != null or css_output_files.items.len > 0 or emit_asset_files.items.len > 0 or mf_manifest != null) blk: {
            const existing = if (asset_outputs) |a| a.len else 0;
            const mf_n: usize = if (mf_manifest != null) 1 else 0;
            // P2-2 (#3422): manifest 산출 시 SHA-256 무결성 sidecar 도 1개.
            // P2-3 (#3423): + 키 지정 시 Ed25519 `.sig` 1개 (opt-in).
            const sig_n: usize = if (mf_n == 1 and self.options.mf_sign_key_path != null) 1 else 0;
            const total = existing + worker_output_files.items.len + css_output_files.items.len + emit_asset_files.items.len + mf_n * 2 + sig_n;
            var mf_paths: [3]?[]const u8 = .{ null, null, null };
            var mf_contents: [2]?[]const u8 = .{ null, null };
            errdefer {
                for (mf_paths) |path| if (path) |bytes| self.allocator.free(bytes);
                for (mf_contents) |content| if (content) |bytes| self.allocator.free(bytes);
            }
            const merged = try self.allocator.alloc(OutputFile, total);
            errdefer self.allocator.free(merged);
            if (asset_outputs) |a| {
                @memcpy(merged[0..a.len], a);
            }
            for (worker_output_files.items, 0..) |wf, i| {
                merged[existing + i] = wf;
            }
            const css_start = existing + worker_output_files.items.len;
            for (css_output_files.items, 0..) |cf, i| {
                merged[css_start + i] = cf;
            }
            const emit_start = css_start + css_output_files.items.len;
            for (emit_asset_files.items, 0..) |ef, i| {
                merged[emit_start + i] = ef;
            }
            if (mf_manifest) |m| {
                const slot = emit_start + emit_asset_files.items.len;
                // P2-2: manifest + 모든 JS 출력 청크의 SHA-256 SRI sidecar.
                // m(아직 살아있음) + outputs(최종 바이트, placeholder 치환
                // 완료) 입력. sidecar 자신·서명은 미포함(P2-3 서명 자기참조
                // 순환 회피). 컴퓨트→dup 순서 + errdefer 로 부분실패 누수 차단
                // (성공 전 mf_manifest 가 m 소유 → 이중해제 없음).
                const sidecar = try @import("mf_integrity.zig").buildSidecar(
                    self.allocator,
                    "mf-manifest.json",
                    m,
                    outputs orelse &.{},
                );
                mf_contents[0] = sidecar;
                const pm = try self.allocator.dupe(u8, "mf-manifest.json");
                mf_paths[0] = pm;
                const ps = try self.allocator.dupe(u8, "mf-manifest.json.integrity.json");
                mf_paths[1] = ps;
                // P2-3: 키 지정 시 sidecar 를 Ed25519 서명 → 별도 `.sig`
                // (자기참조 순환 회피 — sidecar 불변). 키 오류=fail-fast
                // (보안 의도라 silent skip 금지). 부분실패 누수는 errdefer.
                var sig_json: ?[]const u8 = null;

                var psig: ?[]const u8 = null;

                if (self.options.mf_sign_key_path) |keypath| {
                    const key_txt = std.Io.Dir.cwd().readFileAlloc(io, keypath, self.allocator, std.Io.Limit.limited(4096)) catch
                        return error.MfSignKeyRead;
                    defer self.allocator.free(key_txt);
                    const trimmed = std.mem.trim(u8, key_txt, " \t\r\n");
                    const Dec = std.base64.standard.Decoder;
                    var seed: [32]u8 = undefined;
                    if ((Dec.calcSizeForSlice(trimmed) catch return error.MfSignKeyInvalid) != seed.len)
                        return error.MfSignKeyInvalid;
                    Dec.decode(&seed, trimmed) catch return error.MfSignKeyInvalid;
                    sig_json = try @import("mf_integrity.zig").signSidecar(self.allocator, sidecar, seed);
                    mf_contents[1] = sig_json;
                    psig = try self.allocator.dupe(u8, "mf-manifest.json.integrity.json.sig");
                    mf_paths[2] = psig;
                }
                merged[slot] = .{ .path = pm, .contents = m };
                merged[slot + 1] = .{ .path = ps, .contents = sidecar };
                if (sig_json) |s| {
                    merged[slot + 2] = .{ .path = psig.?, .contents = s };
                    sig_json = null; // 소유권 이전
                    psig = null;
                }
            }
            // Additional artifacts must never overwrite executable parent outputs.
            var executable_paths: std.StringHashMapUnmanaged(void) = .empty;
            defer executable_paths.deinit(self.allocator);
            if (outputs) |chunks| {
                for (chunks) |chunk| try executable_paths.put(self.allocator, chunk.path, {});
            } else {
                try executable_paths.put(self.allocator, std.fs.path.basename(self.options.output_filename), {});
            }
            for (merged) |file| {
                if (executable_paths.contains(file.path)) return error.OutputPathCollision;
            }
            // The index borrows paths until all validation and allocation succeeds.
            var first_by_path: std.StringHashMapUnmanaged(usize) = .empty;
            defer first_by_path.deinit(self.allocator);
            for (merged, 0..) |file, i| {
                const slot = try first_by_path.getOrPut(self.allocator, file.path);
                if (slot.found_existing) {
                    if (!std.mem.eql(u8, merged[slot.value_ptr.*].contents, file.contents))
                        return error.OutputPathCollision;
                } else slot.value_ptr.* = i;
            }
            const compact = try self.allocator.alloc(OutputFile, first_by_path.count());
            var unique: usize = 0;
            for (merged, 0..) |file, i| {
                if (first_by_path.get(file.path).? != i) {
                    self.allocator.free(file.path);
                    self.allocator.free(file.contents);
                } else {
                    compact[unique] = file;
                    unique += 1;
                }
            }
            self.allocator.free(merged);
            if (asset_outputs) |files| self.allocator.free(files);
            graph_assets_owned = false;
            worker_files_owned = false;
            css_files_owned = false;
            emit_files_owned = false;
            mf_manifest = null;
            std.debug.assert(unique == compact.len);
            break :blk compact;
        } else asset_outputs;

        // --mangle-report (#1760): 번들 크기 집계 후 JSON 파일 기록.
        if (mangle_report_enabled) {
            var total_bytes: usize = output.len;
            if (outputs) |outs| {
                total_bytes = 0;
                for (outs) |o| total_bytes += o.contents.len;
            }
            mangle_collector.bundle_size_bytes = total_bytes;

            if (self.options.mangle_report_path) |path| write_blk: {
                const file = std.Io.Dir.cwd().createFile(io, path, .{}) catch |err| {
                    std.log.warn("--mangle-report: cannot create '{s}': {s}", .{ path, @errorName(err) });
                    break :write_blk;
                };
                defer file.close(io);
                // 0.16: deprecatedWriter 제거 → File.writer(io, buffer) + flush.
                var report_buf: [4096]u8 = undefined;
                var report_fw = file.writer(io, &report_buf);
                if (mangle_collector.writeJson(&report_fw.interface)) {
                    report_fw.interface.flush() catch |err| {
                        std.log.warn("--mangle-report: flush failed ({s}): {s}", .{ path, @errorName(err) });
                    };
                } else |err| {
                    std.log.warn("--mangle-report: write failed ({s}): {s}", .{ path, @errorName(err) });
                }
            }
        }

        // 증분 빌드: graph.deinit() 전에 모듈을 store로 이전.
        // putModule이 parse_arena 소유권을 store로 가져가므로
        // graph.deinit()에서 이중 해제가 발생하지 않는다.
        //
        // **Phase B (preserve_topology)**: transferModulesToStore 비활성. 보존 모드에선 graph 가
        // 빌드 사이 parse_arena 를 단독 소유(다음 빌드 buildIncrementalPreserved 가 보존된 arena 를
        // 그대로 재사용)한다. 여기서 store 로 양도하면 graph(external_graph 라 deinit 안 됨)와 store 가
        // 같은 parse_arena 를 동시에 참조 → store.deinit + 다음 빌드 graph 의 reuse 사이에서
        // double-free/UAF. 보존 모드에선 store 를 채우지 않아 buildIncrementalPreserved 의 cache-hit
        // 경로(있다면 fallback 의 buildIncremental)도 전량 cache-miss = full parse 로 정합을 맞춘다.
        if (self.options.module_store) |store| {
            if (!self.options.preserve_topology) {
                graph.transferModulesToStore(io, store);
            }
        }

        var first_err: ?*const types.BundlerDiagnostic = null;
        if (linker) |*l| {
            if (l.fatal_diagnostics.items.len > 0) first_err = &l.fatal_diagnostics.items[0];
        }
        if (first_err == null) {
            for (graph.diagnostics.items) |*d| {
                if (d.severity == .@"error") {
                    first_err = d;
                    break;
                }
            }
        }
        lifecycle_runner.runBuildEnd(first_err);
        lifecycle_runner.runCloseBundle();

        // #3318 P1-6: host(mf.remotes) — 단일파일 출력에 init prelude +
        // 원격 동적 import→loadRemote 재작성. split 경로(output="" — host
        // 가 동시에 remote 인 niche)는 후속(follow-up). 게이트 = wrapContainer
        // 와 동일 관례(markBoundary).
        if (self.options.mf) |*mf| {
            if (mf.remotes.len > 0 and output.len > 0) {
                // P3-1/P3-2 (#3436/#3437): emit 전 host 계약 빌드타임
                // 검증 — expose 부재·shared singleton 불일치는 fail-fast
                // (S6, 런타임 깨짐 아님), shared 버전 비호환은 경고.
                // resolve 불가 remote 는 skip(정밀 fail-fast).
                const fe = @import("federation_emit.zig");
                const cwd: ?[]const u8 = if (self.options.project_root.len > 0) self.options.project_root else null;
                try fe.verifyHostContract(io, self.allocator, output, mf, cwd, mf_static_remotes.keys());
                const host_out = try fe.emitHostInit(self.allocator, output, mf, mf_static_remotes.keys());
                self.allocator.free(output);
                output = host_out;
            }
        }

        // RN asset metadata 를 graph → BundleResult 로 deep-copy. 항목 strings 는 이제
        // module.parse_arena 소유(graph list 는 borrow)라 graph.deinit(arena destroy) 후
        // dangling — self.allocator 로 dupe 해 BundleResult 수명과 분리한다. MF host 분기
        // *뒤*에 둬, 그 분기가 error 로 빠질 때 duped metadata 가 새지 않게 한다(이 dupe 이후
        // return 까지 추가 try 가 없어 blk-scope errdefer 로 충분).
        const rn_asset_metadata_out: ?[]RnAssetMetadata = blk: {
            const items = graph.rn_asset_metadata.items;
            if (items.len == 0) break :blk null;
            const out = try self.allocator.alloc(RnAssetMetadata, items.len);
            var filled: usize = 0;
            errdefer {
                for (out[0..filled]) |m| graph_assets.freeRnAssetMetadata(self.allocator, m);
                self.allocator.free(out);
            }
            for (items, 0..) |meta, i| {
                out[i] = try graph_assets.dupeRnAssetMetadata(self.allocator, meta);
                filled = i + 1;
            }
            break :blk out;
        };

        return .{
            .output = output,
            .module_delta = module_delta,
            .sourcemap = dev_sourcemap,
            .sourcemap_builder = dev_sourcemap_builder,
            .outputs = outputs,
            .outputs_by_format = outputs_by_format,
            .diagnostics = diagnostics,
            .module_paths = module_paths,
            .lazy_seed_paths = lazy_seed_paths,
            .module_dev_codes = module_dev_codes,
            .asset_outputs = final_asset_outputs,
            .rn_asset_metadata = rn_asset_metadata_out,
            .metafile_json = metafile_json,
            .timings = .{
                .graph_ns = t_graph,
                .link_ns = t_link,
                .shake_ns = t_shake,
                .emit_ns = t_emit,
            },
            .reparsed_modules = reparsed_count,
            .reparsed_paths = reparsed_paths_out,
            .rename_snapshot = rename_snapshot_out,
            .rename_snapshot_invalidated = rename_snapshot_invalidated,
        };
    }
};

/// metafile JSON을 생성한다 (esbuild 호환 형식).
/// inputs: 각 모듈의 경로, 바이트 수, import 목록
/// outputs: 출력 파일의 경로, 바이트 수, 포함된 입력 모듈
fn generateMetafileJson(
    allocator: std.mem.Allocator,
    graph: *const @import("graph.zig").ModuleGraph,
    single_output: []const u8,
    multi_outputs: ?[]const OutputFile,
    mf: ?*const MfBundleConfig,
    mf_signed: bool,
) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    try buf.appendSlice(allocator, "{\n  \"inputs\": {");

    // inputs
    var first_input = true;
    var mod_it = graph.modulesIterator();
    while (mod_it.next()) |m| {
        if (m.path.len == 0) continue;
        if (!first_input) try buf.appendSlice(allocator, ",");
        first_input = false;
        try buf.appendSlice(allocator, "\n    ");
        try appendJsonString(&buf, allocator, m.path);
        try buf.appendSlice(allocator, ": { \"bytes\": ");
        try appendInt(&buf, allocator, m.source.len);
        // imports
        try buf.appendSlice(allocator, ", \"imports\": [");
        var first_imp = true;
        for (m.import_records) |rec| {
            if (rec.is_external) continue;
            if (rec.resolved.isNone()) continue;
            const dep = graph.getModule(rec.resolved) orelse continue;
            if (!first_imp) try buf.appendSlice(allocator, ", ");
            first_imp = false;
            try buf.appendSlice(allocator, "{ \"path\": ");
            try appendJsonString(&buf, allocator, dep.path);
            try buf.appendSlice(allocator, ", \"kind\": ");
            try appendJsonString(&buf, allocator, @tagName(rec.kind));
            try buf.appendSlice(allocator, " }");
        }
        try buf.appendSlice(allocator, "] }");
    }

    try buf.appendSlice(allocator, "\n  },\n  \"outputs\": {");

    // outputs
    if (multi_outputs) |outs| {
        var first_out = true;
        for (outs) |o| {
            if (!first_out) try buf.appendSlice(allocator, ",");
            first_out = false;
            try buf.appendSlice(allocator, "\n    ");
            try appendJsonString(&buf, allocator, o.path);
            try buf.appendSlice(allocator, ": { \"bytes\": ");
            try appendInt(&buf, allocator, o.contents.len);
            if (o.public_entry_facade) |facade| {
                try buf.appendSlice(allocator, ", \"entryPoint\": ");
                try appendJsonString(&buf, allocator, facade.source_path);
                try buf.appendSlice(allocator, ", \"imports\": [");
                for (o.imports, 0..) |path, index| {
                    if (index != 0) try buf.appendSlice(allocator, ", ");
                    try buf.appendSlice(allocator, "{\"path\":");
                    try appendJsonString(&buf, allocator, path);
                    try buf.appendSlice(allocator, ",\"kind\":\"require-call\"}");
                }
                try buf.appendSlice(allocator, "]");
            }
            try buf.appendSlice(allocator, " }");
        }
    } else if (single_output.len > 0) {
        try buf.appendSlice(allocator, "\n    \"bundle.js\": { \"bytes\": ");
        try appendInt(&buf, allocator, single_output.len);
        try buf.appendSlice(allocator, " }");
    }

    try buf.appendSlice(allocator, "\n  }");
    // P2-4 (#3424): MF 산출 표식 — additive 최상위 `zntcMf` 키(esbuild
    // 메타파일 스키마는 {inputs,outputs}; 알 수 없는 키는 분석기가 무시 →
    // 호환 불변). exposes>0(=remote-producer, manifest/integrity/sig 산출
    // 시점)일 때만. 산출 파일명은 결정적 상수(P1-5/P2-2/P2-3) — 청크별
    // 매핑은 mf-manifest.json 본문이라 metafile 은 포인터/마커만(중복 회피).
    if (mf) |m| {
        if (m.exposes.len > 0) {
            try buf.appendSlice(allocator, ",\n  \"zntcMf\": { \"name\": ");
            // P1-0 validateMf 가 exposes>0 ⟹ name 강제 → orelse 는 도달
            // 불가 방어(wrapContainer 게이트와 동치).
            try appendJsonString(&buf, allocator, m.name orelse "");
            try buf.appendSlice(allocator, ", \"manifest\": \"mf-manifest.json\", \"integrity\": \"mf-manifest.json.integrity.json\", \"signature\": ");
            if (mf_signed)
                try buf.appendSlice(allocator, "\"mf-manifest.json.integrity.json.sig\"")
            else
                try buf.appendSlice(allocator, "null");
            try buf.appendSlice(allocator, ", \"exposes\": [");
            for (m.exposes, 0..) |kv, i| {
                if (i > 0) try buf.appendSlice(allocator, ", ");
                try appendJsonString(&buf, allocator, kv.key);
            }
            try buf.appendSlice(allocator, "], \"shared\": [");
            for (m.shared, 0..) |se, i| {
                if (i > 0) try buf.appendSlice(allocator, ", ");
                try appendJsonString(&buf, allocator, se.name);
            }
            try buf.appendSlice(allocator, "], \"remotes\": [");
            for (m.remotes, 0..) |kv, i| {
                if (i > 0) try buf.appendSlice(allocator, ", ");
                try appendJsonString(&buf, allocator, kv.key);
            }
            try buf.appendSlice(allocator, "] }");
        }
    }
    try buf.appendSlice(allocator, "\n}\n");
    return buf.toOwnedSlice(allocator);
}

// JSON 문자열 리터럴 단일 소스(metafile + mf-manifest 공유). emitter.zig
// 가 정본 — 양쪽이 import 하는 중립 모듈(circular import 회피, types.zig
// 패턴과 동일 규율).
const appendJsonString = emitter.appendJsonString;

fn appendInt(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, val: usize) !void {
    var tmp: [20]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d}", .{val}) catch unreachable;
    try buf.appendSlice(allocator, s);
}

test "unsupported loop publication returns typed errors before bundle results" {
    const helpers = @import("test_helpers.zig");
    const cases = .{
        .{ "for(let index=0;index<2;index++){eval('index=9')}", error.LoopDynamicScope, true },
        .{ "class Parent{};class Child extends eval('Parent'){}", error.ClassHeritageEval, true },
        .{ "function* run(){for(var i=0;i<2;i++){class Cell{}yield 0;use(()=>Cell)}}run();", error.GeneratorNativeLexicalResume, false },
        .{ "function* run(){for(let i=0;i<2;i++){use(()=>i);for(let i=4;i<6;i++){yield 0;use(()=>i)}}}run();", error.GeneratorNativeLexicalNesting, false },
    };
    inline for (cases) |case| {
        inline for (.{ false, true }) |worker| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const entry_name = if (worker) "entry.mjs" else "entry.cjs";
            try helpers.writeFile(tmp.dir, entry_name, if (worker)
                "new Worker(new URL('./good-worker.cjs', import.meta.url));new Worker(new URL('./worker.cjs', import.meta.url));"
            else
                case[0]);
            if (worker) {
                try helpers.writeFile(tmp.dir, "good-worker.cjs", "console.log('completed worker output');");
                try helpers.writeFile(tmp.dir, "worker.cjs", case[0]);
            }
            const entry = try helpers.absPath(&tmp, entry_name);
            defer std.testing.allocator.free(entry);
            var unsupported = compat.fromESTarget(if (case[2]) .es5 else .es2015);
            unsupported.generator = true;
            const options: BundleOptions = .{
                .entry_points = &.{entry},
                .format = .cjs,
                .unsupported = unsupported,
            };
            var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
            defer cache.deinit();
            var graph = ModuleGraph.init(std.testing.allocator, &cache);
            defer graph.deinit();
            var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
            defer bundler.deinit();
            // No BundleResult (including an empty or partially emitted output) may
            // escape to a caller's write:true filesystem publication path.
            if (bundler.bundle(std.testing.io)) |result| {
                defer result.deinit(std.testing.allocator);
                std.debug.print("unexpected loop publication case={s} worker={} entry={s} output_bytes={d}\n", .{ @errorName(case[1]), worker, entry_name, result.output.len });
                if (result.diagnostics) |diagnostics| for (diagnostics) |diagnostic| {
                    std.debug.print("  code={s} message={s} file={s}\n", .{ @tagName(diagnostic.code), diagnostic.message, diagnostic.file_path });
                };
                return error.TestExpectedError;
            } else |err| {
                try std.testing.expectEqual(case[1], err);
            }
            if (worker) {
                // bundle consumes this exact ordered ledger: the first worker
                // output is already owned when the second worker aborts. The
                // testing allocator checks the abort-path output cleanup.
                const expected_paths = [_][]const u8{ "good-worker.cjs", "worker.cjs" };
                var unique_paths: std.StringHashMapUnmanaged(void) = .empty;
                defer unique_paths.deinit(std.testing.allocator);
                for (graph.worker_entries.items) |worker_entry| {
                    const source = graph.getModule(worker_entry.source_module) orelse return error.MissingWorkerSource;
                    try std.testing.expect(worker_entry.record_index < source.import_records.len);
                    const record = source.import_records[worker_entry.record_index];
                    try std.testing.expectEqual(types.ImportKind.worker, record.kind);
                    try std.testing.expectEqualStrings(std.fs.path.basename(worker_entry.resolved_path), std.fs.path.basename(record.specifier));
                    if (unique_paths.contains(worker_entry.resolved_path)) continue;
                    // Discovery/prepass may replay the same edge. The build
                    // loop deduplicates exact resolved paths in first-seen order.
                    try std.testing.expect(unique_paths.count() < expected_paths.len);
                    try std.testing.expectEqualStrings(expected_paths[unique_paths.count()], std.fs.path.basename(worker_entry.resolved_path));
                    try unique_paths.put(std.testing.allocator, worker_entry.resolved_path, {});
                }
                try std.testing.expectEqual(@as(usize, 2), unique_paths.count());
            }
        }
    }
}

test "fatal worker parser publication preserves isolated source diagnostics and skips invalid output" {
    const helpers = @import("test_helpers.zig");
    const bad_source = "// isolated worker source\nconst broken = ;\n";
    inline for (.{ false, true }) |dependency| {
        inline for (.{ false, true }) |module_worker| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const source = try std.fmt.allocPrint(std.testing.allocator, "new Worker(new URL('./good.mjs',import.meta.url));new Worker(new URL('./bad.mjs',import.meta.url){s});new Worker(new URL('./bad.mjs',import.meta.url){s});", .{ if (module_worker) ",{type:'module'}" else "", if (module_worker) ",{type:'module'}" else "" });
            defer std.testing.allocator.free(source);
            try helpers.writeFile(tmp.dir, "entry.mjs", source);
            try helpers.writeFile(tmp.dir, "good.mjs", "console.log(42);");
            try helpers.writeFile(tmp.dir, "bad.mjs", if (dependency) "import './broken.mjs';console.log(43);" else bad_source);
            if (dependency) try helpers.writeFile(tmp.dir, "broken.mjs", bad_source);
            const entry = try helpers.absPath(&tmp, "entry.mjs");
            defer std.testing.allocator.free(entry);
            var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm });
            defer bundler.deinit();
            const result = try bundler.bundle(std.testing.io);
            defer result.deinit(std.testing.allocator);
            try std.testing.expect(result.hasErrors());
            var parser_count: usize = 0;
            const diagnostics = result.diagnostics orelse return error.MissingWorkerParserDiagnostic;
            const offsets = try @import("../lexer/scanner.zig").Scanner.computeLineOffsets(std.testing.allocator, bad_source);
            defer std.testing.allocator.free(offsets);
            const info: @import("../rich_diagnostic.zig").SourceInfo = .{ .source = bad_source, .line_offsets = offsets };
            for (diagnostics, 0..) |diagnostic, index| {
                if (diagnostic.code != .parse_error) continue;
                parser_count += 1;
                try std.testing.expectEqualStrings(if (dependency) "broken.mjs" else "bad.mjs", std.fs.path.basename(diagnostic.file_path));
                try std.testing.expect(diagnostic.message.len > 0);
                const span = diagnostic.span orelse return error.MissingWorkerParserSpan;
                try std.testing.expect(diagnosticSpanBelongsToSource(span, bad_source.len));
                const location = info.getLineColumn(span.start);
                try std.testing.expectEqual(@as(?u32, location.line + 1), diagnostic.line);
                try std.testing.expectEqual(@as(?u32, location.column), diagnostic.column);
                for (diagnostics[0..index]) |previous| {
                    try std.testing.expect(!(previous.code == diagnostic.code and
                        std.meta.eql(previous.span, diagnostic.span) and
                        std.mem.eql(u8, previous.message, diagnostic.message) and
                        std.mem.eql(u8, previous.file_path, diagnostic.file_path)));
                }
            }
            try std.testing.expect(parser_count > 0);
            const outputs = result.asset_outputs orelse return error.MissingGoodWorkerOutput;
            try std.testing.expectEqual(@as(usize, 1), outputs.len);
            try std.testing.expect(std.mem.startsWith(u8, outputs[0].path, "good-"));
            try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "42") != null);
        }
    }
}

test "worker parser diagnostics match ordinary source policy" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |recoverable| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url));");
        try helpers.writeFile(tmp.dir, "worker.mjs", if (recoverable) "function run(value=1){'use strict';return value;}console.log(42);" else "console.log(42);");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        const worker_entry = try helpers.absPath(&tmp, "worker.mjs");
        defer std.testing.allocator.free(worker_entry);
        var ordinary = Bundler.init(std.testing.allocator, .{ .entry_points = &.{worker_entry}, .format = .esm });
        defer ordinary.deinit();
        const ordinary_result = try ordinary.bundle(std.testing.io);
        defer ordinary_result.deinit(std.testing.allocator);
        try std.testing.expectEqual(recoverable, ordinary_result.hasErrors());
        try std.testing.expectEqual(ordinary_result.hasErrors(), result.hasErrors());
        const parsed = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "--check", worker_entry } });
        defer std.testing.allocator.free(parsed.stdout);
        defer std.testing.allocator.free(parsed.stderr);
        try std.testing.expect(parsed.term == .exited);
        try std.testing.expectEqual(!recoverable, parsed.term.exited == 0);
        if (recoverable) {
            try std.testing.expect(result.asset_outputs == null);
            const diagnostics = result.diagnostics orelse return error.MissingWorkerParserDiagnostic;
            try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
            try std.testing.expectEqual(BundlerDiagnostic.ErrorCode.parse_error, diagnostics[0].code);
            try std.testing.expect(std.mem.endsWith(u8, diagnostics[0].file_path, "worker.mjs"));
            continue;
        }
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "42") != null);
    }
}

test "worker parser captured locations reject mismatched spans and out of bounds metadata" {
    var cache = ResolveCache.init(std.testing.allocator, .{});
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    const location: BundlerDiagnostic.CapturedLocation = .{ .span = .{ .start = 2, .end = 3 }, .source_length = 9, .line = 2, .column = 1 };
    for (0..4) |poison| {
        var diagnostic: BundlerDiagnostic = .{ .code = .parse_error, .severity = .@"error", .message = "bad", .file_path = "/isolated/worker.mjs", .span = location.span, .step = .parse, .captured_location = location };
        switch (poison) {
            1 => diagnostic.captured_location.?.span.start = 1,
            2 => diagnostic.captured_location.?.source_length = 1,
            3 => diagnostic.captured_location.?.line = 0,
            else => {},
        }
        var destination: [1]BundleResult.OwnedDiagnostic = undefined;
        var filled: usize = 0;
        try copyDiagnostics(std.testing.allocator, &destination, &.{diagnostic}, &filled, &graph);
        defer std.testing.allocator.free(destination[0].message);
        defer std.testing.allocator.free(destination[0].file_path);
        try std.testing.expectEqual(@as(usize, 1), filled);
        if (poison == 0) {
            try std.testing.expectEqualDeep(@as(?@import("../lexer/token.zig").Span, location.span), destination[0].span);
            try std.testing.expectEqual(@as(?u32, 2), destination[0].line);
            try std.testing.expectEqual(@as(?u32, 1), destination[0].column);
        } else {
            try std.testing.expect(destination[0].span == null);
            try std.testing.expect(destination[0].line == null);
            try std.testing.expect(destination[0].column == null);
        }
    }
}

fn checkWorkerParserDiagnosticFinalCopy(allocator: std.mem.Allocator) !void {
    var cache = ResolveCache.init(allocator, .{});
    defer cache.deinit();
    var graph = ModuleGraph.init(allocator, &cache);
    defer graph.deinit();
    const message = [_]u8{ 'b', 'a', 'd' };
    const file_path = [_]u8{ 'w', '.', 'j', 's' };
    const suggestion = [_]u8{ 'f', 'i', 'x' };
    const location: BundlerDiagnostic.CapturedLocation = .{ .span = .{ .start = 3, .end = 4 }, .source_length = 9, .line = 2, .column = 1 };
    const diagnostic: BundlerDiagnostic = .{
        .code = .parse_error,
        .severity = .@"error",
        .message = &message,
        .file_path = &file_path,
        .suggestion = &suggestion,
        .span = location.span,
        .step = .parse,
        .captured_location = location,
    };
    const sources = [_]BundlerDiagnostic{ diagnostic, diagnostic };
    var destination: [2]BundleResult.OwnedDiagnostic = undefined;
    var filled: usize = 0;
    // Exactly the BundleResult caller's prefix ownership on success or OOM.
    defer for (destination[0..filled]) |owned| {
        allocator.free(owned.message);
        allocator.free(owned.file_path);
        if (owned.suggestion) |text| allocator.free(text);
    };
    copyDiagnostics(allocator, &destination, &sources, &filled, &graph) catch |err| {
        try std.testing.expect(filled < sources.len);
        try std.testing.expectEqualStrings("bad", &message);
        try std.testing.expectEqualStrings("w.js", &file_path);
        try std.testing.expectEqualStrings("fix", &suggestion);
        try std.testing.expectEqualDeep(@as(?BundlerDiagnostic.CapturedLocation, location), sources[0].captured_location);
        return err;
    };
    try std.testing.expectEqual(@as(usize, 2), filled);
    for (destination) |owned| {
        try std.testing.expect(owned.message.ptr != message[0..].ptr);
        try std.testing.expect(owned.file_path.ptr != file_path[0..].ptr);
        try std.testing.expect(owned.suggestion.?.ptr != suggestion[0..].ptr);
        try std.testing.expectEqualStrings("bad", owned.message);
        try std.testing.expectEqualStrings("w.js", owned.file_path);
        try std.testing.expectEqualStrings("fix", owned.suggestion.?);
        try std.testing.expectEqualDeep(@as(?@import("../lexer/token.zig").Span, location.span), owned.span);
        try std.testing.expectEqual(@as(?u32, location.line), owned.line);
        try std.testing.expectEqual(@as(?u32, location.column), owned.column);
    }
    try std.testing.expect(destination[0].message.ptr != destination[1].message.ptr);
    try std.testing.expectEqualStrings("bad", &message);
    try std.testing.expectEqualStrings("w.js", &file_path);
    try std.testing.expectEqualStrings("fix", &suggestion);
    try std.testing.expectEqualDeep(@as(?BundlerDiagnostic.CapturedLocation, location), sources[1].captured_location);
}

test "worker parser diagnostic final copy releases every partial allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkWorkerParserDiagnosticFinalCopy, .{});
}

// Both entry and worker graphs need resolved imports before legacy lowering
// and the resulting helper bindings before final naming. The caller owns the
// linker so a worker can forward diagnostics even when lowering fails.
fn linkAndLowerLegacy(linker: *Linker) !void {
    try linker.link();
    _ = try @import("graph/legacy_lexical_reads.zig").lower(linker.graph, linker);
    _ = try @import("graph/legacy_default_names.zig").lower(linker.graph);
}

// Release a failed main-graph linker before ownership can transfer to Bundle.
fn linkAndLowerLegacyOwned(input: Linker) !Linker {
    var linker = input;
    errdefer linker.deinit();
    try linkAndLowerLegacy(&linker);
    return linker;
}

test "legacy lexical TDZ module identity rejects ten crossed receipts and cleans a failed linker transfer" {
    const helpers = @import("test_helpers.zig");
    const Identity = @import("graph/legacy_module_identity.zig");
    const Capture = Identity.Capture;
    const Graph = ModuleGraph;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "import{value}from'./dep.mjs';console.log(value);");
    try helpers.writeFile(tmp.dir, "dep.mjs", "export const meta=import.meta;export let value=42;");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    const dep = try helpers.absPath(&tmp, "dep.mjs");
    defer std.testing.allocator.free(dep);
    const options: BundleOptions = .{ .entry_points = &.{entry}, .platform = .node, .format = .esm, .preserve_modules = true, .unsupported = @import("../transformer/compat.zig").fromESTarget(.es5) };
    var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
    defer cache.deinit();
    var graph = Graph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
    defer bundler.deinit();
    graph.preserve_modules = true;
    graph.transform_options_base = bundler.buildTransformOptionsBase(.esm);
    try graph.build(std.testing.io, &.{entry});
    var initial = try linkAndLowerLegacyOwned(Linker.initWithGlobalIdentifiers(std.testing.allocator, &graph, .esm, &.{}));
    defer initial.deinit();
    const module = graph.moduleAtMut(graph.path_to_module.get(dep).?).?;
    const foreign = graph.getModule(graph.path_to_module.get(entry).?).?;
    try Identity.validate(module);
    const original = module.legacy_module_identity.?;
    const altered = try module.parse_arena.?.allocator().dupe(Capture, original.captures.items);
    for (0..10) |attack| {
        var changed = original;
        @memcpy(altered, original.captures.items);
        changed.captures = .fromOwnedSlice(altered);
        switch (attack) {
            0 => changed.owner = .unassigned,
            1 => changed.module = foreign,
            2 => changed.symbol = .none,
            3 => changed.binding = original.declaration,
            4 => changed.declaration = original.prefix,
            5 => changed.prefix = original.declaration,
            6 => changed.scope = .none,
            7 => changed.captures.items[0].meta = .none,
            8 => changed.captures.items[0].read = .none,
            9 => changed.captures.items[0].write = original.binding,
            else => unreachable,
        }
        module.legacy_module_identity = changed;
        try std.testing.expectError(error.InvalidLexicalModuleIdentity, Identity.validate(module));
        module.legacy_module_identity = original;
        try Identity.validate(module);
    }
    // Keep the installed graph: a second Bundler build intentionally replaces
    // Source state, so it cannot serve as a receipt-poisoned abort fixture.
    // Execute the same populated Linker -> production lower transfer boundary
    // as Bundle's pre-optional ownership block, with no graph reconstruction.
    var broken = original;
    broken.owner = .unassigned;
    module.legacy_module_identity = broken;
    try std.testing.expectError(error.InvalidLexicalModuleIdentity, linkAndLowerLegacyOwned(Linker.initWithGlobalIdentifiers(std.testing.allocator, &graph, .esm, &.{})));
    module.legacy_module_identity = original;
    try Identity.validate(module);
    var restored = try linkAndLowerLegacyOwned(Linker.initWithGlobalIdentifiers(std.testing.allocator, &graph, .esm, &.{}));
    defer restored.deinit();
}

test "worker uses actual parent resolver extension priority" {
    const helpers = @import("test_helpers.zig");
    const cases = .{
        .{ @as([]const []const u8, &.{ ".js", ".ts" }), "selected-js" },
        .{ @as([]const []const u8, &.{ ".ts", ".js" }), "selected-ts" },
        .{ @as([]const []const u8, &.{}), "selected-ts" },
        .{ @as([]const []const u8, &.{".js"}), "selected-js" },
        .{ @as([]const []const u8, &.{ ".native.js", ".js" }), "selected-native" },
    };
    inline for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import {value} from './select';self.postMessage(value);");
        try helpers.writeFile(tmp.dir, "select.js", "export const value='selected-js';");
        try helpers.writeFile(tmp.dir, "select.ts", "export const value='selected-ts';");
        try helpers.writeFile(tmp.dir, "select.native.js", "export const value='selected-native';");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        // Deliberately differ from BundleOptions: the injected live cache owns
        // resolution, not a reconstructed copy of the options.
        const options: BundleOptions = .{ .entry_points = &.{entry}, .format = .esm, .resolve_extensions = &.{".ts"} };
        var cache = ResolveCache.init(std.testing.allocator, .{ .resolve_extensions = case[0] });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, case[1]) != null);
    }
}

test "worker includes inject side effect root in its own graph" {
    const helpers = @import("test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
    try helpers.writeFile(tmp.dir, "worker.mjs", "self.postMessage(globalThis.injectToken);");
    try helpers.writeFile(tmp.dir, "inject.mjs", "globalThis.injectToken=41;globalThis.injectCount=(globalThis.injectCount||0)+1;");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    const inject = try helpers.absPath(&tmp, "inject.mjs");
    defer std.testing.allocator.free(inject);
    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .inject = &.{inject} });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "injectCount") != null);
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "injectCount") != null);
}

test "worker subbuild follows retained parent import records" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |live| {
        inline for (.{ false, true }) |shake| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try helpers.writeFile(tmp.dir, "entry.mjs", if (live) "import {keep,unused} from './dep.mjs';console.log(keep);unused();" else "import {keep} from './dep.mjs';console.log(keep);");
            try helpers.writeFile(tmp.dir, "dep.mjs", "export const keep=42;export function unused(){return new Worker(new URL('./broken-worker.mjs',import.meta.url),{type:'module'});}");
            try helpers.writeFile(tmp.dir, "broken-worker.mjs", "const broken=;\n");
            const entry = try helpers.absPath(&tmp, "entry.mjs");
            defer std.testing.allocator.free(entry);
            var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .tree_shaking = shake });
            defer bundler.deinit();
            const result = try bundler.bundle(std.testing.io);
            defer result.deinit(std.testing.allocator);
            try std.testing.expectEqual(live or !shake, result.hasErrors());
            if (!live and shake) {
                try std.testing.expect(result.asset_outputs == null or result.asset_outputs.?.len == 0);
                try std.testing.expect(std.mem.indexOf(u8, result.output, "42") != null);
            }
        }
    }
}

test "dead classic worker does not downgrade live module worker" {
    const helpers = @import("test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "import {keep} from './dep.mjs';console.log(keep);new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
    try helpers.writeFile(tmp.dir, "dep.mjs", "export const keep=42;export function unused(){return new Worker(new URL('./worker.mjs',import.meta.url));}");
    try helpers.writeFile(tmp.dir, "worker.mjs", "export const marker=42;self.postMessage(marker);");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "export") != null);
}

test "worker node paths retain actual parent block list veto" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |blocked| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import {value} from 'worker-parity-pkg';self.postMessage(value);");
        try helpers.writeFile(tmp.dir, "custom_modules/worker-parity-pkg/package.json", "{\"name\":\"worker-parity-pkg\",\"main\":\"index.js\"}");
        try helpers.writeFile(tmp.dir, "custom_modules/worker-parity-pkg/index.js", "export const value='custom-package-marker';");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const node_path = try helpers.absPath(&tmp, "custom_modules");
        defer std.testing.allocator.free(node_path);
        // The injected parent cache, not these deliberately empty options,
        // owns both fallback search and the final canonical-path veto.
        const options: BundleOptions = .{ .entry_points = &.{entry}, .format = .esm };
        var cache = ResolveCache.init(std.testing.allocator, .{ .node_paths = &.{node_path}, .block_list = if (blocked) &.{"worker-parity-pkg"} else &.{} });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        if (blocked) {
            try std.testing.expect(result.hasErrors());
            try std.testing.expect(result.asset_outputs == null);
            const diagnostics = result.diagnostics orelse return error.MissingWorkerResolveDiagnostic;
            try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
            try std.testing.expectEqual(BundlerDiagnostic.ErrorCode.unresolved_import, diagnostics[0].code);
            try std.testing.expectEqualStrings("worker-parity-pkg", diagnostics[0].suggestion.?);
            try std.testing.expect(std.mem.endsWith(u8, diagnostics[0].file_path, "worker.mjs"));
            continue;
        }
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expectEqual(!blocked, std.mem.indexOf(u8, outputs[0].contents, "custom-package-marker") != null);
    }
}

test "worker registers explicit run before main roots" {
    const helpers = @import("test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
    try helpers.writeFile(tmp.dir, "worker.mjs", "self.postMessage(globalThis.beforeToken);");
    try helpers.writeFile(tmp.dir, "before.mjs", "globalThis.beforeToken=41;globalThis.beforeCount=(globalThis.beforeCount||0)+1;");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    const before = try helpers.absPath(&tmp, "before.mjs");
    defer std.testing.allocator.free(before);
    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .run_before_main = &.{before} });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "beforeCount") != null);
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "beforeCount") != null);
}

test "worker emits explicit inline polyfill files" {
    const helpers = @import("test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
    try helpers.writeFile(tmp.dir, "worker.mjs", "self.postMessage(globalThis.inlineToken);");
    try helpers.writeFile(tmp.dir, "polyfill.js", "globalThis.inlineToken=41;globalThis.inlineCount=(globalThis.inlineCount||0)+1;");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    const polyfill = try helpers.absPath(&tmp, "polyfill.js");
    defer std.testing.allocator.free(polyfill);
    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .polyfills = &.{polyfill} });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "inlineCount") != null);
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "inlineCount") != null);
}

test "worker runtime polyfill plan selects its own usage roots" {
    const helpers = @import("test_helpers.zig");
    const cases = .{
        .{ false, true, runtime_polyfills.Mode.usage, false, false, true },
        .{ true, false, runtime_polyfills.Mode.usage, false, false, false },
        .{ false, false, runtime_polyfills.Mode.usage, false, false, false },
        .{ false, false, runtime_polyfills.Mode.entry, false, false, true },
        .{ false, false, runtime_polyfills.Mode.usage, true, false, true },
        .{ false, true, runtime_polyfills.Mode.usage, false, true, false },
    };
    inline for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", if (case[0]) "console.log(Array.from([1]));new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});" else "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", if (case[1]) "self.postMessage(Array.from([42]));" else "self.postMessage(42);");
        try helpers.writeFile(tmp.dir, "probe.mjs", "globalThis.runtimeProbe=(globalThis.runtimeProbe||0)+1;");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const probe = try helpers.absPath(&tmp, "probe.mjs");
        defer std.testing.allocator.free(probe);
        var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .runtime_polyfills = .{
            .mode = case[2],
            .candidates = &.{.{ .feature = "array_from", .module = "probe", .path = probe }},
            .entry_modules = &.{.{ .module = "probe", .path = probe }},
            .include = if (case[3]) &.{.{ .module = "probe", .path = probe }} else &.{},
            .exclude = if (case[4]) &.{"probe"} else &.{},
        } });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expectEqual(case[5], std.mem.indexOf(u8, outputs[0].contents, "runtimeProbe") != null);
    }
}

test "worker dynamic imports use its single output layout" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |inline_parent| {
        inline for (.{ @as(u8, 0), 1, 2 }) |layout| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
            try helpers.writeFile(tmp.dir, "worker.mjs", "globalThis.workerRuns=0;Promise.all([import('./lazy.mjs'),import('./lazy.mjs')]).then(([a,b])=>self.postMessage([a.value,a===b,globalThis.workerRuns]));");
            try helpers.writeFile(tmp.dir, "lazy.mjs", "globalThis.workerRuns++;export const value=42;");
            const entry = try helpers.absPath(&tmp, "entry.mjs");
            defer std.testing.allocator.free(entry);
            var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .inline_dynamic_imports = inline_parent, .code_splitting = layout == 1, .preserve_modules = layout == 2 });
            defer bundler.deinit();
            const result = try bundler.bundle(std.testing.io);
            defer result.deinit(std.testing.allocator);
            try std.testing.expect(!result.hasErrors());
            const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
            try std.testing.expectEqual(@as(usize, 1), outputs.len);
            try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "import(") == null);
            try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "42") != null);
        }
    }
}

test "worker external policy and classic globals share parent authority" {
    const helpers = @import("test_helpers.zig");
    // Module, package-external, classic mapped, classic unsupported, Node CJS.
    inline for (.{ @as(u8, 0), 1, 2, 3, 4 }) |mode| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", if (mode == 2 or mode == 3) "new Worker(new URL('./worker.mjs',import.meta.url));" else "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import {value} from 'worker-external-pkg';self.postMessage(value);");
        try helpers.writeFile(tmp.dir, "node_modules/worker-external-pkg/package.json", "{\"name\":\"worker-external-pkg\",\"main\":\"index.js\"}");
        try helpers.writeFile(tmp.dir, "node_modules/worker-external-pkg/index.js", "export const value='bundled-package-marker';");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const options: BundleOptions = .{ .entry_points = &.{entry}, .format = if (mode == 4) .cjs else .esm, .platform = if (mode == 4) .node else .browser, .external = if (mode == 1) &.{} else &.{"worker-external-pkg"}, .external_alias = &.{.{ .from = "worker-external-pkg", .to = "unused-options-alias" }}, .globals = if (mode == 2) &.{.{ .specifier = "worker-external-pkg", .global_name = "RuntimePackage" }} else &.{} };
        // bundle republishes options.external for its MF lifetime contract;
        // package policy and alias still belong to the injected live cache.
        var cache = ResolveCache.init(std.testing.allocator, .{
            .platform = options.platform,
            .external_patterns = if (mode == 1) &.{} else &.{"worker-external-pkg"},
            .packages_external = mode == 1,
            .external_alias = &.{.{ .from = "worker-external-pkg", .to = "runtime-external-pkg" }},
        });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        if (mode == 3) {
            try std.testing.expect(result.hasErrors());
            try std.testing.expect(result.asset_outputs == null);
            var errors: usize = 0;
            for (result.diagnostics orelse return error.MissingClassicWorkerDiagnostic) |diagnostic| {
                if (diagnostic.code == .unresolved_import and diagnostic.severity == .@"error") errors += 1;
            }
            try std.testing.expectEqual(@as(usize, 1), errors);
            continue;
        }
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "bundled-package-marker") == null);
        if (mode == 2) {
            try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "RuntimePackage") != null);
        } else if (mode != 3) {
            try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "runtime-external-pkg") != null);
        }
        if (mode == 4) try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "require(") != null);
        var classic_warnings: usize = 0;
        if (result.diagnostics) |diagnostics| for (diagnostics) |diagnostic| {
            if (diagnostic.code == .unresolved_import and diagnostic.severity == .warning) classic_warnings += 1;
        };
        try std.testing.expectEqual(@as(usize, 0), classic_warnings);
    }
}

test "worker resolver redirects use actual importer and preserve relative path guard" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ @as(u8, 0), 1, 2 }) |mode| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "main/entry.mjs", "new Worker(new URL('../worker/worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker/worker.mjs", "import {value} from 'virtual-pkg';import {local} from './local.mjs';self.postMessage([value,local]);");
        try helpers.writeFile(tmp.dir, "main/target.mjs", "export const value='wrong-importer';");
        try helpers.writeFile(tmp.dir, "worker/target.mjs", "export const value='worker-target';");
        try helpers.writeFile(tmp.dir, "worker/local.mjs", "export const local='actual-worker-local';");
        try helpers.writeFile(tmp.dir, "mapped/virtual-pkg.mjs", "export const value='mapped-target';");
        try helpers.writeFile(tmp.dir, "mapped/local.mjs.mjs", "export const local='wrong-relative-path-map';");
        const entry = try helpers.absPath(&tmp, "main/entry.mjs");
        defer std.testing.allocator.free(entry);
        const mapped = try helpers.absPath(&tmp, "mapped");
        defer std.testing.allocator.free(mapped);
        const prefix = try std.fmt.allocPrint(std.testing.allocator, "{s}/", .{mapped});
        defer std.testing.allocator.free(prefix);
        const options: BundleOptions = .{ .entry_points = &.{entry}, .format = .esm };
        var cache = ResolveCache.init(std.testing.allocator, .{
            .alias = if (mode == 0) &.{.{ .from = "virtual-pkg", .to = "./target.mjs" }} else &.{},
            .fallback = if (mode == 1) &.{.{ .from = "virtual-pkg", .to = "./target.mjs" }} else &.{},
            .ts_paths = if (mode == 2) &.{.{ .key_prefix = "", .key_suffix = "", .has_wildcard = true, .targets = &.{.{ .prefix = prefix, .suffix = ".mjs" }} }} else &.{},
        });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, if (mode == 2) "mapped-target" else "worker-target") != null);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "actual-worker-local") != null);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "wrong-importer") == null);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "wrong-relative-path-map") == null);
    }
}

test "worker resolver injected hierarchy boundary is retained" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |disabled| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker/worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker/worker.mjs", "import {value} from 'hierarchy-pkg';self.postMessage(value);");
        try helpers.writeFile(tmp.dir, "node_modules/hierarchy-pkg/package.json", "{\"name\":\"hierarchy-pkg\",\"main\":\"index.js\"}");
        try helpers.writeFile(tmp.dir, "node_modules/hierarchy-pkg/index.js", "export const value='hierarchy-marker';");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const options: BundleOptions = .{ .entry_points = &.{entry}, .format = .esm };
        var cache = ResolveCache.init(std.testing.allocator, .{ .disable_hierarchical_lookup = disabled });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        if (disabled) {
            try std.testing.expect(result.hasErrors());
            try std.testing.expect(result.asset_outputs == null);
            const diagnostics = result.diagnostics orelse return error.MissingWorkerResolveDiagnostic;
            try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
            try std.testing.expectEqual(BundlerDiagnostic.ErrorCode.unresolved_import, diagnostics[0].code);
            try std.testing.expectEqualStrings("hierarchy-pkg", diagnostics[0].suggestion.?);
            try std.testing.expect(std.mem.endsWith(u8, diagnostics[0].file_path, "worker.mjs"));
            continue;
        }
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expectEqual(!disabled, std.mem.indexOf(u8, outputs[0].contents, "hierarchy-marker") != null);
    }
}

test "worker missing export shim follows explicit and RN policy" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |rn| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import {missing} from './dep.mjs';postMessage({shimmed:missing===undefined});");
        try helpers.writeFile(tmp.dir, "dep.mjs", "export const present=42;");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .shim_missing_exports = !rn, .platform = if (rn) .react_native else .browser });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        const observed = try std.fmt.allocPrint(std.testing.allocator, "globalThis.self=globalThis;globalThis.postMessage=value=>console.log(JSON.stringify(value));\n{s}", .{outputs[0].contents});
        defer std.testing.allocator.free(observed);
        try helpers.expectOutputRuntime(observed, "{\"shimmed\":true}\n");
    }
}

test "worker linker preserves explicit global identifier reservations" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |reserved| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import {RuntimeMarker as local} from './dep.mjs';globalThis.RuntimeMarker=41;postMessage({local,read:eval('RuntimeMarker')});");
        try helpers.writeFile(tmp.dir, "dep.mjs", "export const RuntimeMarker=7;");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .global_identifiers = if (reserved) &.{"RuntimeMarker"} else &.{} });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        const observed = try std.fmt.allocPrint(std.testing.allocator, "globalThis.self=globalThis;globalThis.postMessage=value=>console.log(JSON.stringify(value));\n{s}", .{outputs[0].contents});
        defer std.testing.allocator.free(observed);
        try helpers.expectOutputRuntime(observed, if (reserved) "{\"local\":7,\"read\":41}\n" else "{\"local\":7,\"read\":7}\n");
    }
}

test "worker strict execution order follows ordinary wrapped imports" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |strict| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import './driver.cjs';postMessage(globalThis.__driverResult);");
        try helpers.writeFile(tmp.dir, "driver.cjs", "globalThis.__driverResult=require('./middle.mjs').snapshot;");
        try helpers.writeFile(tmp.dir, "middle.mjs", "import './a.mjs';import {value} from './b.mjs';import './c.mjs';globalThis.__order.push('body');export const snapshot=[value,globalThis.__order];");
        try helpers.writeFile(tmp.dir, "a.mjs", "(globalThis.__order??=[]).push('a');");
        try helpers.writeFile(tmp.dir, "b.mjs", "(globalThis.__order??=[]).push('b');export const value=42;");
        try helpers.writeFile(tmp.dir, "c.mjs", "(globalThis.__order??=[]).push('c');");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .strict_execution_order = strict });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        const observed = try std.fmt.allocPrint(std.testing.allocator, "globalThis.self=globalThis;globalThis.postMessage=value=>console.log(JSON.stringify(value));\n{s}", .{outputs[0].contents});
        defer std.testing.allocator.free(observed);
        try helpers.expectOutputRuntime(observed, if (strict) "[42,[\"a\",\"b\",\"c\",\"body\"]]\n" else "[42,[\"b\",\"a\",\"c\",\"body\"]]\n");
    }
}

test "node worker physical format runs independently of package and browser type option" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |module_package| {
        inline for (.{ EmitOptions.Format.esm, .cjs }) |format| {
            inline for (.{ false, true }) |cjs_source| {
                inline for (.{ false, true }) |module_option| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    try helpers.writeFile(tmp.dir, "package.json", if (module_package) "{\"type\":\"module\"}" else "{\"type\":\"commonjs\"}");
                    const source_name = if (cjs_source) "worker.cjs" else "worker.mjs";
                    const source = try std.fmt.allocPrint(std.testing.allocator, "import{{Worker}}from'node:worker_threads';const worker=new Worker(new URL('./{s}',import.meta.url){s});worker.on('message',value=>console.log(value));worker.on('error',error=>{{console.error(error);process.exitCode=1;}});", .{ source_name, if (module_option) ",{type:'module'}" else "" });
                    defer std.testing.allocator.free(source);
                    try helpers.writeFile(tmp.dir, "entry.mjs", source);
                    try helpers.writeFile(tmp.dir, source_name, if (cjs_source) "const{parentPort}=require('node:worker_threads');parentPort.postMessage(42);parentPort.close();" else "import{parentPort}from'node:worker_threads';parentPort.postMessage(42);parentPort.close();");
                    const entry = try helpers.absPath(&tmp, "entry.mjs");
                    defer std.testing.allocator.free(entry);
                    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .platform = .node, .format = format });
                    defer bundler.deinit();
                    const result = try bundler.bundle(std.testing.io);
                    defer result.deinit(std.testing.allocator);
                    try std.testing.expect(!result.hasErrors());
                    const assets = result.asset_outputs orelse return error.MissingWorkerOutput;
                    try std.testing.expectEqual(@as(usize, 1), assets.len);
                    try std.testing.expect(std.mem.endsWith(u8, assets[0].path, if (format == .esm) ".mjs" else ".cjs"));
                    try std.testing.expect(std.mem.indexOf(u8, result.output, assets[0].path) != null);
                    try helpers.writeFile(tmp.dir, assets[0].path, assets[0].contents);
                    const output_name = if (format == .esm) "parent-output.mjs" else "parent-output.cjs";
                    try helpers.writeFile(tmp.dir, output_name, result.output);
                    // The original URL cannot accidentally make this test pass.
                    try tmp.dir.deleteFile(std.testing.io, source_name);
                    const path = try helpers.absPath(&tmp, output_name);
                    defer std.testing.allocator.free(path);
                    const observed = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", path } });
                    defer std.testing.allocator.free(observed.stdout);
                    defer std.testing.allocator.free(observed.stderr);
                    if (observed.term != .exited or observed.term.exited != 0) std.debug.print("NODE_WORKER package_module={} format={s} source_cjs={} module_option={} term={any} stdout={s} stderr={s}\n", .{ module_package, @tagName(format), cjs_source, module_option, observed.term, observed.stdout, observed.stderr });
                    try std.testing.expect(observed.term == .exited and observed.term.exited == 0);
                    try std.testing.expectEqualStrings("42\n", observed.stdout);
                    try std.testing.expectEqualStrings("", observed.stderr);
                }
            }
        }
    }
}

test "worker verbatim imports retain external type use side effects" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |verbatim| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.ts',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.ts", "import {TypeFoo} from 'verbatim-pkg';type Shape=TypeFoo;const unused:Shape={};postMessage({hits:globalThis.__verbatimHits??0});");
        try helpers.writeFile(tmp.dir, "node_modules/verbatim-pkg/package.json", "{\"name\":\"verbatim-pkg\",\"type\":\"module\",\"main\":\"index.js\"}");
        try helpers.writeFile(tmp.dir, "node_modules/verbatim-pkg/index.js", "export class TypeFoo{}");
        try helpers.writeFile(tmp.dir, "runtime.mjs", "globalThis.__verbatimHits=(globalThis.__verbatimHits||0)+1;export class TypeFoo{}");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const runtime = try helpers.absPath(&tmp, "runtime.mjs");
        defer std.testing.allocator.free(runtime);
        const uri = try std.fmt.allocPrint(std.testing.allocator, "file://{s}", .{runtime});
        defer std.testing.allocator.free(uri);
        var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .verbatim_module_syntax = verbatim, .external = &.{"verbatim-pkg"}, .external_alias = &.{.{ .from = "verbatim-pkg", .to = uri }} });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const assets = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), assets.len);
        const source = try std.fmt.allocPrint(std.testing.allocator, "globalThis.self=globalThis;globalThis.postMessage=value=>console.log(JSON.stringify(value));\n{s}", .{assets[0].contents});
        defer std.testing.allocator.free(source);
        try helpers.writeFile(tmp.dir, "observed.mjs", source);
        const path = try helpers.absPath(&tmp, "observed.mjs");
        defer std.testing.allocator.free(path);
        const observed = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", path } });
        defer std.testing.allocator.free(observed.stdout);
        defer std.testing.allocator.free(observed.stderr);
        try std.testing.expect(observed.term == .exited and observed.term.exited == 0);
        try std.testing.expectEqualStrings(if (verbatim) "{\"hits\":1}\n" else "{\"hits\":0}\n", observed.stdout);
        try std.testing.expectEqualStrings("", observed.stderr);
    }
}

test "worker file assets are returned independently and deduplicated" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |parent_import| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", if (parent_import)
            "import p from './payload.txt';console.log(p);new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});"
        else
            "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import p from './payload.txt';postMessage(p);");
        try helpers.writeFile(tmp.dir, "payload.txt", "worker-asset-42");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        var bundler = Bundler.init(std.testing.allocator, .{
            .entry_points = &.{entry},
            .format = .esm,
            .asset_inline_limit = 0,
            .loader_overrides = &.{.{ .ext = ".txt", .loader = .file }},
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        var payloads: usize = 0;
        var workers: usize = 0;
        for (result.asset_outputs orelse return error.MissingWorkerAssets) |file| {
            if (std.mem.eql(u8, file.contents, "worker-asset-42")) {
                payloads += 1;
                try std.testing.expect(std.mem.endsWith(u8, file.path, ".txt"));
            }
            if (std.mem.endsWith(u8, file.path, ".js")) workers += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), payloads);
        try std.testing.expectEqual(@as(usize, 1), workers);
    }
}

test "worker child diagnostics retain source ownership and deduplicate shared failures" {
    const helpers = @import("test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./a.mjs',import.meta.url),{type:'module'});new Worker(new URL('./b.mjs',import.meta.url),{type:'module'});");
    try helpers.writeFile(tmp.dir, "a.mjs", "import './shared.mjs';postMessage(42);");
    try helpers.writeFile(tmp.dir, "b.mjs", "import './shared.mjs';postMessage(43);");
    try helpers.writeFile(tmp.dir, "shared.mjs", "import {value} from './absent.mjs';console.log(value);");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.hasErrors());
    try std.testing.expect(result.asset_outputs == null);
    const diagnostics = result.diagnostics orelse return error.MissingWorkerDiagnostic;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
    try std.testing.expectEqual(BundlerDiagnostic.ErrorCode.unresolved_import, diagnostics[0].code);
    try std.testing.expect(std.mem.endsWith(u8, diagnostics[0].file_path, "shared.mjs"));
    try std.testing.expectEqualStrings("./absent.mjs", diagnostics[0].suggestion.?);
    try std.testing.expectEqual(@as(?u32, 1), diagnostics[0].line);
    try std.testing.expect(@import("publication.zig").hasBlockingError(&result));
}

test "worker diagnostic ownership is atomic on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var cache = ResolveCache.init(allocator, .{});
            defer cache.deinit();
            var parent = ModuleGraph.init(allocator, &cache);
            defer parent.deinit();
            var child = ModuleGraph.init(allocator, &cache);
            defer child.deinit();
            const diagnostic: BundlerDiagnostic = .{
                .code = .unresolved_import,
                .severity = .@"error",
                .file_path = "worker.mjs",
                .span = .{ .start = 0, .end = 0 },
                .step = .resolve,
                .message = "Cannot resolve module",
                .suggestion = "./absent.mjs",
            };
            try std.testing.expect(try Bundler.forwardWorkerDiagnostics(&parent, &child, &.{diagnostic}));
            try std.testing.expect(try Bundler.forwardWorkerDiagnostics(&parent, &child, &.{diagnostic}));
            try std.testing.expectEqual(@as(usize, 1), parent.diagnostics.items.len);
            try std.testing.expectEqualStrings("./absent.mjs", parent.diagnostics.items[0].suggestion.?);
            try std.testing.expect(parent.diagnostics.items[0].blocks_output);
            // The same error may already have been collected as an ordinary
            // external import by the parent graph.
            parent.diagnostics.items[0].blocks_output = false;
            try std.testing.expect(try Bundler.forwardWorkerDiagnostics(&parent, &child, &.{diagnostic}));
            try std.testing.expectEqual(@as(usize, 1), parent.diagnostics.items.len);
            try std.testing.expect(parent.diagnostics.items[0].blocks_output);
        }
    }.run, .{});
}

test "worker absolute failure diagnostics follow the actual injected resolver host" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |node_resolver| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const missing = try helpers.absPath(&tmp, "missing-worker.mjs");
        defer std.testing.allocator.free(missing);
        const quoted = try std.json.Stringify.valueAlloc(std.testing.allocator, missing, .{});
        defer std.testing.allocator.free(quoted);
        const source = try std.fmt.allocPrint(std.testing.allocator, "new Worker(new URL({s},import.meta.url),{{type:'module'}});", .{quoted});
        defer std.testing.allocator.free(source);
        try helpers.writeFile(tmp.dir, "entry.mjs", source);
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        var cache = ResolveCache.init(std.testing.allocator, .{ .platform = if (node_resolver) .node else .browser });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        // Deliberately conflicting options: the actual resolver owns lookup.
        var bundler = Bundler.initWithGraph(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .platform = if (node_resolver) .browser else .node }, &cache, &graph);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(node_resolver, result.hasErrors());
        try std.testing.expect(result.asset_outputs == null);
        if (node_resolver) {
            const diagnostics = result.diagnostics orelse return error.MissingWorkerDiagnostic;
            try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
            try std.testing.expectEqual(BundlerDiagnostic.ErrorCode.unresolved_import, diagnostics[0].code);
        } else {
            try std.testing.expect(result.diagnostics == null);
            try std.testing.expect(std.mem.indexOf(u8, result.output, missing) != null);
        }
    }
}
