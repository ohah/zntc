const std = @import("std");
const lib = @import("zntc_lib");
const BundleOptions = lib.bundler.BundleOptions;
const usage_cli = @import("usage.zig");
const config_flags = @import("config_flags.zig");
const page_options = @import("page_options.zig");
/// mf DTO→Bundle 변환 + seam 유도 단일 소스(CLI·NAPI 공용). 과거
/// 이 로직이 cli/options.zig 에만 있어 NAPI 가 silent drift → 발행
/// @zntc/core 에서 MF 미동작했던 갭을 구조적으로 봉인(#3318).
const mf_options = lib.bundler.mf_options;
const bundler_types = lib.bundler.types;
const compat = lib.transformer.TransformOptions.compat;

pub const LoaderFlagError = error{ MissingEquals, UnknownLoader };

/// `--loader:.ext=type` 의 `.ext=type` 부분을 파싱한다.
/// `zntc --bundle`(여기)과 `zntc build`/`dev`(cli/app.zig)가 공유 — 두 파서가 갈리면
/// 같은 플래그가 커맨드마다 다르게 동작한다 (#4466).
pub fn parseLoaderKeyValue(kv: []const u8) LoaderFlagError!bundler_types.LoaderOverride {
    const eq_pos = std.mem.indexOfScalar(u8, kv, '=') orelse return error.MissingEquals;
    const ext_str = kv[0..eq_pos];
    const loader_str = kv[eq_pos + 1 ..];
    const parsed = bundler_types.ParsedLoader.fromString(loader_str) orelse return error.UnknownLoader;
    return .{
        .ext = ext_str,
        .loader = parsed.loader,
        .module_type = parsed.module_type,
    };
}

/// `--loader` 에러 메시지의 단일 출처 — 커맨드별로 문구가 갈리지 않도록.
pub const loader_help = "expected: file, dataurl, base64, text, binary, copy, json, css, empty, js, jsx, ts, tsx";

/// CLI 인자를 파싱한 결과를 담는 구조체.
/// main()에서 개별 변수 30여 개로 흩어져 있던 옵션을 하나로 모은다.
pub const CliOptions = struct {
    input_file: ?[]const u8 = null,
    /// `entryPoints` of the config. The command line replaces them.
    configured_entries: []const []const u8 = &.{},
    /// 추가 entry points (다중 entry CLI 지원). 첫 번째는 input_file로 들어가고
    /// 두 번째 이후가 여기에 누적된다. --bundle + --splitting 또는 --preserve-modules
    /// 에서 다중 entry 번들링에 사용.
    extra_inputs: std.ArrayList([]const u8) = .empty,
    output_file: ?[]const u8 = null,
    output_dir: ?[]const u8 = null,
    minify_whitespace: bool = false,
    minify_identifiers: bool = false,
    minify_syntax: bool = false,
    module_format: lib.codegen.codegen.ModuleFormat = .esm,
    drop_console: bool = false,
    drop_debugger: bool = false,
    sourcemap: bool = false,
    /// 소스맵 출력 형식 (#2152) — esbuild/rolldown 호환.
    sourcemap_mode: lib.codegen.sourcemap.SourceMapMode = .linked,
    /// CJS / UMD entry export 형식 (#2159) — Rollup output.exports 호환.
    /// Null without the flag: a bundle takes `auto` then, one file `exports.default` (D090).
    output_exports: ?lib.bundler.OutputExports = null,
    /// Sentry Debug ID (--sourcemap-debug-ids). 소스맵 + JS에 동일 UUID를 삽입.
    sourcemap_debug_ids: bool = false,
    /// Metro x_facebook_sources function map (--sourcemap-function-map).
    /// --platform=react-native 시 자동 활성화.
    sourcemap_function_map: bool = false,
    ascii_only: bool = false,
    quote_style: lib.codegen.QuoteStyle = .double,
    watch: bool = false,
    watch_json: bool = false,
    dev: bool = false,
    is_test262: bool = false,
    is_tokenize: bool = false,
    is_bundle: bool = false,
    is_serve: bool = false,
    serve_port: u16 = 12300,
    serve_host: []const u8 = "localhost",
    /// `--allowed-hosts=a.example,.b.example`
    allowed_hosts_list: std.ArrayList([]const u8) = .empty,
    serve_open: bool = false,
    /// `--certfile` — TLS cert (PEM). `serve_key_path` 와 함께 둘 다 set 되면 HTTPS.
    serve_cert_path: ?[]const u8 = null,
    /// `--keyfile` — TLS private key (PEM). `serve_cert_path` 와 짝.
    serve_key_path: ?[]const u8 = null,
    splitting: bool = false,
    external_list: std.ArrayList([]const u8) = .empty,
    define_list: std.ArrayList(DefineEntry) = .empty,
    platform: lib.bundler.Platform = .browser,
    bundle_format: lib.bundler.emitter.EmitOptions.Format = .esm,
    bundle_format_explicit: bool = false,
    /// `--format` 이나 출력 파일의 확장자가 형식을 정했다. tsconfig 의 `module` 은 그다음이다.
    format_decided: bool = false,
    test262_dir: ?[]const u8 = null,
    project_path: ?[]const u8 = null,
    use_define_for_class_fields: ?bool = null,
    experimental_decorators: ?bool = null,
    emit_decorator_metadata: bool = false,
    /// --verbatim-module-syntax: null이면 tsconfig 값 사용, 명시적으로 설정되면 override.
    verbatim_module_syntax: ?bool = null,
    es_module_interop: bool = true,
    unsupported: lib.transformer.TransformOptions.compat.UnsupportedFeatures = .{},
    /// --target에서 파싱한 ES 타겟. top-level await 등 타겟 제한 검증에 사용.
    es_target: ?lib.transformer.TransformOptions.compat.ESTarget = null,
    /// 사용자가 --target을 명시적으로 전달했는지 (RN 프리셋 경고용).
    target_explicit: bool = false,
    /// 사용자가 명시적으로 `--legal-comments=` 를 전달했는지. RN preset 의 default
    /// override (.none) 가 사용자 명시값을 덮어쓰지 않게 하기 위함.
    legal_comments_explicit: bool = false,
    conditions_list: std.ArrayList([]const u8) = .empty,
    /// --profile=<CSV>: 활성화할 profile category 목록. e.g. "all", "parse,transform".
    profile_csv: ?[]const u8 = null,
    /// --profile-level=<summary|detailed|per-module|per-pass>.
    profile_level: ?[]const u8 = null,
    /// --profile-format=<table|tree|json|csv>.
    profile_format: ?[]const u8 = null,
    /// --stop-after=<scan|parse|semantic|transform|codegen> 파싱 결과. 지정된 phase
    /// 이후 파이프라인 skip → empty output (debug/profile 용).
    core_stop_after: ?lib.transpile.StopAfter = null,
    preserve_symlinks: bool = false,
    /// `--resolve-symlink-siblings`. 일반 node_modules 탐색 실패 시 source_dir 의
    /// realpath 디렉토리로 다시 한 번 탐색 (RN/pnpm peer sibling fallback).
    resolve_symlink_siblings: bool = false,
    /// Metro `resolver.disableHierarchicalLookup` 호환 — parent dir walk-up 차단.
    disable_hierarchical_lookup: bool = false,
    alias_list: std.ArrayList(AliasEntry) = .empty,
    external_alias_list: std.ArrayList(AliasEntry) = .empty,
    /// --fallback:NAME=PATH (webpack resolve.fallback). 일반 해석 실패 시에만 적용.
    /// PATH 대신 "false"로 쓰면 빈 모듈로 대체.
    fallback_list: std.ArrayList(FallbackEntry) = .empty,
    /// `zntc.config.json` 의 `manualChunks` (record form: `[{name, patterns}]`) 매핑.
    /// CLI flag 없음 — config.json 만. function form 은 JS-only 라 NAPI 경유.
    manual_chunks_list: std.ArrayList(ManualChunkEntry) = .empty,
    /// Module Federation (#3318 P1-1). zntc.config `mf` 해석본 — allocator
    /// 소유(applyZntcConfigJson 에서 deep-dupe). null = 비-MF. P1-1 은
    /// 경계 식별·표시 소비. CLI flag 없음(config 전용, #3382).
    mf: ?lib.bundler.MfBundleConfig = null,
    /// --block-list=PATTERN (반복). Metro resolver.blockList 호환.
    /// JS regex source 스타일 문자열 (`\/ios\/`, `\.bak$` 등).
    block_list: std.ArrayList([]const u8) = .empty,
    public_path: ?[]const u8 = null,
    banner_js: ?[]const u8 = null,
    footer_js: ?[]const u8 = null,
    intro_js: ?[]const u8 = null,
    outro_js: ?[]const u8 = null,
    global_name: ?[]const u8 = null,
    out_extension_js: ?[]const u8 = null,
    source_root: ?[]const u8 = null,
    sources_content: bool = true,
    log_level: LogLevel = .info,
    /// For an HTML page, which decides some of the options itself.
    for_page: bool = false,
    charset_utf8: bool = false,
    // PR B-4b sub-2: default `[name]` → `[dir]/[name]` (esbuild parity).
    entry_names: []const u8 = "[dir]/[name]",
    chunk_names: []const u8 = "[name]-[hash]",
    /// 청크의 CSS 파일명 패턴 (--css-names)
    css_names: []const u8 = "[dir]/[name]",
    asset_names: []const u8 = "[name]-[hash]",
    /// --asset-inline-limit=<bytes>: 이 크기 이하 asset 은 data URL 로 인라인.
    /// 0 = 인라인 끔 (항상 파일 방출). 기본 4096 (#4466).
    asset_inline_limit: u32 = bundler_types.default_asset_inline_limit,
    /// --asset-registry=PATH: Metro AssetRegistry 모듈 경로. null=일반 URL, ""(명시적 off),
    /// RN 플랫폼은 미지정 시 기본 경로 자동 적용.
    asset_registry: ?[]const u8 = null,
    /// 사용자가 명시적으로 --no-asset-registry를 전달했는지 (RN 프리셋 자동 적용 억제용).
    asset_registry_explicit_off: bool = false,
    loader_list: std.ArrayList(LoaderOverride) = .empty,
    metafile_path: ?[]const u8 = null,
    /// --mangle-report=<path>: mangler property 측정 JSON 저장 (#1760).
    mangle_report_path: ?[]const u8 = null,
    /// --mf-sign-key=<path>: MF 무결성 sidecar Ed25519 서명 키(raw 32B
    /// seed base64). 미지정 시 `.sig` 미산출(opt-in). argv 슬라이스 borrow
    /// — free 불요(metafile_path/mangle_report_path 동일 관례) (#3423).
    mf_sign_key_path: ?[]const u8 = null,
    analyze: bool = false,
    legal_comments: @import("zntc_lib").bundler.types.LegalComments = .default,
    inject_list: std.ArrayList([]const u8) = .empty,
    /// --run-before-main=<path>: 엔트리 모듈 직전에 실행할 모듈 (Metro runBeforeMainModule 호환).
    /// --inject와 동일한 메커니즘으로 엔트리 의존성에 추가하여 먼저 실행.
    run_before_main_list: std.ArrayList([]const u8) = .empty,
    /// --polyfill=<path>: 번들 시작 시 즉시 실행되는 폴리필 스크립트.
    /// 파일 내용을 읽어 IIFE로 감싸서 런타임 헬퍼 앞에 인라인. 모듈 그래프에 포함되지 않음.
    polyfill_list: std.ArrayList([]const u8) = .empty,
    /// --global-identifier=<name>: 예약 전역 식별자. scope hoisting 시 리네이밍 대상.
    global_identifier_list: std.ArrayList([]const u8) = .empty,
    keep_names: bool = false,
    shim_missing_exports: bool = false,
    proxy_list: std.ArrayList(lib.server.DevServer.ProxyRule) = .empty,
    /// Flow 모드 강제 활성화. @flow pragma 없이도 .js/.jsx를 Flow로 파싱한다.
    flow: bool = false,
    /// .js 파일에서도 JSX 파싱 활성화. --platform=react-native 프리셋에서 자동 설정.
    jsx_in_js: bool = false,
    /// Object.defineProperty에 configurable: true 추가 (RN/Hermes 호환).
    /// --platform=react-native에서 자동 활성화.
    configurable_exports: bool = false,
    /// strict execution order: 함수 호이스팅 방지.
    strict_execution_order: bool = false,
    /// Reanimated worklet 변환: "worklet" 디렉티브 함수에 __workletHash/__closure/__initData 주입.
    /// --platform=react-native에서 자동 활성화. --worklet로 수동 제어.
    worklet_transform: bool = false,
    /// RN view config codegen — `*NativeComponent.{js,ts}` 의 `codegenNativeComponent`
    /// 호출을 inline view config 로 교체. `@react-native/codegen` 등가 (#2348).
    codegen_transform: bool = false,
    /// 엔트리에서 난 오류를 `ErrorUtils.reportFatalError` 로 보낸다. 설정 파일에 없으면 RN 프리셋이 켠다.
    entry_error_guard: bool = false,
    configured_entry_error_guard: ?bool = null,
    /// JSX 런타임 모드 (--jsx=classic|automatic|automatic-dev, --jsx-dev)
    /// null이면 사용자 미지정 — 플랫폼 프리셋 또는 tsconfig에서 결정.
    jsx_runtime: ?lib.codegen.codegen.JsxRuntime = null,
    /// JSX factory (--jsx-factory=h)
    jsx_factory: []const u8 = "React.createElement",
    /// JSX fragment factory (--jsx-fragment=Fragment)
    jsx_fragment: []const u8 = "React.Fragment",
    /// JSX import source (--jsx-import-source=preact)
    jsx_import_source: []const u8 = "react",
    /// 커스텀 확장자 탐색 순서 (--resolve-extensions=.ios.ts,.ts,...)
    resolve_extensions_list: std.ArrayList([]const u8) = .empty,
    /// package.json 필드 해석 순서 (--main-fields=react-native,browser,main)
    main_fields_list: std.ArrayList([]const u8) = .empty,
    /// React Native 서브 플랫폼 (--rn-platform=ios|android)
    rn_platform: RnPlatform = .none,
    /// React Native 타겟 버전 스펙 (--rn-version=">=0.74" / "0.80" / "<=0.84" / "==0.76").
    /// 설정 시 platform=react-native 함의 + 버전별 정밀 다운레벨 매트릭스 적용
    /// (blunt fromHermesPreset 대신, 진실 소스 = RN javascript-environment 문서).
    /// raw 스펙 보관 — 유효성 검증은 파싱 시점에 완료.
    rn_version: ?[]const u8 = null,
    /// #4438 디스크 캐시 디렉토리(opt-in). `--disk-cache`(기본 node_modules/.cache/zntc) /
    /// `--cache-dir <path>`. null=비활성. bundler 가 이 경로에 parse/semantic 을 영속화 →
    /// 다음 cold build 가 parse 스킵. env `ZNTC_DISK_CACHE` 하위호환(main.zig).
    disk_cache_dir: ?[]const u8 = null,
    /// --outbase: 엔트리 포인트 공통 기준 경로 (출력 디렉토리 구조 결정)
    outbase: ?[]const u8 = null,
    /// --packages=external: 모든 bare import를 external 처리
    packages_external: bool = false,
    /// --allow-overwrite: 출력 파일이 입력 파일을 덮어쓰는 것을 허용
    allow_overwrite: bool = false,
    /// --log-limit=N: 최대 에러/경고 출력 수 (0=무제한, 기본 0)
    log_limit: u32 = 0,
    /// --line-limit=N: 줄 길이 제한 (0=무제한)
    line_limit: u32 = 0,
    /// --jsx-side-effects: 미사용 JSX 표현식을 tree-shake하지 않음
    jsx_side_effects: bool = false,
    /// --ignore-annotations: @__PURE__, sideEffects 등 어노테이션 무시
    ignore_annotations: bool = false,
    /// --drop-labels=LABEL,...: 지정한 라벨의 labeled statement 제거
    drop_labels_list: std.ArrayList([]const u8) = .empty,
    /// --pure:NAME: 지정한 함수 호출을 순수(pure)로 마킹 (tree-shake 가능)
    pure_list: std.ArrayList([]const u8) = .empty,
    /// --tsconfig-raw=JSON: tsconfig.json을 인라인 JSON으로 오버라이드
    tsconfig_raw: ?[]const u8 = null,
    /// --node-paths=PATH,...: NODE_PATH 추가 탐색 경로
    node_paths_list: std.ArrayList([]const u8) = .empty,
    /// --watch-delay=MS: watch 리빌드 디바운스 지연 (밀리초). 기본 16ms — 단일 편집 latency 최소화
    /// (drain 루프가 burst 저장은 계속 병합). RN dev HMR 실측 후 50→16 조정.
    watch_delay_ms: u32 = 16,
    /// --watch-folder=DIR (반복): 번들 그래프 밖의 디렉토리를 감시 루트에 추가.
    /// Metro의 watchFolders에 대응. 내부 표현은 roots + include/exclude로 일반화되어
    /// 나중에 Rollup/Vite의 watch.include/exclude 스펙도 같은 필드로 매핑된다.
    watch_roots_list: std.ArrayList([]const u8) = .empty,
    /// --watch-include=GLOB (반복): roots 스캔 시 포함할 파일 glob 화이트리스트.
    watch_include_list: std.ArrayList([]const u8) = .empty,
    /// --watch-exclude=GLOB (반복): roots 스캔 시 제외할 파일 glob.
    watch_exclude_list: std.ArrayList([]const u8) = .empty,
    /// --clean: 빌드 전 출력 디렉토리 정리
    clean: bool = false,
    /// --jobs=N: 병렬 워커 스레드 수 (0=기본값/CPU코어수, 1=단일스레드)
    max_threads: u32 = 0,
    /// --preserve-modules: 모듈 1개 = 출력 파일 1개 (라이브러리 빌드용)
    preserve_modules: bool = false,
    /// --preserve-modules-root=<dir>: 출력 디렉토리 구조의 기준 경로
    preserve_modules_root: ?[]const u8 = null,
    /// --globals=SPEC=GLOBAL (rollup output.globals 호환, #1824).
    /// IIFE 포맷에서 external specifier → 전역 식별자 매핑. 반복/comma 분리 지원.
    /// 예: `--globals react=React --globals react-dom=ReactDOM`
    ///     `--globals=react=React,react-dom=ReactDOM`
    /// ArrayList 로 보관하고 BundleOptions 에 slice 로 전달. dedupe/정규화는 emitter 단에서.
    globals_list: std.ArrayList(lib.bundler.types.GlobalEntry) = .empty,
    /// inlineDynamicImports: dynamic import target 을 entry chunk 에 인라인 (Rollup 호환).
    /// CLI: `--inline-dynamic-imports` / config.json: `inlineDynamicImports`.
    inline_dynamic_imports: bool = false,
    /// 사용자가 `inline_dynamic_imports` 를 명시했는지. true / false 둘 다 추적 —
    /// 명시 false + single-file output 일 때 자동 승격을 막아야 의도가 보존됨 (#2209).
    inline_dynamic_imports_explicit: bool = false,
    /// minChunkSize: 작은 common 청크 자동 병합 임계(바이트). 0=비활성.
    /// CLI: `--min-chunk-size=<n>` / config.json: `minChunkSize`.
    min_chunk_size: usize = 0,

    const RnPlatform = enum {
        none,
        ios,
        android,
    };

    const AliasEntry = BundleOptions.AliasEntry;
    const FallbackEntry = @import("zntc_lib").bundler.types.FallbackEntry;
    const LoaderOverride = @import("zntc_lib").bundler.types.LoaderOverride;
    const ParsedLoader = @import("zntc_lib").bundler.types.ParsedLoader;
    const LegalCommentsEnum = @import("zntc_lib").bundler.types.LegalComments;
    const ManualChunkEntry = @import("zntc_lib").bundler.types.ManualChunkEntry;

    const LogLevel = @import("zntc_lib").bundler.report.Level;

    /// What these options say to the bundler. Who builds adds the entries and what the tsconfig says.
    pub fn bundleOptions(self: *const CliOptions) BundleOptions {
        return .{
            .entry_points = &.{},
            .format = self.bundle_format,
            .format_is_default = !self.bundle_format_explicit,
            .platform = self.platform,
            .external = self.external_list.items,
            .mf = self.mf, // Module Federation (#3318 P1-1). null=비-MF.
            .minify_whitespace = self.minify_whitespace,
            .minify_identifiers = self.minify_identifiers,
            .minify_syntax = self.minify_syntax,
            .code_splitting = self.splitting,
            .define = self.define_list.items,
            .experimental_decorators = self.experimental_decorators orelse false,
            .emit_decorator_metadata = self.emit_decorator_metadata,
            .use_define_for_class_fields = self.use_define_for_class_fields orelse true,
            .verbatim_module_syntax = self.verbatim_module_syntax orelse false,
            .unsupported = if (self.unsupported.hasAny()) self.unsupported else if (self.es_target) |target| compat.fromESTarget(target) else .{},
            // --rn-version 매트릭스를 번들러로 전달 (applyPlatformPreset 가 blunt 프리셋 대신 사용).
            // spec 에서 직접 재도출 — self.unsupported 에 의존하지 않아(read-after-write 결합 제거)
            // 제어흐름 변경에 견고. 동일 pure 함수라 재파싱해도 drift 없음. (parse 시 검증됨 → .?)
            .rn_version_matrix = if (self.rn_version) |spec|
                compat.fromReactNativeVersionSpec(spec)
            else
                null,
            .conditions = self.conditions_list.items,
            .preserve_symlinks = self.preserve_symlinks,
            .resolve_symlink_siblings = self.resolve_symlink_siblings,
            .disable_hierarchical_lookup = self.disable_hierarchical_lookup,
            .alias = self.alias_list.items,
            .external_alias = self.external_alias_list.items,
            .fallback = self.fallback_list.items,
            .manual_chunks = self.manual_chunks_list.items,
            .block_list = self.block_list.items,
            .public_path = self.public_path orelse "",
            .banner_js = self.banner_js,
            .footer_js = self.footer_js,
            .intro_js = self.intro_js,
            .outro_js = self.outro_js,
            .global_name = self.global_name,
            .globals = self.globals_list.items,
            .out_extension_js = self.out_extension_js,
            .charset_utf8 = self.charset_utf8,
            .ascii_only = self.ascii_only,
            .quotes = self.quote_style,
            .entry_names = self.entry_names,
            .chunk_names = self.chunk_names,
            .css_names = self.css_names,
            .asset_names = self.asset_names,
            .asset_inline_limit = self.asset_inline_limit,
            .asset_registry = self.asset_registry,
            .loader_overrides = self.loader_list.items,
            .metafile = self.metafile_path != null or self.analyze,
            .mangle_report = self.mangle_report_path != null,
            .mf_sign_key_path = self.mf_sign_key_path,
            .analyze = self.analyze,
            .legal_comments = self.legal_comments,
            .inject = self.inject_list.items,
            .run_before_main = self.run_before_main_list.items,
            .polyfills = self.polyfill_list.items,
            .global_identifiers = self.global_identifier_list.items,
            .keep_names = self.keep_names,
            .shim_missing_exports = self.shim_missing_exports,
            .max_threads = self.max_threads,
            .flow = self.flow,
            .jsx_in_js = self.jsx_in_js,
            .configurable_exports = self.configurable_exports or self.dev, // HMR: export 재정의 필요
            .strict_execution_order = self.strict_execution_order,
            .entry_error_guard = self.entry_error_guard,
            .worklet_transform = self.worklet_transform,
            .codegen_transform = self.codegen_transform,
            .jsx_runtime = self.jsx_runtime orelse .classic,
            .jsx_factory = self.jsx_factory,
            .jsx_fragment = self.jsx_fragment,
            .jsx_import_source = self.jsx_import_source,
            .resolve_extensions = self.resolve_extensions_list.items,
            .main_fields = self.main_fields_list.items,
            .sourcemap = .{
                .enable = self.sourcemap,
                .mode = self.sourcemap_mode,
                .debug_ids = self.sourcemap_debug_ids,
                .function_map = self.sourcemap_function_map,
                .source_root = self.source_root,
                .sources_content = self.sources_content,
                // CLI 빌드는 eager 유지 — lazy 는 NAPI watch 세션 전용 (Issue #1727).
            },
            .output_filename = if (self.output_file) |of| std.fs.path.basename(of) else "bundle.js",
            .outdir = if (self.output_file) |of| std.fs.path.dirname(of) orelse "" else self.output_dir orelse "",
            .outbase = self.outbase,
            .packages_external = self.packages_external,
            .ignore_annotations = self.ignore_annotations,
            .jsx_side_effects = self.jsx_side_effects,
            .drop_labels = self.drop_labels_list.items,
            .drop_console = self.drop_console,
            .drop_debugger = self.drop_debugger,
            .output_exports = self.output_exports orelse .auto,
            .pure = self.pure_list.items,
            .tsconfig_raw = self.tsconfig_raw,
            .node_paths = self.node_paths_list.items,
            .line_limit = self.line_limit,
            .preserve_modules = self.preserve_modules,
            .preserve_modules_root = self.preserve_modules_root,
            .inline_dynamic_imports = self.inline_dynamic_imports,
            .min_chunk_size = self.min_chunk_size,
            .dev_mode = self.dev,
            .react_refresh = self.dev,
            // #4438 디스크 캐시 opt-in: CLI(--disk-cache / --cache-dir <path>) 우선, env(ZNTC_DISK_CACHE) 하위호환.
            .disk_cache_dir = self.disk_cache_dir orelse if (lib.env_flag.get("ZNTC_DISK_CACHE")) |dir| (if (dir.len > 0) dir else null) else null,
        };
    }

    /// The compiler settings that were given. They win over the tsconfig. `?bool` 필드는 직접 forward,
    /// `bool` 필드 (sourcemap / emit_decorator_metadata) 는 truthy 일 때만 explicit 으로 전달 (default false 와
    /// explicit false 구분 불가). jsx_factory/fragment/import_source 의 default 문자열도 미설정으로 간주.
    pub fn explicitFlags(self: *const CliOptions) lib.tsconfig_merge.ExplicitFlags {
        return .{
            .experimental_decorators = self.experimental_decorators,
            .emit_decorator_metadata = if (self.emit_decorator_metadata) true else null,
            .use_define_for_class_fields = self.use_define_for_class_fields,
            .verbatim_module_syntax = self.verbatim_module_syntax,
            .sourcemap = if (self.sourcemap) true else null,
            .es_target = self.es_target,
            .unsupported = if (self.unsupported.hasAny()) self.unsupported else null,
            .jsx_runtime = self.jsx_runtime,
            .jsx_factory = if (std.mem.eql(u8, self.jsx_factory, "React.createElement")) null else self.jsx_factory,
            .jsx_fragment = if (std.mem.eql(u8, self.jsx_fragment, "React.Fragment")) null else self.jsx_fragment,
            .jsx_import_source = if (std.mem.eql(u8, self.jsx_import_source, "react")) null else self.jsx_import_source,
            .runnable = self.is_serve or self.dev,
        };
    }

    pub fn deinit(self: *CliOptions, alloc: std.mem.Allocator) void {
        self.extra_inputs.deinit(alloc);
        self.external_list.deinit(alloc);
        self.define_list.deinit(alloc);
        self.conditions_list.deinit(alloc);
        self.alias_list.deinit(alloc);
        self.external_alias_list.deinit(alloc);
        self.fallback_list.deinit(alloc);
        self.manual_chunks_list.deinit(alloc);
        self.block_list.deinit(alloc);
        self.loader_list.deinit(alloc);
        for (self.inject_list.items) |p| alloc.free(p);
        self.inject_list.deinit(alloc);
        for (self.run_before_main_list.items) |p| alloc.free(p);
        self.run_before_main_list.deinit(alloc);
        for (self.polyfill_list.items) |p| alloc.free(p);
        self.polyfill_list.deinit(alloc);
        self.global_identifier_list.deinit(alloc);
        self.proxy_list.deinit(alloc);
        self.allowed_hosts_list.deinit(alloc);
        self.resolve_extensions_list.deinit(alloc);
        self.main_fields_list.deinit(alloc);
        self.drop_labels_list.deinit(alloc);
        self.pure_list.deinit(alloc);
        self.node_paths_list.deinit(alloc);
        for (self.watch_roots_list.items) |p| alloc.free(p);
        self.watch_roots_list.deinit(alloc);
        self.watch_include_list.deinit(alloc);
        self.watch_exclude_list.deinit(alloc);
        self.globals_list.deinit(alloc);
        // #3318 mf: 해제는 mf_options.freeMfBundle 단일 소스(fromDto errdefer·
        // NAPI cleanup 과 공유).
        if (self.mf) |mfb| mf_options.freeMfBundle(alloc, mfb);
    }
};

/// `--globals SPEC=GLOBAL` 인자를 파싱하여 `opts.globals_list` 에 추가한다.
/// comma 로 여러 항목 구분 가능. 유효하지 않으면 stderr 에 경고 후 무시.
fn parseGlobalsArg(opts: *CliOptions, allocator: std.mem.Allocator, val: []const u8, stderr: anytype) !void {
    var it = std.mem.splitScalar(u8, val, ',');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse {
            try stderr.print("zntc: --globals requires SPEC=GLOBAL format: '{s}' (skipped)\n", .{part});
            continue;
        };
        const spec = part[0..eq];
        const name = part[eq + 1 ..];
        if (spec.len == 0 or name.len == 0) {
            try stderr.print("zntc: --globals empty spec or name: '{s}' (skipped)\n", .{part});
            continue;
        }
        try opts.globals_list.append(allocator, .{ .specifier = spec, .global_name = name });
    }
}

/// `zntc.config.json`이 cwd에 있으면 파싱해 opts의 defaults를 세팅한다.
/// CLI 인자가 뒤에서 이 값을 덮어쓴다 → "CLI > config.json".
///
/// 매핑되는 필드:
///  - TranspileOptions: target/sourcemap/minify/jsx/platform/format/quotes/drop/flow 등
///  - bundler-only (#2105): external/alias/define/loader/conditions/resolveExtensions/
///    mainFields/banner/footer/{asset,chunk,entry}Names/preserveModules*/inlineDynamicImports/
///    manualChunks (record form)
///
/// function-form `manualChunks` 는 JS-only 라 JSON 에서는 record form 만 받는다.
fn applyZntcConfigJson(opts: *CliOptions, io: std.Io, allocator: std.mem.Allocator, dir: []const u8, stderr: *std.Io.Writer) ![]const []const u8 {
    // 0.16: File.readToEndAlloc 제거 → Dir.readFileAlloc 로 open+read 일괄
    // (없으면 FileNotFound — caller 가 처리).
    const path = try std.fs.path.join(allocator, &.{ dir, "zntc.config.json" });
    defer allocator.free(path);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(1 * 1024 * 1024));
    defer allocator.free(content);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    // raw DTO 파싱 — `optionsFromJson` 은 TranspileOptions 만 추출하므로 bundler-only
    // 필드를 동시에 매핑하려면 DTO 직접 파싱이 필요.
    // The arguments live as long as the options, so they do not go into the arena of this function.
    var config = std.json.parseFromSliceLeaky(std.json.Value, allocator, content, .{ .allocate = .alloc_always }) catch return error.InvalidConfig;
    if (config != .object) return error.InvalidConfig;
    const level = if (config.object.get("logLevel")) |value| if (value == .string) std.meta.stringToEnum(CliOptions.LogLevel, value.string) else null else null;
    var nobody: std.Io.Writer.Discarding = .init(&.{});
    const warnings = for ([_]CliOptions.LogLevel{ opts.log_level, level orelse .info }) |each| {
        if (each == .silent or each == .@"error") break &nobody.writer;
    } else stderr;
    if (opts.for_page) try page_options.drop(&config.object, warnings);
    if (config.object.get("entryPoints")) |entries| {
        opts.configured_entries = std.json.parseFromValueLeaky([]const []const u8, allocator, entries, .{}) catch return error.InvalidConfig;
    }
    const args = try config_flags.take(allocator, &config.object, warnings);
    const dto = std.json.parseFromValueLeaky(
        lib.transpile.ConfigOptionsDto,
        arena_alloc,
        config,
        .{ .ignore_unknown_fields = true },
    ) catch return error.InvalidConfig;

    // ─── TranspileOptions-shaped 필드 ──────────────────────────────────────
    // optionsFromJson 과 공유 helper — silent drift 차단. dto 명시 시 항상 override
    // (boolean 필드도 false 명시 가능). string 은 config 수명 만료 후 살아남도록 dupe.
    try lib.transpile.applyTranspileSharedFields(opts, &dto, allocator, true);

    // ─── bundler-only 필드 (#2105) ─────────────────────────────────────────
    if (dto.external) |list| for (list) |s| {
        try opts.external_list.append(allocator, try allocator.dupe(u8, s));
    };
    if (dto.alias) |list| for (list) |a| {
        try opts.alias_list.append(allocator, .{
            .from = try allocator.dupe(u8, a.from),
            .to = try allocator.dupe(u8, a.to),
        });
    };
    if (dto.externalAlias) |list| for (list) |a| {
        try opts.external_alias_list.append(allocator, .{
            .from = try allocator.dupe(u8, a.from),
            .to = try allocator.dupe(u8, a.to),
        });
    };
    if (dto.define) |list| for (list) |d| {
        try opts.define_list.append(allocator, .{
            .key = try allocator.dupe(u8, d.key),
            .value = try allocator.dupe(u8, d.value),
        });
    };
    if (dto.loader) |list| for (list) |l| {
        const parsed_loader = lib.bundler.types.ParsedLoader.fromString(l.loader) orelse continue;
        try opts.loader_list.append(allocator, .{
            .ext = try allocator.dupe(u8, l.ext),
            .loader = parsed_loader.loader,
            .module_type = parsed_loader.module_type,
        });
    };
    if (dto.conditions) |list| for (list) |s| {
        try opts.conditions_list.append(allocator, try allocator.dupe(u8, s));
    };
    if (dto.resolveExtensions) |list| for (list) |s| {
        try opts.resolve_extensions_list.append(allocator, try allocator.dupe(u8, s));
    };
    if (dto.mainFields) |list| for (list) |s| {
        try opts.main_fields_list.append(allocator, try allocator.dupe(u8, s));
    };
    if (dto.banner) |s| if (s.len > 0) {
        opts.banner_js = try allocator.dupe(u8, s);
    };
    if (dto.footer) |s| if (s.len > 0) {
        opts.footer_js = try allocator.dupe(u8, s);
    };
    if (dto.intro) |s| if (s.len > 0) {
        opts.intro_js = try allocator.dupe(u8, s);
    };
    if (dto.outro) |s| if (s.len > 0) {
        opts.outro_js = try allocator.dupe(u8, s);
    };
    if (dto.entryNames) |s| if (s.len > 0) {
        opts.entry_names = try allocator.dupe(u8, s);
    };
    if (dto.chunkNames) |s| if (s.len > 0) {
        opts.chunk_names = try allocator.dupe(u8, s);
    };
    if (dto.cssNames) |s| if (s.len > 0) {
        opts.css_names = try allocator.dupe(u8, s);
    };
    if (dto.assetNames) |s| if (s.len > 0) {
        opts.asset_names = try allocator.dupe(u8, s);
    };
    if (dto.preserveModules == true) opts.preserve_modules = true;
    if (dto.preserveModulesRoot) |s| if (s.len > 0) {
        opts.preserve_modules_root = try allocator.dupe(u8, s);
    };
    if (dto.inlineDynamicImports) |v| {
        opts.inline_dynamic_imports = v;
        opts.inline_dynamic_imports_explicit = true;
    }
    if (dto.minChunkSize) |v| opts.min_chunk_size = @as(usize, v);
    opts.configured_entry_error_guard = dto.entryErrorGuard;
    if (dto.assetInlineLimit) |v| opts.asset_inline_limit = v;
    // manualChunks: record form 매핑 — `[{name, patterns}]`. function form 은 JS-only.
    if (dto.manualChunks) |list| for (list) |e| {
        const patterns = try allocator.alloc([]const u8, e.patterns.len);
        for (e.patterns, 0..) |p, i| patterns[i] = try allocator.dupe(u8, p);
        try opts.manual_chunks_list.append(allocator, .{
            .name = try allocator.dupe(u8, e.name),
            .patterns = patterns,
        });
    };
    // Module Federation (#3318 P1-0): 구조 검증만. emit 은 P1-1+ 가 소비 —
    // 아직 CliOptions 에 저장 안 함(consumer 없음, arena 수명 deep-dupe 불요).
    // 검증 실패는 caller 가 `[zntc] zntc.config.json load failed: …` 로 표면화.
    // ⚠️ 검증·해석은 이 Zig CLI 의 zntc.config.json 경로 한정 — build()/NAPI
    // (`packages/core/src/napi/options.zig`)는 아직 mf 키를 추출조차 안 함.
    // P1-1+ 에서 NAPI mf 추출 + validateMf 연결 필수(silent drift 주의).
    if (dto.mf) |*mf| {
        try lib.transpile.validateMf(mf);
        // 해석본을 allocator(=CliOptions 수명) 으로 deep-dupe. dto 는 arena
        // (이 함수 종료 시 해제) 라 borrow 불가. 변환은 mf_options 단일
        // 소스. **seam(shared/remote external+글로벌) 유도는 옵션 레이어가
        // 아니라 번들러 단일 지점(#3318 ④, bundler.bundle())** — CLI·NAPI
        // 둘 다 opts.mf 만 세팅.
        opts.mf = try mf_options.fromDto(allocator, mf);
        if (opts.mf) |mfb| {
            // exposes 있는 mf = remote → container/exposes 는 reg_split
            // 다중-청크 위에 얹으므로 splitting 필수(부트스트랩 format=
            // iife/umd/amd 없으면 wrapContainer fail-fast). exposes 없는
            // host(shared/remotes-only)는 강제 안 함(단일파일 seam 불변).
            if (mfb.exposes.len > 0) opts.splitting = true;
        }
    }
    return args;
}

const replaced_lists = .{
    "external_list",    "conditions_list",    "resolve_extensions_list", "main_fields_list",
    "inject_list",      "polyfill_list",      "run_before_main_list",    "pure_list",
    "drop_labels_list", "block_list",         "node_paths_list",         "global_identifier_list",
    "watch_roots_list", "watch_include_list", "watch_exclude_list",      "allowed_hosts_list",
};

/// 배열 옵션 머지 정책: CLI 가 하나라도 값을 지정하면 config 분(앞쪽 `cfg_len`
/// 개)을 버리고 CLI 값만 남긴다(concat 금지). CONFIG.md case 4 / D099(CLI > config).
/// CLI 가 아무 것도 안 지정하면 config 분을 그대로 둔다.
fn mergeArrayReplace(list: anytype, cfg_len: usize) void {
    if (cfg_len == 0 or list.items.len <= cfg_len) return;
    const T = @TypeOf(list.items[0]);
    const keep = list.items.len - cfg_len;
    std.mem.copyForwards(T, list.items[0..keep], list.items[cfg_len..]);
    list.shrinkRetainingCapacity(keep);
}

/// 객체 옵션 머지 정책: 같은 key 가 여러 번 있으면 *마지막* 것만 남긴다.
/// config 항목이 앞, CLI 항목이 뒤에 쌓이므로 결과적으로 CLI 가 키 단위로 config 를
/// override 한다(CONFIG.md case 2). key_field 는 비교할 `[]const u8` 필드 이름.
fn dedupKeepLast(list: anytype, comptime key_field: []const u8) void {
    const items = list.items;
    var write: usize = 0;
    var read: usize = 0;
    outer: while (read < items.len) : (read += 1) {
        const key = @field(items[read], key_field);
        var later = read + 1;
        while (later < items.len) : (later += 1) {
            if (std.mem.eql(u8, @field(items[later], key_field), key)) continue :outer;
        }
        items[write] = items[read];
        write += 1;
    }
    list.shrinkRetainingCapacity(write);
}

/// CLI 인자를 파싱하여 CliOptions를 반환한다.
/// --help 출력이나 파싱 에러로 프로그램을 종료해야 하면 null을 반환한다.
/// 버전 없는 플랫폼/런타임 이름인지 — `--target` 과 `--platform` 을 혼동한 전형적인 입력.
/// NAPI 쪽(`packages/core/src/napi/target_compat.zig`)과 **같은 목록**이어야 두 표면의 안내가
/// 갈리지 않는다.
fn isPlatformNameConfusion(val: []const u8) bool {
    for ([_][]const u8{ "node", "browser", "neutral", "react-native", "deno", "bun" }) |name| {
        if (std.ascii.eqlIgnoreCase(val, name)) return true;
    }
    return false;
}

/// False if there is nothing left to do, as after `--help`.
fn readArguments(
    opts: *CliOptions,
    args: []const []const u8,
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !bool {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--test262")) {
            opts.is_test262 = true;
            if (i + 1 < args.len) {
                i += 1;
                opts.test262_dir = args[i];
            }
        } else if (std.mem.eql(u8, arg, "--tokenize")) {
            opts.is_tokenize = true;
        } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--out-file")) {
            if (i + 1 < args.len) {
                i += 1;
                opts.output_file = args[i];
            }
        } else if (std.mem.eql(u8, arg, "--outdir")) {
            if (i + 1 < args.len) {
                i += 1;
                opts.output_dir = args[i];
            }
        } else if (std.mem.eql(u8, arg, "--minify")) {
            opts.minify_whitespace = true;
            opts.minify_identifiers = true;
            opts.minify_syntax = true;
        } else if (std.mem.eql(u8, arg, "--minify-whitespace")) {
            opts.minify_whitespace = true;
        } else if (std.mem.eql(u8, arg, "--minify-identifiers")) {
            opts.minify_identifiers = true;
        } else if (std.mem.eql(u8, arg, "--minify-syntax")) {
            opts.minify_syntax = true;
        } else if (std.mem.eql(u8, arg, "--format=cjs")) {
            opts.module_format = .cjs;
            opts.bundle_format = .cjs;
            opts.bundle_format_explicit = true;
        } else if (std.mem.eql(u8, arg, "--format=esm")) {
            opts.module_format = .esm;
            opts.bundle_format = .esm;
            opts.bundle_format_explicit = true;
        } else if (std.mem.eql(u8, arg, "--drop=console")) {
            opts.drop_console = true;
        } else if (std.mem.eql(u8, arg, "--drop=debugger")) {
            opts.drop_debugger = true;
        } else if (std.mem.startsWith(u8, arg, "--define:")) {
            // --define:KEY=VALUE (esbuild 호환 문법)
            const kv = arg["--define:".len..];
            if (std.mem.indexOf(u8, kv, "=")) |eq_pos| {
                try opts.define_list.append(allocator, .{
                    .key = kv[0..eq_pos],
                    .value = kv[eq_pos + 1 ..],
                });
            } else {
                try stderr.print("zntc: --define requires KEY=VALUE format: {s}\n", .{arg});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--ascii-only")) {
            opts.ascii_only = true;
        } else if (std.mem.startsWith(u8, arg, "--quotes=")) {
            const val = arg["--quotes=".len..];
            if (std.mem.eql(u8, val, "double")) {
                opts.quote_style = .double;
            } else if (std.mem.eql(u8, val, "single")) {
                opts.quote_style = .single;
            } else if (std.mem.eql(u8, val, "preserve")) {
                opts.quote_style = .preserve;
            } else {
                try stderr.print("zntc: invalid --quotes value: {s} (expected: double, single, preserve)\n", .{val});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--sourcemap")) {
            opts.sourcemap = true;
            opts.sourcemap_mode = .linked;
        } else if (std.mem.startsWith(u8, arg, "--sourcemap=")) {
            // #2152 — `--sourcemap=linked|external|inline` 3-mode (esbuild/rolldown 호환).
            opts.sourcemap = true;
            const val = arg["--sourcemap=".len..];
            opts.sourcemap_mode = lib.codegen.sourcemap.SourceMapMode.fromString(val) orelse {
                try stderr.print("zntc: invalid --sourcemap value: {s} (expected: linked, external, inline)\n", .{val});
                std.process.exit(1);
            };
        } else if (std.mem.startsWith(u8, arg, "--output-exports=")) {
            // #2159 — `--output-exports=auto|named|default|none`
            const val = arg["--output-exports=".len..];
            opts.output_exports = lib.bundler.OutputExports.fromString(val) orelse {
                try stderr.print("zntc: invalid --output-exports value: {s} (expected: auto, named, default, none)\n", .{val});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--sourcemap-debug-ids")) {
            opts.sourcemap_debug_ids = true;
        } else if (std.mem.eql(u8, arg, "--sourcemap-function-map")) {
            opts.sourcemap_function_map = true;
        } else if (std.mem.eql(u8, arg, "--project") or std.mem.eql(u8, arg, "-p") or
            std.mem.eql(u8, arg, "--tsconfig-path"))
        {
            // `-p`, `--project` (tsc 전통), `--tsconfig-path` (NAPI 의 `tsconfigPath` 와 통일) 모두 지원.
            if (i + 1 < args.len) {
                i += 1;
                opts.project_path = args[i];
            }
        } else if (std.mem.startsWith(u8, arg, "--tsconfig-path=")) {
            opts.project_path = arg["--tsconfig-path=".len..];
        } else if (std.mem.eql(u8, arg, "--watch-json")) {
            opts.watch = true;
            opts.watch_json = true;
        } else if (std.mem.eql(u8, arg, "--dev")) {
            opts.dev = true;
        } else if (std.mem.eql(u8, arg, "--watch") or std.mem.eql(u8, arg, "-w")) {
            opts.watch = true;
        } else if (std.mem.eql(u8, arg, "--flow")) {
            opts.flow = true;
        } else if (std.mem.eql(u8, arg, "--jsx-in-js")) {
            opts.jsx_in_js = true;
        } else if (std.mem.startsWith(u8, arg, "--jsx=")) {
            // CLI vocab: classic / automatic / automatic-dev / preserve. tsconfig vocab
            // (`react-jsx` / `react-jsxdev` / `react-native`) 은 CLI 가 받지 않음 —
            // `tsconfig_merge` 가 처리. unknown 값은 `.classic` 으로 silent fallback
            // (기존 동작 보존, NAPI 의 strict throw 와 의도적으로 다름).
            const val = arg["--jsx=".len..];
            opts.jsx_runtime = lib.codegen.codegen.JsxRuntime.fromString(val) orelse .classic;
        } else if (std.mem.eql(u8, arg, "--jsx-dev")) {
            opts.jsx_runtime = .automatic_dev;
        } else if (std.mem.startsWith(u8, arg, "--jsx-factory=")) {
            opts.jsx_factory = arg["--jsx-factory=".len..];
        } else if (std.mem.startsWith(u8, arg, "--jsx-fragment=")) {
            opts.jsx_fragment = arg["--jsx-fragment=".len..];
        } else if (std.mem.startsWith(u8, arg, "--jsx-import-source=")) {
            opts.jsx_import_source = arg["--jsx-import-source=".len..];
        } else if (std.mem.startsWith(u8, arg, "--resolve-extensions=")) {
            const val = arg["--resolve-extensions=".len..];
            var it = std.mem.splitScalar(u8, val, ',');
            while (it.next()) |ext| {
                if (ext.len > 0) try opts.resolve_extensions_list.append(allocator, ext);
            }
        } else if (std.mem.startsWith(u8, arg, "--main-fields=")) {
            const val = arg["--main-fields=".len..];
            var it = std.mem.splitScalar(u8, val, ',');
            while (it.next()) |field| {
                if (field.len > 0) try opts.main_fields_list.append(allocator, field);
            }
        } else if (std.mem.startsWith(u8, arg, "--profile=")) {
            opts.profile_csv = arg["--profile=".len..];
        } else if (std.mem.startsWith(u8, arg, "--profile-level=")) {
            opts.profile_level = arg["--profile-level=".len..];
        } else if (std.mem.startsWith(u8, arg, "--profile-format=")) {
            opts.profile_format = arg["--profile-format=".len..];
        } else if (std.mem.startsWith(u8, arg, "--stop-after=")) {
            const val = arg["--stop-after=".len..];
            opts.core_stop_after = lib.transpile.StopAfter.fromString(val) orelse {
                try stderr.print("zntc: invalid --stop-after='{s}' (expected scan|parse|semantic|transform|codegen)\n", .{val});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--bundle")) {
            opts.is_bundle = true;
        } else if (std.mem.eql(u8, arg, "--serve")) {
            opts.is_serve = true;
        } else if (std.mem.eql(u8, arg, "--port")) {
            if (i + 1 < args.len) {
                i += 1;
                opts.serve_port = std.fmt.parseInt(u16, args[i], 10) catch {
                    try stderr.print("zntc: invalid port number: {s}\n", .{args[i]});
                    std.process.exit(1);
                };
            }
        } else if (std.mem.eql(u8, arg, "--host")) {
            // --host 0.0.0.0 또는 --host (값 없으면 0.0.0.0)
            if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
                i += 1;
                opts.serve_host = args[i];
            } else {
                opts.serve_host = "0.0.0.0";
            }
        } else if (std.mem.eql(u8, arg, "--allowed-hosts") or std.mem.startsWith(u8, arg, "--allowed-hosts=")) {
            const value = if (std.mem.indexOfScalar(u8, arg, '=')) |eq| arg[eq + 1 ..] else blk: {
                i += 1;
                if (i < args.len) break :blk args[i];
                try stderr.print("zntc: --allowed-hosts requires host names (e.g. a.example,.b.example)\n", .{});
                std.process.exit(1);
            };
            var hosts = std.mem.tokenizeAny(u8, value, ", ");
            while (hosts.next()) |host| try opts.allowed_hosts_list.append(allocator, host);
        } else if (std.mem.eql(u8, arg, "--open")) {
            opts.serve_open = true;
        } else if (std.mem.eql(u8, arg, "--certfile")) {
            if (i + 1 < args.len) {
                i += 1;
                opts.serve_cert_path = args[i];
            } else {
                try stderr.print("zntc: --certfile requires a path argument\n", .{});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--keyfile")) {
            if (i + 1 < args.len) {
                i += 1;
                opts.serve_key_path = args[i];
            } else {
                try stderr.print("zntc: --keyfile requires a path argument\n", .{});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--proxy")) {
            if (i + 1 < args.len) {
                i += 1;
                const kv = args[i];
                if (std.mem.indexOf(u8, kv, "=")) |eq_pos| {
                    // host/port 추출 + scheme 기본 포트(https=443)는 ProxyRule.fromTarget 공유.
                    try opts.proxy_list.append(allocator, lib.server.DevServer.ProxyRule.fromTarget(kv[0..eq_pos], kv[eq_pos + 1 ..]));
                } else {
                    try stderr.print("zntc: --proxy requires PATH=TARGET format (e.g. /api=http://localhost:8080)\n", .{});
                    std.process.exit(1);
                }
            } else {
                try stderr.print("zntc: --proxy requires a PATH=TARGET argument\n", .{});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--splitting")) {
            opts.splitting = true;
        } else if (std.mem.eql(u8, arg, "--no-splitting")) {
            opts.splitting = false;
        } else if (std.mem.startsWith(u8, arg, "--css-names=")) {
            opts.css_names = arg["--css-names=".len..];
        } else if (std.mem.eql(u8, arg, "--preserve-modules")) {
            opts.preserve_modules = true;
        } else if (std.mem.startsWith(u8, arg, "--preserve-modules-root=")) {
            opts.preserve_modules_root = arg["--preserve-modules-root=".len..];
        } else if (std.mem.eql(u8, arg, "--inline-dynamic-imports")) {
            // Rollup `inlineDynamicImports` 호환 — dynamic import target 을 entry 에 인라인.
            opts.inline_dynamic_imports = true;
            opts.inline_dynamic_imports_explicit = true;
        } else if (std.mem.eql(u8, arg, "--no-inline-dynamic-imports")) {
            // 명시적으로 인라인 끄기. single-file output + dynamic import 와 함께면
            // 자동 승격이 막히고 명확한 에러로 분리 정책 (--splitting / --preserve-modules)
            // 선택을 요구.
            opts.inline_dynamic_imports = false;
            opts.inline_dynamic_imports_explicit = true;
        } else if (std.mem.startsWith(u8, arg, "--min-chunk-size=")) {
            opts.min_chunk_size = std.fmt.parseInt(usize, arg["--min-chunk-size=".len..], 10) catch 0;
        } else if (std.mem.eql(u8, arg, "--external")) {
            if (i + 1 < args.len) {
                i += 1;
                if (args[i].len > 0) {
                    try opts.external_list.append(allocator, args[i]);
                }
            }
        } else if (std.mem.startsWith(u8, arg, "--external=")) {
            const val = arg["--external=".len..];
            if (val.len > 0) {
                try opts.external_list.append(allocator, val);
            }
        } else if (std.mem.startsWith(u8, arg, "--external:")) {
            // esbuild 호환: --external:react (콜론 형식)
            const val = arg["--external:".len..];
            if (val.len > 0) {
                try opts.external_list.append(allocator, val);
            }
        } else if (std.mem.eql(u8, arg, "--globals")) {
            // --globals react=React (다음 인자)
            if (i + 1 < args.len) {
                i += 1;
                try parseGlobalsArg(opts, allocator, args[i], stderr);
            }
        } else if (std.mem.startsWith(u8, arg, "--globals=")) {
            const val = arg["--globals=".len..];
            if (val.len > 0) try parseGlobalsArg(opts, allocator, val, stderr);
        } else if (std.mem.startsWith(u8, arg, "--conditions=")) {
            const val = arg["--conditions=".len..];
            // 쉼표로 분리된 조건 목록 (esbuild 호환: --conditions=production,development)
            var it = std.mem.splitScalar(u8, val, ',');
            while (it.next()) |cond| {
                if (cond.len > 0) try opts.conditions_list.append(allocator, cond);
            }
        } else if (std.mem.eql(u8, arg, "--platform=node")) {
            opts.platform = .node;
        } else if (std.mem.eql(u8, arg, "--platform=browser")) {
            opts.platform = .browser;
        } else if (std.mem.eql(u8, arg, "--platform=neutral")) {
            opts.platform = .neutral;
        } else if (std.mem.eql(u8, arg, "--platform=react-native") or std.mem.eql(u8, arg, "--platform=react_native")) {
            opts.platform = .react_native;
        } else if (std.mem.startsWith(u8, arg, "--rn-platform=")) {
            const val = arg["--rn-platform=".len..];
            opts.rn_platform = std.meta.stringToEnum(CliOptions.RnPlatform, val) orelse {
                try stderr.print("zntc: unknown --rn-platform '{s}' (expected: ios, android)\n", .{val});
                std.process.exit(1);
            };
        } else if (std.mem.startsWith(u8, arg, "--rn-version=") or std.mem.eql(u8, arg, "--rn-version")) {
            // `--rn-version=<spec>` 와 `--rn-version <spec>` 두 형식 모두 허용.
            const val = if (std.mem.startsWith(u8, arg, "--rn-version=")) arg["--rn-version=".len..] else blk: {
                i += 1;
                if (i >= args.len) {
                    try stderr.print("zntc: --rn-version requires a value (e.g. '>=0.74')\n", .{});
                    std.process.exit(1);
                }
                break :blk args[i];
            };
            // 파싱 시점에 검증 — 잘못된 스펙은 즉시 에러.
            if (lib.transformer.TransformOptions.compat.fromReactNativeVersionSpec(val) == null) {
                try stderr.print("zntc: invalid --rn-version '{s}' (expected e.g. '0.74', '>=0.74', '<=0.84', '==0.76')\n", .{val});
                std.process.exit(1);
            }
            opts.rn_version = val;
        } else if (std.mem.eql(u8, arg, "--disk-cache")) {
            // #4438 디스크 캐시 활성(기본 경로). --cache-dir 가 있으면 그쪽이 우선(순서 무관).
            if (opts.disk_cache_dir == null) opts.disk_cache_dir = "node_modules/.cache/zntc";
        } else if (std.mem.startsWith(u8, arg, "--cache-dir=") or std.mem.eql(u8, arg, "--cache-dir")) {
            // `--cache-dir=<path>` / `--cache-dir <path>`. 경로 지정 = 디스크 캐시 활성(+override).
            opts.disk_cache_dir = if (std.mem.startsWith(u8, arg, "--cache-dir=")) arg["--cache-dir=".len..] else blk: {
                i += 1;
                if (i >= args.len) {
                    try stderr.print("zntc: --cache-dir requires a value (a directory path)\n", .{});
                    std.process.exit(1);
                }
                break :blk args[i];
            };
        } else if (std.mem.eql(u8, arg, "--format=iife")) {
            opts.bundle_format = .iife;
            opts.bundle_format_explicit = true;
        } else if (std.mem.eql(u8, arg, "--format=umd")) {
            opts.bundle_format = .umd;
            opts.bundle_format_explicit = true;
        } else if (std.mem.eql(u8, arg, "--format=amd")) {
            opts.bundle_format = .amd;
            opts.bundle_format_explicit = true;
        } else if (std.mem.eql(u8, arg, "--experimental-decorators")) {
            opts.experimental_decorators = true;
        } else if (std.mem.eql(u8, arg, "--use-define-for-class-fields=false")) {
            opts.use_define_for_class_fields = false;
        } else if (std.mem.eql(u8, arg, "--use-define-for-class-fields=true")) {
            opts.use_define_for_class_fields = true;
        } else if (std.mem.eql(u8, arg, "--verbatim-module-syntax")) {
            opts.verbatim_module_syntax = true;
        } else if (std.mem.eql(u8, arg, "--verbatim-module-syntax=false")) {
            opts.verbatim_module_syntax = false;
        } else if (std.mem.startsWith(u8, arg, "--target=")) {
            const val = arg["--target=".len..];
            opts.target_explicit = true;
            // ES 타겟 먼저 시도 (es5, es2015, ..., esnext)
            if (std.meta.stringToEnum(compat.ESTarget, val)) |es| {
                opts.unsupported = compat.fromESTarget(es);
                opts.es_target = es;
            } else {
                // 엔진 버전 파싱 (chrome80,safari14,node16) — browserslist 쿼리 superset.
                opts.unsupported = compat.browserslistToUnsupported(val) orelse {
                    // `--target=node` 는 `--platform` 과 혼동한 사용이 압도적이다 (우리 README·
                    // 패키지 빌드 스크립트에도 있었다). 무엇으로 바꿔야 하는지 짚어 준다.
                    if (isPlatformNameConfusion(val)) {
                        try stderr.print(
                            "zntc: unknown target '{s}' — did you mean --platform={s}? --target is an ES version (es2020) or an engine version (node16, safari14)\n",
                            .{ val, val },
                        );
                    } else {
                        try stderr.print("zntc: unknown target '{s}'\n", .{val});
                    }
                    std.process.exit(1);
                };
            }
        } else if (std.mem.startsWith(u8, arg, "--browserslist=")) {
            const val = arg["--browserslist=".len..];
            opts.unsupported = compat.browserslistToUnsupported(val) orelse {
                try stderr.print(
                    "zntc: invalid --browserslist='{s}' (expected: 'chrome >= 87, firefox 78'; stat queries like 'defaults' / 'last 2 versions' require the JS wrapper)\n",
                    .{val},
                );
                std.process.exit(1);
            };
            opts.target_explicit = true;
        } else if (std.mem.eql(u8, arg, "--preserve-symlinks")) {
            opts.preserve_symlinks = true;
        } else if (std.mem.eql(u8, arg, "--resolve-symlink-siblings")) {
            opts.resolve_symlink_siblings = true;
        } else if (std.mem.eql(u8, arg, "--disable-hierarchical-lookup")) {
            opts.disable_hierarchical_lookup = true;
        } else if (std.mem.startsWith(u8, arg, "--alias:")) {
            // --alias:react=preact/compat (esbuild 호환)
            const kv = arg["--alias:".len..];
            if (std.mem.indexOf(u8, kv, "=")) |eq_pos| {
                try opts.alias_list.append(allocator, .{
                    .from = kv[0..eq_pos],
                    .to = kv[eq_pos + 1 ..],
                });
            } else {
                try stderr.print("zntc: --alias requires FROM=TO format: {s}\n", .{arg});
                std.process.exit(1);
            }
        } else if (std.mem.startsWith(u8, arg, "--external-alias:")) {
            // --external-alias:crypto=crypto-browserify (#4616)
            // rollup `output.paths` / webpack object-form `externals` 대응.
            // ⚠️ `--alias` 와 달리 해석은 건드리지 않는다 — external 로 확정된 지정자를
            // **방출할 때만** 다른 이름으로 쓴다.
            const kv = arg["--external-alias:".len..];
            if (std.mem.indexOf(u8, kv, "=")) |eq_pos| {
                const to = kv[eq_pos + 1 ..];
                if (!lib.bundler.types.isValidExternalAliasTarget(to)) {
                    try stderr.print(
                        "zntc: --external-alias target must be a non-empty specifier without quotes/backslashes: {s}\n",
                        .{arg},
                    );
                    std.process.exit(1);
                }
                try opts.external_alias_list.append(allocator, .{
                    .from = kv[0..eq_pos],
                    .to = to,
                });
            } else {
                try stderr.print("zntc: --external-alias requires FROM=TO format: {s}\n", .{arg});
                std.process.exit(1);
            }
        } else if (std.mem.startsWith(u8, arg, "--block-list=")) {
            try opts.block_list.append(allocator, arg["--block-list=".len..]);
        } else if (std.mem.startsWith(u8, arg, "--fallback:")) {
            // --fallback:crypto=crypto-browserify (webpack resolve.fallback 호환)
            // --fallback:fs=false → 빈 모듈
            const kv = arg["--fallback:".len..];
            if (std.mem.indexOf(u8, kv, "=")) |eq_pos| {
                const value = kv[eq_pos + 1 ..];
                try opts.fallback_list.append(allocator, .{
                    .from = kv[0..eq_pos],
                    .to = if (std.mem.eql(u8, value, "false")) null else value,
                });
            } else {
                try stderr.print("zntc: --fallback requires NAME=PATH or NAME=false: {s}\n", .{arg});
                std.process.exit(1);
            }
        } else if (std.mem.startsWith(u8, arg, "--public-path=")) {
            opts.public_path = arg["--public-path=".len..];
        } else if (std.mem.startsWith(u8, arg, "--banner:js=")) {
            opts.banner_js = arg["--banner:js=".len..];
        } else if (std.mem.startsWith(u8, arg, "--footer:js=")) {
            opts.footer_js = arg["--footer:js=".len..];
        } else if (std.mem.startsWith(u8, arg, "--intro:js=")) {
            opts.intro_js = arg["--intro:js=".len..];
        } else if (std.mem.startsWith(u8, arg, "--outro:js=")) {
            opts.outro_js = arg["--outro:js=".len..];
        } else if (std.mem.startsWith(u8, arg, "--global-name=")) {
            opts.global_name = arg["--global-name=".len..];
        } else if (std.mem.startsWith(u8, arg, "--out-extension:")) {
            // --out-extension:.js=.mjs (esbuild 호환)
            const kv = arg["--out-extension:".len..];
            if (std.mem.startsWith(u8, kv, ".js=")) {
                opts.out_extension_js = kv[".js=".len..];
            }
        } else if (std.mem.startsWith(u8, arg, "--source-root=")) {
            opts.source_root = arg["--source-root=".len..];
        } else if (std.mem.eql(u8, arg, "--sources-content=false")) {
            opts.sources_content = false;
        } else if (std.mem.startsWith(u8, arg, "--log-level=")) {
            const val = arg["--log-level=".len..];
            opts.log_level = std.meta.stringToEnum(CliOptions.LogLevel, val) orelse {
                try stderr.print("zntc: unknown log-level '{s}' (expected: silent, error, warning, info, debug, verbose)\n", .{val});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--charset=utf8")) {
            opts.charset_utf8 = true;
        } else if (std.mem.startsWith(u8, arg, "--entry-names=")) {
            opts.entry_names = arg["--entry-names=".len..];
        } else if (std.mem.startsWith(u8, arg, "--chunk-names=")) {
            opts.chunk_names = arg["--chunk-names=".len..];
        } else if (std.mem.startsWith(u8, arg, "--asset-names=")) {
            opts.asset_names = arg["--asset-names=".len..];
        } else if (std.mem.startsWith(u8, arg, "--asset-inline-limit=")) {
            const val = arg["--asset-inline-limit=".len..];
            opts.asset_inline_limit = std.fmt.parseInt(u32, val, 10) catch {
                try stderr.print("zntc: --asset-inline-limit requires a number (bytes): {s}\n", .{val});
                std.process.exit(1);
            };
        } else if (std.mem.startsWith(u8, arg, "--asset-registry=")) {
            opts.asset_registry = arg["--asset-registry=".len..];
        } else if (std.mem.eql(u8, arg, "--no-asset-registry")) {
            opts.asset_registry = null;
            opts.asset_registry_explicit_off = true;
        } else if (std.mem.startsWith(u8, arg, "--metafile=")) {
            opts.metafile_path = arg["--metafile=".len..];
        } else if (std.mem.eql(u8, arg, "--metafile")) {
            opts.metafile_path = "meta.json";
        } else if (std.mem.startsWith(u8, arg, "--mangle-report=")) {
            opts.mangle_report_path = arg["--mangle-report=".len..];
        } else if (std.mem.startsWith(u8, arg, "--mf-sign-key=")) {
            opts.mf_sign_key_path = arg["--mf-sign-key=".len..];
        } else if (std.mem.eql(u8, arg, "--analyze")) {
            opts.analyze = true;
        } else if (std.mem.eql(u8, arg, "--keep-names")) {
            opts.keep_names = true;
        } else if (std.mem.eql(u8, arg, "--shim-missing-exports")) {
            opts.shim_missing_exports = true;
        } else if (std.mem.startsWith(u8, arg, "--outbase=")) {
            // Compared with the real paths of the entries.
            const dir = arg["--outbase=".len..];
            opts.outbase = lib.bundler.fs.realpath(io, allocator, dir) catch dir;
        } else if (std.mem.eql(u8, arg, "--packages=external")) {
            opts.packages_external = true;
        } else if (std.mem.eql(u8, arg, "--allow-overwrite")) {
            opts.allow_overwrite = true;
        } else if (std.mem.startsWith(u8, arg, "--log-limit=")) {
            const val = arg["--log-limit=".len..];
            opts.log_limit = std.fmt.parseInt(u32, val, 10) catch {
                try stderr.print("zntc: --log-limit requires a number: {s}\n", .{val});
                std.process.exit(1);
            };
        } else if (std.mem.startsWith(u8, arg, "--line-limit=")) {
            const val = arg["--line-limit=".len..];
            opts.line_limit = std.fmt.parseInt(u32, val, 10) catch {
                try stderr.print("zntc: --line-limit requires a number: {s}\n", .{val});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--jsx-side-effects")) {
            opts.jsx_side_effects = true;
        } else if (std.mem.eql(u8, arg, "--ignore-annotations")) {
            opts.ignore_annotations = true;
        } else if (std.mem.startsWith(u8, arg, "--drop-labels=")) {
            const val = arg["--drop-labels=".len..];
            var label_iter = std.mem.splitScalar(u8, val, ',');
            while (label_iter.next()) |label| {
                if (label.len > 0) try opts.drop_labels_list.append(allocator, label);
            }
        } else if (std.mem.startsWith(u8, arg, "--pure:")) {
            const name = arg["--pure:".len..];
            if (name.len > 0) try opts.pure_list.append(allocator, name);
        } else if (std.mem.startsWith(u8, arg, "--tsconfig-raw=")) {
            opts.tsconfig_raw = arg["--tsconfig-raw=".len..];
        } else if (std.mem.startsWith(u8, arg, "--node-paths=")) {
            const val = arg["--node-paths=".len..];
            var path_iter = std.mem.splitScalar(u8, val, ',');
            while (path_iter.next()) |p| {
                if (p.len > 0) try opts.node_paths_list.append(allocator, p);
            }
        } else if (std.mem.startsWith(u8, arg, "--watch-delay=")) {
            const val = arg["--watch-delay=".len..];
            opts.watch_delay_ms = std.fmt.parseInt(u32, val, 10) catch {
                try stderr.print("zntc: --watch-delay requires a number (ms): {s}\n", .{val});
                std.process.exit(1);
            };
        } else if (std.mem.startsWith(u8, arg, "--watch-folder=")) {
            const raw = arg["--watch-folder=".len..];
            const abs = lib.server.watch_scan.resolveRoot(io, allocator, raw) catch {
                try stderr.print("zntc: cannot resolve --watch-folder path: {s}\n", .{raw});
                std.process.exit(1);
            };
            errdefer allocator.free(abs);
            try opts.watch_roots_list.append(allocator, abs);
        } else if (std.mem.startsWith(u8, arg, "--watch-include=")) {
            try opts.watch_include_list.append(allocator, arg["--watch-include=".len..]);
        } else if (std.mem.startsWith(u8, arg, "--watch-exclude=")) {
            try opts.watch_exclude_list.append(allocator, arg["--watch-exclude=".len..]);
        } else if (std.mem.eql(u8, arg, "--clean")) {
            opts.clean = true;
        } else if (std.mem.startsWith(u8, arg, "--jobs=")) {
            const val = arg["--jobs=".len..];
            opts.max_threads = std.fmt.parseInt(u32, val, 10) catch {
                try stderr.print("zntc: --jobs requires a number: {s}\n", .{val});
                std.process.exit(1);
            };
        } else if (std.mem.startsWith(u8, arg, "--inject:") or
            std.mem.startsWith(u8, arg, "--run-before-main=") or
            std.mem.startsWith(u8, arg, "--polyfill="))
        {
            // 경로 기반 옵션 공통 처리: 값 추출 → 절대 경로 변환 → 대상 리스트에 추가
            const sep_pos = if (std.mem.startsWith(u8, arg, "--inject:")) "--inject".len else std.mem.indexOfScalar(u8, arg, '=').?;
            const option_name = arg[0 .. sep_pos + 1];
            const raw_path = arg[sep_pos + 1 ..];
            const abs = lib.bundler.fs.realpath(io, allocator, raw_path) catch |err| blk: {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                // Keep missing polyfills as inputs. The bundler owns their
                // diagnostic and a watcher can recover once they appear.
                if (raw_path.len != 0 and std.mem.eql(u8, option_name, "--polyfill=")) {
                    if (std.fs.path.isAbsolute(raw_path)) break :blk try allocator.dupe(u8, raw_path);
                    const cwd = try lib.bundler.fs.realpath(io, allocator, ".");
                    defer allocator.free(cwd);
                    break :blk try std.fs.path.resolve(allocator, &.{ cwd, raw_path });
                }
                try stderr.print("zntc: cannot resolve {s} path: {s}\n", .{ option_name, raw_path });
                std.process.exit(1);
            };
            errdefer allocator.free(abs);
            const target_list = if (std.mem.startsWith(u8, arg, "--inject:"))
                &opts.inject_list
            else if (std.mem.startsWith(u8, arg, "--run-before-main="))
                &opts.run_before_main_list
            else
                &opts.polyfill_list;
            try target_list.append(allocator, abs);
        } else if (std.mem.startsWith(u8, arg, "--global-identifier=")) {
            const name = arg["--global-identifier=".len..];
            if (name.len > 0) {
                try opts.global_identifier_list.append(allocator, name);
            }
        } else if (std.mem.startsWith(u8, arg, "--legal-comments=")) {
            const val = arg["--legal-comments=".len..];
            opts.legal_comments = CliOptions.LegalCommentsEnum.fromString(val) orelse {
                try stderr.print("zntc: unknown legal-comments mode '{s}' (expected: none, inline, eof, linked, external)\n", .{val});
                std.process.exit(1);
            };
            opts.legal_comments_explicit = true;
        } else if (std.mem.startsWith(u8, arg, "--loader:")) {
            // --loader:.png=file (esbuild 호환) — 파싱은 cli/app.zig 와 공유.
            const kv = arg["--loader:".len..];
            const override = parseLoaderKeyValue(kv) catch |err| switch (err) {
                error.MissingEquals => {
                    try stderr.print("zntc: --loader requires .EXT=TYPE format: {s}\n", .{arg});
                    std.process.exit(1);
                },
                error.UnknownLoader => {
                    try stderr.print("zntc: unknown loader in '{s}' ({s})\n", .{ arg, loader_help });
                    std.process.exit(1);
                },
            };
            try opts.loader_list.append(allocator, override);
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try usage_cli.printUsage(stdout);
            return false;
        } else if (arg.len == 0) {
            // An empty argument (`zntc ""`, an unset shell variable) is neither
            // an input nor an option.
            try stderr.print("zntc: empty argument\n", .{});
            std.process.exit(1);
        } else if (arg[0] != '-' or (arg.len == 1 and arg[0] == '-')) {
            if (opts.input_file == null) {
                opts.input_file = arg;
            } else {
                try opts.extra_inputs.append(allocator, arg);
            }
        } else {
            try stderr.print("zntc: unknown option: {s}\n", .{arg});
            std.process.exit(1);
        }
    }
    return true;
}

pub fn parseCliArguments(args: []const []const u8, allocator: std.mem.Allocator, io: std.Io) !?CliOptions {
    var opts = try parseFrom(.{}, ".", args, allocator, io) orelse return null;
    if (args.len < 2 and opts.configured_entries.len == 0) {
        opts.deinit(allocator);
        var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
        try usage_cli.printUsage(&stdout.interface);
        return null;
    }
    return opts;
}

/// `defaults` holds where neither `zntc.config.json` in `config_dir` nor the command line says something else.
/// Without a folder no config is read.
pub fn parseFrom(defaults: CliOptions, config_dir: ?[]const u8, all_args: []const []const u8, allocator: std.mem.Allocator, io: std.Io) !?CliOptions {
    // 0.16: deprecatedWriter 제거. length-0 buffer = unbuffered (exit 전 flush 불필요).
    var stdout_state = std.Io.File.stdout().writerStreaming(io, &.{});
    const stdout = &stdout_state.interface;
    var stderr_state = std.Io.File.stderr().writerStreaming(io, &.{});
    const stderr = &stderr_state.interface;

    var opts = defaults;
    // zntc.config.json이 있으면 defaults를 그쪽으로 초기화. CLI 인자는 뒤에서
    // 파싱되며 이 값을 덮어쓴다 ("CLI > config" 우선순위).
    var config_args: []const []const u8 = &.{};
    if (config_dir) |dir| if (applyZntcConfigJson(&opts, io, allocator, dir, stderr)) |found| {
        config_args = found;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            try stderr.print("[zntc] zntc.config.json load failed: {}\n", .{err});
        },
    };

    // config 가 채운 배열 옵션 길이 스냅샷 — 아래 CLI 루프가 끝난 뒤 CLI > config
    // 우선순위로 머지하기 위함(배열은 CLI 가 비어있지 않으면 config 를 대체).
    var configured_len: [replaced_lists.len]usize = undefined;

    for ([_][]const []const u8{ config_args, all_args[1..] }, 0..) |args, round| {
        if (round == 1) inline for (replaced_lists, &configured_len) |name, *len| {
            len.* = @field(opts, name).items.len;
        };
        if (!try readArguments(&opts, args, allocator, io, stdout, stderr)) return null;
    }

    // --rn-version 은 react-native 를 뜻한다.
    const bundle_platform = if (opts.rn_version != null) .react_native else opts.platform;
    const output_name = opts.output_file orelse opts.out_extension_js orelse "";
    const named_format = lib.output_format.ofFile(lib.codegen.codegen.ModuleFormat, output_name);
    opts.format_decided = opts.bundle_format_explicit or named_format != null;
    if (!opts.bundle_format_explicit) {
        opts.module_format = named_format orelse opts.module_format;
        opts.bundle_format = lib.bundler.defaultFormat(bundle_platform, opts.splitting, opts.preserve_modules, output_name);
    }
    // A page refuses the platform itself.
    if (opts.is_bundle and !opts.for_page) if (lib.bundler.splittingConflict(bundle_platform, opts.bundle_format, opts.splitting, opts.preserve_modules, opts.dev)) |message| {
        try stderr.print("zntc: {s}\n", .{message});
        std.process.exit(1);
    };

    // #2209/#4595: single-file output 모드에서 dynamic import 는 인라인만이 유일한 처리다
    // (청크로 분리할 chunk graph 가 없다). 자동 승격 자체는 **Bundler.init(bundler.zig
    // applyPlatformPreset)이 단일 권위 지점**으로 수행한다 — CLI/NAPI/app 어느 프론트엔드로
    // 들어와도 동일하게 강제되도록 여기서 중복 승격하지 않는다(예전엔 CLI 만 승격해 NAPI 가
    // 누락됐던 #4595 의 원인). 여기서는 명시 `--no-inline-dynamic-imports` 만 조기 차단한다:
    // single-file + 명시 false 는 논리 모순(어떤 번들러도 처리 못 함)이라 친절한 에러로 분리
    // 정책(--splitting / --preserve-modules) 선택을 요구한다. dev 빌드는 production 과 같은 설정
    // 파일을 쓰므로 막지 않고 인라인한다.
    if (opts.is_bundle and !opts.splitting and !opts.preserve_modules and !opts.dev) {
        if (opts.inline_dynamic_imports_explicit and !opts.inline_dynamic_imports) {
            try stderr.print(
                "error: --no-inline-dynamic-imports requires --splitting or --preserve-modules in bundle mode\n",
                .{},
            );
            return error.InvalidArgs;
        }
    }

    // 자동 define:
    //   - `--bundle` + browser/react-native: esbuild 호환 — DOM/Metro 환경은 build-time 결정.
    //   - `--bundle` + `--minify-syntax`: Vite 호환 — 프로덕션 배포 의도 신호로 간주(#1552).
    // 트랜스파일 모드에서는 적용하지 않음. 사용자가 --define: 으로 명시 지정한 키는 덮어쓰지 않음.
    // Node 서버 번들에서 runtime NODE_ENV를 원하면 `--minify-syntax` 없이 `--bundle`만 쓰거나
    // `--define:process.env.NODE_ENV=process.env.NODE_ENV`로 identity 지정.
    if (opts.is_bundle and (opts.platform.isBrowserLike() or opts.minify_syntax)) {
        var has_node_env = false;
        var has_dev = false;
        for (opts.define_list.items) |d| {
            if (std.mem.eql(u8, d.key, "process.env.NODE_ENV")) has_node_env = true;
            if (std.mem.eql(u8, d.key, "__DEV__")) has_dev = true;
        }
        const is_dev = opts.dev or opts.is_serve or opts.watch;
        if (!has_node_env) {
            try opts.define_list.append(allocator, .{
                .key = "process.env.NODE_ENV",
                .value = if (is_dev) "\"development\"" else "\"production\"",
            });
        }
        // RN만: __DEV__를 자동 define (Metro 호환).
        if (!has_dev and opts.platform == .react_native) {
            try opts.define_list.append(allocator, .{
                .key = "__DEV__",
                .value = if (is_dev) "true" else "false",
            });
        }
    }

    // ─── CLI ↔ config 머지 우선순위 적용 (CONFIG.md / D099: CLI > config) ────────
    // 배열 옵션: CLI 가 하나라도 지정하면 config 분을 버린다(concat 금지).
    inline for (replaced_lists, configured_len) |name, len| mergeArrayReplace(&@field(opts, name), len);
    // 객체 옵션: 키 기준 last-wins — config(앞) 항목을 동일 키의 CLI(뒤) 항목이 override.
    dedupKeepLast(&opts.define_list, "key");
    dedupKeepLast(&opts.alias_list, "from");
    dedupKeepLast(&opts.external_alias_list, "from");
    dedupKeepLast(&opts.loader_list, "ext");
    dedupKeepLast(&opts.fallback_list, "from");
    dedupKeepLast(&opts.globals_list, "specifier");

    return opts;
}

const DefineEntry = lib.transformer.DefineEntry;

test {
    _ = config_flags;
    _ = page_options;
    _ = @import("options_test.zig");
}

// ─── --certfile / --keyfile parsing tests (#2538 4-2 PR-3b backfill) ────────

test "parseArgs: --certfile cert.pem 단독 parsing" {
    const args = [_][]const u8{ "zntc", "--certfile", "cert.pem" };
    var opts = (parseCliArguments(&args, std.testing.allocator, std.testing.io) catch return error.TestUnexpectedResult) orelse return error.TestUnexpectedResult;
    defer opts.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("cert.pem", opts.serve_cert_path.?);
    try std.testing.expectEqual(@as(?[]const u8, null), opts.serve_key_path);
}

test "parseArgs: --keyfile key.pem 단독 parsing" {
    const args = [_][]const u8{ "zntc", "--keyfile", "key.pem" };
    var opts = (parseCliArguments(&args, std.testing.allocator, std.testing.io) catch return error.TestUnexpectedResult) orelse return error.TestUnexpectedResult;
    defer opts.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?[]const u8, null), opts.serve_cert_path);
    try std.testing.expectEqualStrings("key.pem", opts.serve_key_path.?);
}

test "parseArgs: --certfile + --keyfile 같이" {
    const args = [_][]const u8{ "zntc", "--certfile", "/path/cert.pem", "--keyfile", "/path/key.pem" };
    var opts = (parseCliArguments(&args, std.testing.allocator, std.testing.io) catch return error.TestUnexpectedResult) orelse return error.TestUnexpectedResult;
    defer opts.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/path/cert.pem", opts.serve_cert_path.?);
    try std.testing.expectEqualStrings("/path/key.pem", opts.serve_key_path.?);
}

test "parseArgs: cert/key 미지정 시 둘 다 null (plain HTTP 기본)" {
    const args = [_][]const u8{ "zntc", "--serve", "--port", "8080" };
    var opts = (parseCliArguments(&args, std.testing.allocator, std.testing.io) catch return error.TestUnexpectedResult) orelse return error.TestUnexpectedResult;
    defer opts.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?[]const u8, null), opts.serve_cert_path);
    try std.testing.expectEqual(@as(?[]const u8, null), opts.serve_key_path);
}

test "parseArgs: --allowed-hosts takes a list in either form and adds up" {
    const args = [_][]const u8{ "zntc", "--serve", "--allowed-hosts=a.example,.b.example", "--allowed-hosts", "c.example", "dir" };
    var opts = (parseCliArguments(&args, std.testing.allocator, std.testing.io) catch return error.TestUnexpectedResult) orelse return error.TestUnexpectedResult;
    defer opts.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), opts.allowed_hosts_list.items.len);
    try std.testing.expectEqualStrings(".b.example", opts.allowed_hosts_list.items[1]);
    try std.testing.expectEqualStrings("c.example", opts.allowed_hosts_list.items[2]);
    try std.testing.expectEqualStrings("dir", opts.input_file.?);
}

test "parseArgs: --cache-dir <path> → disk_cache_dir (#4438)" {
    const args = [_][]const u8{ "zntc", "--bundle", "--cache-dir", "/tmp/zc", "a.ts" };
    var opts = (parseCliArguments(&args, std.testing.allocator, std.testing.io) catch return error.TestUnexpectedResult) orelse return error.TestUnexpectedResult;
    defer opts.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/tmp/zc", opts.disk_cache_dir.?);
}

test "parseArgs: --disk-cache → 기본 경로 node_modules/.cache/zntc (#4438)" {
    const args = [_][]const u8{ "zntc", "--bundle", "--disk-cache", "a.ts" };
    var opts = (parseCliArguments(&args, std.testing.allocator, std.testing.io) catch return error.TestUnexpectedResult) orelse return error.TestUnexpectedResult;
    defer opts.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("node_modules/.cache/zntc", opts.disk_cache_dir.?);
}

test "parseArgs: --cache-dir 가 --disk-cache 보다 우선 (순서 무관) (#4438)" {
    const a1 = [_][]const u8{ "zntc", "--bundle", "--disk-cache", "--cache-dir", "/x", "a.ts" };
    var o1 = (parseCliArguments(&a1, std.testing.allocator, std.testing.io) catch return error.TestUnexpectedResult) orelse return error.TestUnexpectedResult;
    defer o1.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/x", o1.disk_cache_dir.?);
    const a2 = [_][]const u8{ "zntc", "--bundle", "--cache-dir", "/y", "--disk-cache", "a.ts" };
    var o2 = (parseCliArguments(&a2, std.testing.allocator, std.testing.io) catch return error.TestUnexpectedResult) orelse return error.TestUnexpectedResult;
    defer o2.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/y", o2.disk_cache_dir.?);
}
