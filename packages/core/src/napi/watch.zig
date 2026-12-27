const std = @import("std");
const zntc_lib = @import("zntc_lib");

const bundler_mod = zntc_lib.bundler;
const publication = bundler_mod.publication;
const error_report = bundler_mod.report;
const Errors = error_report.Errors;
const watch_scan = zntc_lib.server.watch_scan;
const ChangeFeed = zntc_lib.server.change_feed.ChangeFeed;
const profile_mod = zntc_lib.profile;
const BundleOptions = bundler_mod.BundleOptions;
const SourceMap = zntc_lib.codegen.sourcemap;
const types_mod = zntc_lib.bundler.types;
const common = @import("common.zig");
const options_mod = @import("options.zig");
const plugin_bridge = @import("plugin_bridge.zig");
const c = common.c;

const native_alloc = common.nativeAlloc();

/// 0.16: std.time.Timer 제거 → Io.Timestamp(awake 단조시계) 기반 경과시간 측정.
/// profile/debug 로깅용 (정밀도 비요구). start 시 io 캡처 → read() 가 io 불필요.
const IoTimer = struct {
    io: std.Io,
    start_ns: i128,
    fn start(io: std.Io) IoTimer {
        return .{ .io = io, .start_ns = std.Io.Timestamp.now(io, .awake).toNanoseconds() };
    }
    fn read(self: *const IoTimer) u64 {
        const now = std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
        return @intCast(@max(0, now - self.start_ns));
    }
};

const throwError = common.throwError;
const unwrapNapi = common.unwrapNapi;
const getStringArg = common.getStringArg;
const getNamedProperty = common.getNamedProperty;
const getObjectBool = common.getObjectBool;
const getObjectUint32 = common.getObjectUint32;
const getObjectStringArray = common.getObjectStringArray;
const watch_config = zntc_lib.server.watch_config;
const freeOptionsTypedSlices = options_mod.freeOptionsTypedSlices;
const NapiPlugin = plugin_bridge.NapiPlugin;
const Plugin = bundler_mod.plugin.Plugin;
const NapiManualChunksResolver = plugin_bridge.NapiManualChunksResolver;
const installManualChunksResolver = plugin_bridge.installManualChunksResolver;

/// 첫 이벤트 이후 정적(idle) 구간 — 연속 저장 병합 윈도우. **기본 16ms** (RN 8092 모듈 dev HMR
/// 실측: warm rebuild ~145ms 중 이 idle 대기가 ~50ms=1위). JS `watchDelay` / CLI `--watch-delay` 로
/// override — burst 저장이 빈번하거나 macOS kqueue 후속 NOTE_WRITE 가 늦게(~25ms) 와 더블-rebuild 가
/// 보이면 `--watch-delay=30~50` 으로 올린다. 0 이면 즉시 rebuild(저지연, 병합 없음).
const watch_debounce_ms: u32 = 16;

// ─── watch() 비동기 (콜백 기반) ───

const WatchAsyncData = struct {
    /// The JS CLI owns its stdout, post-processing and atomic output preflight.
    cli_result: bool = false,
    // Only one CLI delivery in flight. JS reports actual writes, including
    // any successful prefix of a failed publication, before folder rescan.
    cli_done: std.Io.Event = .unset,
    cli_pending: ?bundler_mod.BundleResult = null,
    cli_elapsed_ms: u32 = 0,
    cli_writes: []const []const u8 = &.{},
    cli_retry: bool = false,
    env: c.napi_env,
    // 소유된 옵션 (워커 스레드에서 유효해야 하므로 복사)
    options: BundleOptions,
    config_source: ?watch_config.Source = null,
    // options 가 parseBuildOptions 결과로 채워졌는지. 에러 경로에서 undefined-options 의
    // freeOptionsTypedSlices 크래시를 막는 가드 (#4277).
    options_set: bool = false,
    owned_strings: std.ArrayList([]const u8),
    owned_string_arrays: std.ArrayList([]const []const u8),
    // NAPI 플러그인 (JS 콜백 기반)
    napi_plugins: std.ArrayList(*NapiPlugin),
    zig_plugins: std.ArrayList(Plugin),
    // manualChunks JS resolver — 소유 (deinit 시 TSFN release)
    napi_manual_chunks: ?*NapiManualChunksResolver = null,
    // Watch-specific
    ready_tsfn: c.napi_threadsafe_function,
    rebuild_tsfn: c.napi_threadsafe_function,
    stop_flag: std.atomic.Value(bool),
    /// worker 가 더는 출력을 쓰지 않는다는 신호. worker 가 종료 직전(또는 stop() 때문에 결과를
    /// 버리기로 했을 때) `set`, `napiWatchStop` 가 ≤5s wait.
    stop_complete: std.Io.Event = .unset,
    /// async_data 수명 refcount. 보유자: (1) `napiWatch`→`napiWatchStop`(stop 측), (2) worker.
    /// 마지막 `unref` 가 실제 free(`deinit`)한다.
    ///
    /// #3794 회귀 fix(UAF). 예전엔 worker 가 `stop_complete.set()` 직후 `destroy(self)` 로
    /// async_data(=stop_complete Event 포함)를 해제했는데, main 의 `Event.waitTimeout` 은
    /// futex wake 후 `@atomicLoad(*event)` 로 **재read**(spurious-wakeup 판별)하므로 freed
    /// Event 재read = UAF. 다세션·동시부하(esbuild/rolldown)에서 freed slot 재사용 시
    /// `enum(u32)` 가 0/1/2 아닌 값으로 읽혀 segfault(safe: `reached unreachable`).
    /// refcount 로 "worker self-free + stop 의 free" 중 마지막에만 실제 free → 재read 안전.
    /// worker 가 먼저 종료(init 에러 등)해도 stop 의 ref 가 살아있어 stop 의 unwrap·wait 안전.
    refs: std.atomic.Value(usize) = .init(1),
    /// Metro watchFolders 호환. 그래프 밖 감시 루트(절대/상대 경로).
    watch_roots: []const []const u8 = &.{},
    /// watch_roots 스캔 시 포함할 파일 glob (루트 기준 상대).
    watch_include: []const []const u8 = &.{},
    /// watch_roots 스캔 시 제외할 파일 glob (루트 기준 상대).
    watch_exclude: []const []const u8 = &.{},

    /// Lazy sourcemap 캐시 (Issue #1727 Phase B). 구조는 rspack `MappedAssetsCache`
    /// 와 동형 — chunk-level / version-based invalidation 같은 확장은 이 struct 안으로 수용.
    sm_cache: LazySourceMapCache = .{},

    /// `.map` 파일을 디스크에 기록할지 여부. bungae 등 lazy 엔드포인트를 갖춘 dev 서버는
    /// false 로 보내 rebuild 경로의 디스크 I/O 를 완전히 제거할 수 있다. CLI 빌드는
    /// 기본 true 유지.
    emit_disk_sourcemap: bool = true,
    allow_overwrite: bool = false,
    has_outfile: bool = false,
    protected_inputs: []const []const u8 = &.{},
    // The JS loader owns reloading these paths, including future candidates.
    restart_inputs: []const []const u8 = &.{},

    /// watch 디바운스(ms) — 첫 이벤트 후 idle 대기 윈도우(연속 저장 병합). JS `watchDelay`
    /// 옵션으로 override(기본 `watch_debounce_ms`=16). 0 이면 디바운스 없이 즉시 rebuild.
    debounce_ms: u32 = watch_debounce_ms,

    /// #4079 PR-2 — `requestLazySeed(path)` 로 런타임에 누적되는 force-parse 경로 집합
    /// (각 string 은 native_alloc owned dupe). main thread(NAPI 콜백)와 worker thread 가
    /// 공유하므로 `lazy_force_mutex` 로 직렬화. worker 는 매 rebuild 직전 스냅샷해
    /// `lazy_force_parse` 로 주입 — dev 서버가 요청한 동적 라우트를 watch
    /// 그래프에서 force-parse·감시하게 한다(dev materialize).
    lazy_force_mutex: zntc_lib.util.SpinLock = .{},
    lazy_force_accum: std.ArrayList([]const u8) = .empty,
    /// 파일 변경 없이도 rebuild 를 트리거하는 신호 — requestLazySeed 가 set, worker loop 가
    /// poll tick(≤200ms)에서 swap-검사. 별도 wakeup fd 불필요(timeout poll 재사용).
    lazy_force_dirty: std.atomic.Value(bool) = .init(false),

    fn clearDelivery(self: *WatchAsyncData) void {
        for (self.cli_writes) |path| native_alloc.free(path);
        self.cli_writes = &.{};
        if (self.cli_pending) |pending| pending.deinit(native_alloc);
        self.cli_pending = null;
    }

    fn beginDelivery(self: *WatchAsyncData, result: *bundler_mod.BundleResult, timer: IoTimer) *WatchAsyncData {
        self.ref();
        self.cli_pending = result.*;
        self.cli_elapsed_ms = @intCast(timer.read() / std.time.ns_per_ms);
        self.cli_retry = true;
        result.* = .{ .output = "", .diagnostics = null };
        return self;
    }

    fn finishDelivery(self: *WatchAsyncData) void {
        self.cli_done.set(common.io());
        self.unref();
    }

    /// Whether the CLI has published the result.
    fn awaitDelivery(self: *WatchAsyncData, feed: *ChangeFeed) bool {
        const io = common.io();
        while (!self.cli_done.isSet()) {
            // stop() runs on the JS thread. Leave cleanup to the last ref
            // if teardown races the callback instead of blocking that thread.
            if (self.stop_flag.load(.acquire)) return false;
            self.cli_done.waitTimeout(io, .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(100), .clock = .awake } }) catch continue;
        }
        self.cli_done.reset();
        defer self.clearDelivery();
        for (self.cli_writes) |path| {
            feed.outputs.record(io, path);
            if (!feed.tracked.contains(path)) continue;
            // Drop existing folder-only destinations. Graph inputs win.
            for (self.cli_pending.?.module_paths orelse &.{}) |input| {
                if (std.mem.eql(u8, path, input)) break;
            } else feed.tracked.removePath(path);
        }
        return !self.cli_retry;
    }

    /// stop() 때문에 플러그인의 답 없이 끝난 빌드가 있다. 그 결과는 쓰지도 알리지도 않는다.
    fn interrupted(self: *const WatchAsyncData) bool {
        for (self.napi_plugins.items) |plugin| if (plugin.interrupt.happened.load(.acquire)) return true;
        const chunks = self.napi_manual_chunks orelse return false;
        return chunks.interrupt.happened.load(.acquire);
    }

    fn ref(self: *WatchAsyncData) void {
        _ = self.refs.fetchAdd(1, .acq_rel);
    }
    /// 마지막 ref 해제 시에만 실제 free(`deinit`). worker 와 stop 이 각각 보유한 ref 를
    /// 내려, 둘 중 나중 호출자가 free → stop 의 waitTimeout 재read 가 항상 살아있는
    /// stop_complete 를 본다(UAF 제거).
    fn unref(self: *WatchAsyncData) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.deinit();
    }

    /// 실제 자원 + 구조체 free. 직접 호출 금지 — `unref` 의 마지막 감소에서만 호출된다.
    fn deinit(self: *WatchAsyncData) void {
        // 소유된 문자열 해제
        for (self.owned_strings.items) |s| native_alloc.free(s);
        self.owned_strings.deinit(native_alloc);
        // 배열 컨테이너 해제 (내부 문자열은 owned_strings에서 이미 해제됨)
        for (self.owned_string_arrays.items) |arr| native_alloc.free(arr);
        self.owned_string_arrays.deinit(native_alloc);
        // typed slices (define/module_specifier_map/alias) — native_alloc 소유, 명시 free (#2396).
        // 에러 경로(worker 미기동)에선 options 가 미할당일 수 있어 가드 (#4277).
        if (self.options_set) freeOptionsTypedSlices(&self.options);
        // NAPI 플러그인 해제
        for (self.napi_plugins.items) |np| np.deinit();
        self.napi_plugins.deinit(native_alloc);
        self.zig_plugins.deinit(native_alloc);
        if (self.napi_manual_chunks) |mc| mc.deinit();
        self.clearDelivery();
        self.sm_cache.deinit(native_alloc);
        // #4079 PR-2 — requestLazySeed 누적 force-parse 경로(owned dupe)와 컨테이너 해제.
        for (self.lazy_force_accum.items) |s| native_alloc.free(s);
        self.lazy_force_accum.deinit(native_alloc);
        native_alloc.destroy(self);
    }
};

/// Handle-scoped lazy sourcemap 캐시 (Issue #1727 Phase B).
///
/// rebuild 마다 bundler 가 이관한 `SourceMapBuilder` 들을 보관해 dev server 가
/// `/bundle.js.map` / `/hmr-map/:moduleId` 요청을 받으면 NAPI getter 로 JSON 을 즉석
/// 생성. HMR 경로에서 VLQ encode 29ms 를 경로 밖으로 빼낸다. rebuild (worker thread) 와
/// getter (NAPI main thread) 가 동시에 접근할 수 있어 `mutex` 로 직렬화 — builder.buf
/// 가 재사용 버퍼이므로 동시 `generateJSON` 호출도 racy.
///
/// rspack `MappedAssetsCache(FxDashMap)` 과 동형 구조. 향후 chunk-level sourcemap
/// (code splitting + HMR 조합) 이나 version-based invalidation 같은 확장은 이 struct
/// 안으로 수용하기 위해 sub-struct 로 분리.
const LazySourceMapCache = struct {
    /// 최신 rebuild 의 번들 레벨 sourcemap builder. null 이면 lazy 비활성 상태거나 초기
    /// 빌드 실패.
    bundle: ?*SourceMap.SourceMapBuilder = null,
    /// 최신 rebuild 의 모듈 id → per-module sourcemap builder. key/value 모두 caller 가
    /// 전달한 allocator 소유 — `deinit` / `clear` 가 정리한다.
    modules: std.StringHashMapUnmanaged(*SourceMap.SourceMapBuilder) = .empty,
    /// swap / getter 호출을 직렬화.
    mutex: zntc_lib.util.SpinLock = .{},

    /// 현재 캐시된 bundle + module builder 들을 모두 free + 맵 clear. 내부에서 lock
    /// 하지 않으므로 caller 가 `mutex` 를 이미 잡았거나 (stop 경로처럼) 동시 접근이
    /// 없음을 보장해야 한다.
    fn clearModules(self: *LazySourceMapCache, allocator: std.mem.Allocator) void {
        var it = self.modules.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.destroy(allocator);
        }
        self.modules.clearRetainingCapacity();
    }

    fn clear(self: *LazySourceMapCache, allocator: std.mem.Allocator) void {
        if (self.bundle) |sm| sm.destroy(allocator);
        self.bundle = null;
        self.clearModules(allocator);
    }

    /// rebuild 완료 후 builder 들을 swap. 이전 builder 는 free. **내부에서 `mutex` 를
    /// 직접 acquire** — caller 는 추가 lock 불필요.
    ///
    /// Dev HMR rebuild 는 full bundle output 을 생략할 수 있어 `new_bundle == null`
    /// 로 들어온다. 이때 기존 full-bundle sourcemap 을 지우면 `/index.map` 이 첫 HMR
    /// 이후 404 가 되므로, null 은 "bundle map unchanged" 로 처리하고 module map 만
    /// 최신 rebuild 결과로 교체한다.
    ///
    /// Side effect: `module_codes` 의 각 엔트리 `.sm_builder` 를 null 로 되돌린다
    /// (소유권 이전). 이후 `ModuleDevCode.freeAll` 이 double-free 없이 나머지 필드만 정리.
    fn swap(
        self: *LazySourceMapCache,
        allocator: std.mem.Allocator,
        new_bundle: ?*SourceMap.SourceMapBuilder,
        module_codes: []types_mod.ModuleDevCode,
    ) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (new_bundle) |sm| {
            if (self.bundle) |old| old.destroy(allocator);
            self.bundle = sm;
        }
        self.clearModules(allocator);
        for (module_codes) |*mc| {
            const builder = mc.sm_builder orelse continue;
            const id_copy = allocator.dupe(u8, mc.id) catch {
                builder.destroy(allocator);
                mc.sm_builder = null;
                continue;
            };
            self.modules.put(allocator, id_copy, builder) catch {
                allocator.free(id_copy);
                builder.destroy(allocator);
                mc.sm_builder = null;
                continue;
            };
            mc.sm_builder = null;
        }
    }

    /// 최종 정리 — clear 후 map 자체도 deinit.
    fn deinit(self: *LazySourceMapCache, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.modules.deinit(allocator);
    }
};

/// onReady 콜백에 전달할 이벤트 데이터
const WatchReadyEvent = struct {
    cli: ?*WatchAsyncData = null,
    blocked: bool = false,
    /// Why nothing was published, when `blocked`.
    error_msg: ?[]const u8 = null,
    output_error: ?anyerror = null,
    files: usize,
    bytes: usize,
    /// #3796 — initial 빌드의 output 파일 path 목록. caller (`runServe`) 가 outdir scan 없이
    /// 정확한 outputFiles 정보를 받아 `appDev.publishBundleCss` 호출 가능. contents 는
    /// 메모리 비용 큼 + caller 가 보통 path 만 본다 (`inject.ts` 의 `isCssFile(file.path)` 만
    /// 검사) — path 만 노출. null 이면 outputs 없음 (단일 파일 빌드 등).
    outputs: ?[]const []const u8 = null,
    /// #3799 root-cause — initial bundle() 이 success 반환 + diagnostics 에 error severity
    /// (missing import 등 placeholder 처리된 partial build). 이전엔 worker 종료 — 잘못된 design.
    /// `success` 는 watch lifecycle 자체에 보존, errors 는 별도 노출. consumer (runServe) 가
    /// reportError 호출.
    errors: Errors = .{},
    /// D105 PR-B-1: lazy 빌드의 미파싱 seed 절대경로 목록(`result.lazy_seed_paths` 소유권 이관).
    /// onReady 이벤트가 `lazySeeds: [{pathHash, path}]` 로 노출 → JS dev 서버 lazy 라우팅의 토대.
    /// null/빈 = lazy 아님. (rebuild 시 seed 변경 갱신은 PR-B-2 범위 — onReady 만 노출.)
    lazy_seeds: ?[]const []const u8 = null,
    /// (#4675) 모듈 그래프에 들어온 CSS 소스 경로(절대). dev 서버가 plain `.css` 에
    /// `<link>` 를 걸 때 쓴다 — **import 된 것만** 담기므로 쓰이지 않는 CSS 가 페이지에
    /// 적용되지 않는다. `outputs`(산출물)와 달리 이건 **입력** 목록이다.
    css_modules: ?[]const []const u8 = null,
    chunk_styles: []const ChunkStyles = &.{},

    fn deinit(self: *WatchReadyEvent, allocator: std.mem.Allocator) void {
        ChunkStyles.freeAll(allocator, self.chunk_styles);
        if (self.cli) |cli| cli.finishDelivery();
        if (self.error_msg) |msg| allocator.free(msg);
        if (self.css_modules) |paths| {
            for (paths) |p| allocator.free(p);
            allocator.free(paths);
        }
        if (self.outputs) |paths| {
            for (paths) |p| allocator.free(p);
            allocator.free(paths);
        }
        if (self.lazy_seeds) |paths| {
            for (paths) |p| allocator.free(p);
            allocator.free(paths);
        }
        self.errors.deinit(allocator);
        allocator.destroy(self);
    }
};

/// HMR rebuild phase 별 소요시간 (밀리초). Issue #1223 관측성.
///
/// 기본 phase (`detect_ms`/`graph_ms`/`link_ms`/`shake_ms`/`emit_ms`/`delta_ms`/`total_ms`)
/// 는 profile 비활성 상태에서도 항상 측정 (bundler `BundleTimings` 기반 — 가벼움).
///
/// Sub-phase (`scan_ms`/`parse_ms`/`resolve_ms`/`semantic_ms`/`transform_ms`/`codegen_ms`/
/// `metadata_ms`) 는 `ZNTC_PROFILE=<cat>` / `BUNGAE_HMR_PROFILE=1` / `BundleOptions.profile`
/// 활성 상태에서만 의미있는 값. 비활성 시 모두 0.
///
/// 이름 매핑 이력: 2026-04-22 이전의 `parse_ms` / `semantic_ms` 는 실제로는 `graph_ns` /
/// `link+shake` 를 담았던 레거시 이름이었다. 이름=의미 일치를 위해 기본 phase 에서
/// `parse_ms`/`semantic_ms` 를 제거하고 `graph_ms`/`link_ms`/`shake_ms` 로 분리.
/// Sub-phase 의 `parse_ms`/`semantic_ms` 는 이제 진짜 parser/analyzer 시간을 의미.
///
/// Sub-phase 필드는 `profile.Category` enum 과 1:1 매핑. Category 에 phase 추가 시
/// 동기화 위치: (1) 이 struct, (2) `fields[]` 배열 (rebuild 이벤트 변환), (3) phase_durations
/// 초기화, (4) `packages/core/index.ts` TS 타입, (5) docs/HMR.md / docs/DEBUG.md.
const PhaseDurations = struct {
    // ── 기본 phase (항상 측정) ──
    detect_ms: f64 = 0,
    graph_ms: f64 = 0,
    link_ms: f64 = 0,
    shake_ms: f64 = 0,
    emit_ms: f64 = 0,
    delta_ms: f64 = 0,
    total_ms: f64 = 0,

    // ── Sub-phase (ZNTC_PROFILE=<cat> 활성 시에만 값 기록) ──
    scan_ms: f64 = 0,
    parse_ms: f64 = 0,
    resolve_ms: f64 = 0,
    semantic_ms: f64 = 0,
    transform_ms: f64 = 0,
    codegen_ms: f64 = 0,
    metadata_ms: f64 = 0,

    // ── Graph sub-phase (graph 내부 분해) ──
    graph_build_ms: f64 = 0,
    graph_worker_ms: f64 = 0,
    graph_discover_ms: f64 = 0,
    graph_finalize_ms: f64 = 0,

    // ── Emit sub-phase (emit 내부 분해) ──
    emit_polyfill_ms: f64 = 0,
    emit_refresh_ms: f64 = 0,
    emit_output_ms: f64 = 0,
    emit_metafile_ms: f64 = 0,
    emit_css_ms: f64 = 0,

    // ── emit_output 내부 분해 (emitter.emitWithTreeShaking) ──
    emit_prelude_ms: f64 = 0,
    emit_module_pass_ms: f64 = 0,
    emit_concat_ms: f64 = 0,
    emit_sourcemap_finalize_ms: f64 = 0,

    // ── Link sub-phase (RFC #3940 Sub-PR-L.0e — Lifecycle redesign 의 link 영역 측정) ──
    // link_compute_renames 가 lodash 측정에서 50ms — RFC #3940 의 SymbolID 패턴 적용 후
    // RenameTable 측정 baseline.
    link_build_export_map_ms: f64 = 0,
    link_resolve_imports_ms: f64 = 0,
    link_compute_renames_ms: f64 = 0,
    link_populate_re_export_aliases_ms: f64 = 0,
    link_populate_import_symbols_ms: f64 = 0,
    link_populate_namespace_accesses_ms: f64 = 0,
};

/// onRebuild 콜백에 전달할 이벤트 데이터
const WatchRebuildEvent = struct {
    cli: ?*WatchAsyncData = null,
    output_error: ?anyerror = null,
    success: bool,
    // 성공 시
    changed: ?[]const []const u8 = null,
    graph_changed: bool = false,
    updates: ?[]const bundler_mod.BundleResult.ModuleDevCode = null,
    bytes: usize = 0,
    phase_durations: ?PhaseDurations = null,
    /// 증분 그래프에서 재파싱된 모듈 수 (Issue #1223 Phase 2).
    reparsed_modules: ?usize = null,
    // 실패 시
    error_msg: ?[]const u8 = null,
    /// #3799 — bundler diagnostics 의 multi-error 보존. `@errorName(err)` 단일 문자열
    /// (`error_msg`) 와 달리 file path + message 둘 다 보존. caller (broadcastRebuildEvent)
    /// 가 우선 사용, 없으면 error_msg fallback.
    errors: Errors = .{},
    /// D105 PR-C-1: rebuild 의 lazy seed 절대경로 목록(`rebuild_result.lazy_seed_paths` 소유권 이관).
    /// onRebuild 이벤트가 `lazySeeds: [{pathHash, path}]` 로 노출 → dev 서버가 rebuild 중 새로
    /// 추가/제거된 동적 import seed 집합을 갱신(onReady 한정이던 PR-B-1 의 확장). onReady 와
    /// 동일 빌더(common.buildLazySeedsJs)라 pathHash 공식 단일 소스.
    lazy_seeds: ?[]const []const u8 = null,
    /// (#4660) 이번 rebuild 가 낸 **asset 산출물 경로**(CSS bundle 등, outdir 상대).
    /// dev 서버가 `<link rel="stylesheet">` 를 맞추는 데 쓴다. outdir 을 통째로 스캔하면
    /// dev 서빙용으로 미러된 **소스 CSS** 까지 잡혀 링크가 중복되므로, 번들러가 실제로
    /// 낸 목록을 그대로 전달한다.
    paths: ?[]const []const u8 = null,
    // A recovery also carries primary paths so lazy routes can find the entry.
    primary_count: usize = 0,
    /// (#4675) ready 이벤트의 `css_modules` 와 같은 의미 — 이번 rebuild 기준 목록.
    /// JS 가 새로 import 한 CSS 에도 링크를 걸 수 있게 매 rebuild 마다 실어 보낸다.
    css_modules: ?[]const []const u8 = null,
    chunk_styles: []const ChunkStyles = &.{},

    fn deinit(self: *WatchRebuildEvent) void {
        ChunkStyles.freeAll(native_alloc, self.chunk_styles);
        if (self.cli) |cli| cli.finishDelivery();
        if (self.css_modules) |cm| {
            for (cm) |s| native_alloc.free(s);
            native_alloc.free(cm);
        }
        if (self.paths) |as| {
            for (as) |s| native_alloc.free(s);
            native_alloc.free(as);
        }
        if (self.changed) |ch| {
            for (ch) |s| native_alloc.free(s);
            native_alloc.free(ch);
        }
        if (self.updates) |upd| bundler_mod.BundleResult.ModuleDevCode.freeAll(upd, native_alloc);
        if (self.error_msg) |msg| native_alloc.free(msg);
        self.errors.deinit(native_alloc);
        if (self.lazy_seeds) |paths| {
            for (paths) |p| native_alloc.free(p);
            native_alloc.free(paths);
        }
        native_alloc.destroy(self);
    }
};

/// A polyfill named in the options that could not be read. Borrowed from the options.
fn unreadablePolyfill(opts: *const BundleOptions, result: *const bundler_mod.BundleResult) ?[]const u8 {
    if (opts.polyfills.len == 0) return null;
    for (result.getDiagnostics()) |d| {
        if (!d.blocks_output or d.code != .read_error) continue;
        for (opts.polyfills) |path| if (std.mem.eql(u8, d.file_path, path)) return path;
    }
    return null;
}

/// Transfer the complete result only for the JS CLI. The worker has already
/// synchronized subscriptions before the callback can consume its payload.
fn sendCliResult(env: c.napi_env, callback: c.napi_value, data: *WatchAsyncData) void {
    const result = &data.cli_pending.?;
    const value = @import("result.zig").buildResultToJS(env, result);
    var receiver: c.napi_value = undefined;
    _ = c.napi_get_undefined(env, &receiver);
    var args = [_]c.napi_value{value orelse receiver};
    if (value != null) common.setUint32Prop(env, value, "elapsedMs", data.cli_elapsed_ms);
    var receipt: c.napi_value = undefined;
    if (c.napi_call_function(env, receiver, callback, 1, &args, &receipt) != c.napi_ok) return;
    data.cli_retry = getObjectBool(env, receipt, "retry", true);
    if (data.watch_roots.len != 0)
        data.cli_writes = getObjectStringArray(env, receipt, "written", native_alloc) orelse &.{};
}

/// onReady TSFN 콜백 — 메인 스레드에서 실행
fn watchReadyTsfn(env: c.napi_env, js_func: c.napi_value, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
    const event: *WatchReadyEvent = @ptrCast(@alignCast(data.?));
    defer event.deinit(native_alloc);

    if (js_func == null) return;
    if (event.cli) |cli| return sendCliResult(env, js_func, cli);

    // {files: N, bytes: N, outputs?: string[]} 객체 생성
    var js_event: c.napi_value = undefined;
    if (c.napi_create_object(env, &js_event) != c.napi_ok) return;

    var js_files: c.napi_value = undefined;
    _ = c.napi_create_int64(env, @intCast(event.files), &js_files);
    _ = c.napi_set_named_property(env, js_event, "files", js_files);

    var js_bytes: c.napi_value = undefined;
    _ = c.napi_create_int64(env, @intCast(event.bytes), &js_bytes);
    _ = c.napi_set_named_property(env, js_event, "bytes", js_bytes);

    if (event.blocked) {
        var blocked: c.napi_value = undefined;
        _ = c.napi_get_boolean(env, true, &blocked);
        _ = c.napi_set_named_property(env, js_event, "hasBlockingErrors", blocked);
    }
    if (event.output_error) |err| common.setStringProp(env, js_event, "outputError", @errorName(err));
    if (event.error_msg) |msg| common.setStringProp(env, js_event, "error", msg);

    // #3796 — outputs: Array<string> (initial 빌드의 output 파일 path 목록).
    if (event.outputs) |paths| setStringArrayProp(env, js_event, "outputs", paths);

    // D105 PR-B-1: lazySeeds: Array<{pathHash, path}> — lazy 빌드일 때만. build() 결과와
    // 동일 빌더(common.buildLazySeedsJs)라 pathHash 공식 단일 소스.
    if (event.lazy_seeds) |paths| {
        const js_seeds = common.buildLazySeedsJs(env, paths);
        _ = c.napi_set_named_property(env, js_event, "lazySeeds", js_seeds);
    }

    // #3799 root-cause — errors: Array<{file, message}> (initial diagnostics 의 error 목록).
    setErrorsProp(env, js_event, event.errors);

    // (#4675) cssModules: string[] — 모듈 그래프에 들어온 CSS **소스** 경로.
    if (event.css_modules) |paths| setStringArrayProp(env, js_event, "cssModules", paths);
    ChunkStyles.expose(env, js_event, event.chunk_styles);

    // onReady(event) 호출
    var js_undefined: c.napi_value = undefined;
    _ = c.napi_get_undefined(env, &js_undefined);
    var js_result: c.napi_value = undefined;
    var call_args = [_]c.napi_value{js_event};
    _ = c.napi_call_function(env, js_undefined, js_func, 1, &call_args, &js_result);
}

/// `errors: Array<{file, message, line?, column?, stack?}>` of a ready or rebuild event.
fn setErrorsProp(env: c.napi_env, js_event: c.napi_value, errors: Errors) void {
    const errs = errors.items;
    if (errs.len == 0) return;
    var js_errors: c.napi_value = undefined;
    if (c.napi_create_array_with_length(env, errs.len, &js_errors) != c.napi_ok) return;
    for (errs, 0..) |e, idx| {
        var js_entry: c.napi_value = undefined;
        _ = c.napi_create_object(env, &js_entry);
        common.setStringProp(env, js_entry, "code", @tagName(e.code));
        common.setStringProp(env, js_entry, "file", e.file);
        common.setStringProp(env, js_entry, "message", e.message);
        if (e.line) |line| common.setUint32Prop(env, js_entry, "line", line);
        if (e.column) |column| common.setUint32Prop(env, js_entry, "column", column);
        if (e.stack) |stack| common.setStringProp(env, js_entry, "stack", stack);
        _ = c.napi_set_element(env, js_errors, @intCast(idx), js_entry);
    }
    _ = c.napi_set_named_property(env, js_event, "errors", js_errors);
}

/// (#4675) `string[]` 배열 프로퍼티를 JS 이벤트 객체에 붙인다. ready / rebuild 두 콜백이
/// 같은 모양으로 `css_modules` 를 노출하므로 한 곳에 모은다.
fn setStringArrayProp(
    env: c.napi_env,
    js_event: c.napi_value,
    name: [:0]const u8,
    paths: []const []const u8,
) void {
    var js_arr: c.napi_value = undefined;
    if (c.napi_create_array_with_length(env, paths.len, &js_arr) != c.napi_ok) return;
    for (paths, 0..) |p, i| {
        var js_str: c.napi_value = undefined;
        _ = c.napi_create_string_utf8(env, p.ptr, p.len, &js_str);
        _ = c.napi_set_element(env, js_arr, @intCast(i), js_str);
    }
    _ = c.napi_set_named_property(env, js_event, name, js_arr);
}

/// onRebuild TSFN 콜백 — 메인 스레드에서 실행
fn watchRebuildTsfn(env: c.napi_env, js_func: c.napi_value, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
    const event: *WatchRebuildEvent = @ptrCast(@alignCast(data.?));
    defer event.deinit();

    if (js_func == null) return;
    if (event.cli) |cli| return sendCliResult(env, js_func, cli);

    var js_event: c.napi_value = undefined;
    if (c.napi_create_object(env, &js_event) != c.napi_ok) return;

    // success
    var js_success: c.napi_value = undefined;
    _ = c.napi_get_boolean(env, event.success, &js_success);
    _ = c.napi_set_named_property(env, js_event, "success", js_success);

    if (event.success) {
        // changed: string[]
        var js_changed: c.napi_value = undefined;
        if (event.changed) |ch| {
            _ = c.napi_create_array_with_length(env, ch.len, &js_changed);
            for (ch, 0..) |path, i| {
                var js_path: c.napi_value = undefined;
                _ = c.napi_create_string_utf8(env, path.ptr, path.len, &js_path);
                _ = c.napi_set_element(env, js_changed, @intCast(i), js_path);
            }
        } else {
            _ = c.napi_create_array(env, &js_changed);
        }
        _ = c.napi_set_named_property(env, js_event, "changed", js_changed);

        // graphChanged?: bool
        if (event.graph_changed) {
            var js_gc: c.napi_value = undefined;
            _ = c.napi_get_boolean(env, true, &js_gc);
            _ = c.napi_set_named_property(env, js_event, "graphChanged", js_gc);
        }

        // (#4660) assets?: string[] — 이번 rebuild 의 asset 산출 경로(CSS bundle 등).
        if (event.paths) |paths| {
            if (event.primary_count != 0) setStringArrayProp(env, js_event, "outputs", paths);
            const assets = paths[event.primary_count..];
            if (assets.len > 0) setStringArrayProp(env, js_event, "assets", assets);
        }
        // (#4675) cssModules — ready 와 같은 의미. 새로 import 된 CSS 도 링크되도록.
        if (event.css_modules) |paths| {
            setStringArrayProp(env, js_event, "cssModules", paths);
        }
        ChunkStyles.expose(env, js_event, event.chunk_styles);

        // updates?: [{id, code}]
        if (event.updates) |upd| {
            var js_updates: c.napi_value = undefined;
            _ = c.napi_create_array_with_length(env, upd.len, &js_updates);
            for (upd, 0..) |u, i| {
                var js_u: c.napi_value = undefined;
                _ = c.napi_create_object(env, &js_u);
                var js_id: c.napi_value = undefined;
                _ = c.napi_create_string_utf8(env, u.id.ptr, u.id.len, &js_id);
                _ = c.napi_set_named_property(env, js_u, "id", js_id);
                var js_code: c.napi_value = undefined;
                _ = c.napi_create_string_utf8(env, u.code.ptr, u.code.len, &js_code);
                _ = c.napi_set_named_property(env, js_u, "code", js_code);
                if (u.map) |m| {
                    var js_map: c.napi_value = undefined;
                    _ = c.napi_create_string_utf8(env, m.ptr, m.len, &js_map);
                    _ = c.napi_set_named_property(env, js_u, "map", js_map);
                }
                _ = c.napi_set_element(env, js_updates, @intCast(i), js_u);
            }
            _ = c.napi_set_named_property(env, js_event, "updates", js_updates);
        }

        // bytes
        var js_bytes: c.napi_value = undefined;
        _ = c.napi_create_int64(env, @intCast(event.bytes), &js_bytes);
        _ = c.napi_set_named_property(env, js_event, "bytes", js_bytes);

        if (event.phase_durations) |pd| {
            var js_pd: c.napi_value = undefined;
            _ = c.napi_create_object(env, &js_pd);
            const fields = [_]struct { name: [:0]const u8, value: f64 }{
                // 기본 phase (항상 측정).
                .{ .name = "detect", .value = pd.detect_ms },
                .{ .name = "graph", .value = pd.graph_ms },
                .{ .name = "link", .value = pd.link_ms },
                .{ .name = "shake", .value = pd.shake_ms },
                .{ .name = "emit", .value = pd.emit_ms },
                .{ .name = "delta", .value = pd.delta_ms },
                .{ .name = "total", .value = pd.total_ms },
                // Sub-phase (ZNTC_PROFILE=<cat> 활성 시 의미있는 값, 아니면 0).
                .{ .name = "scan", .value = pd.scan_ms },
                .{ .name = "parse", .value = pd.parse_ms },
                .{ .name = "resolve", .value = pd.resolve_ms },
                .{ .name = "semantic", .value = pd.semantic_ms },
                .{ .name = "transform", .value = pd.transform_ms },
                .{ .name = "codegen", .value = pd.codegen_ms },
                .{ .name = "metadata", .value = pd.metadata_ms },
                // Graph sub-phase.
                .{ .name = "graphBuild", .value = pd.graph_build_ms },
                .{ .name = "graphWorker", .value = pd.graph_worker_ms },
                .{ .name = "graphDiscover", .value = pd.graph_discover_ms },
                .{ .name = "graphFinalize", .value = pd.graph_finalize_ms },
                // Emit sub-phase (bundler.zig 수준).
                .{ .name = "emitPolyfill", .value = pd.emit_polyfill_ms },
                .{ .name = "emitRefresh", .value = pd.emit_refresh_ms },
                .{ .name = "emitOutput", .value = pd.emit_output_ms },
                .{ .name = "emitMetafile", .value = pd.emit_metafile_ms },
                .{ .name = "emitCss", .value = pd.emit_css_ms },
                // emit_output 내부 (emitter.emitWithTreeShaking 분해).
                .{ .name = "emitPrelude", .value = pd.emit_prelude_ms },
                .{ .name = "emitModulePass", .value = pd.emit_module_pass_ms },
                .{ .name = "emitConcat", .value = pd.emit_concat_ms },
                .{ .name = "emitSourcemapFinalize", .value = pd.emit_sourcemap_finalize_ms },
                // RFC #3940 Sub-PR-L.0e — Link sub-phase (lifecycle redesign 의 link 영역 측정).
                .{ .name = "linkBuildExportMap", .value = pd.link_build_export_map_ms },
                .{ .name = "linkResolveImports", .value = pd.link_resolve_imports_ms },
                .{ .name = "linkComputeRenames", .value = pd.link_compute_renames_ms },
                .{ .name = "linkPopulateReExportAliases", .value = pd.link_populate_re_export_aliases_ms },
                .{ .name = "linkPopulateImportSymbols", .value = pd.link_populate_import_symbols_ms },
                .{ .name = "linkPopulateNamespaceAccesses", .value = pd.link_populate_namespace_accesses_ms },
            };
            for (fields) |f| {
                var js_num: c.napi_value = undefined;
                _ = c.napi_create_double(env, f.value, &js_num);
                _ = c.napi_set_named_property(env, js_pd, f.name.ptr, js_num);
            }
            _ = c.napi_set_named_property(env, js_event, "phaseDurations", js_pd);
        }

        if (event.reparsed_modules) |n| {
            var js_n: c.napi_value = undefined;
            _ = c.napi_create_int64(env, @intCast(n), &js_n);
            _ = c.napi_set_named_property(env, js_event, "reparsedModules", js_n);
        }

        // D105 PR-C-1: lazySeeds: Array<{pathHash, path}> — lazy 빌드일 때만. onReady(PR-B-1)
        // 와 동일 빌더(common.buildLazySeedsJs)라 pathHash 공식 단일 소스. dev 서버가 rebuild 마다
        // seed 집합을 갱신(신규 동적 import 추가/제거 반영).
        if (event.lazy_seeds) |paths| {
            const js_seeds = common.buildLazySeedsJs(env, paths);
            _ = c.napi_set_named_property(env, js_event, "lazySeeds", js_seeds);
        }
    } else {
        // error: string (catch 분기 — bundle() 자체가 throw 한 케이스)
        if (event.output_error) |err| {
            common.setStringProp(env, js_event, "outputError", @errorName(err));
            common.setStringProp(env, js_event, "error", @errorName(err));
        } else if (event.error_msg) |msg| {
            var js_err: c.napi_value = undefined;
            _ = c.napi_create_string_utf8(env, msg.ptr, msg.len, &js_err);
            _ = c.napi_set_named_property(env, js_event, "error", js_err);
        }
    }
    // #3799 root-cause — errors 는 success/false 두 분기에서 모두 채워질 수 있다. success=true
    // + errors 는 missing import 같은 partial build 시그널 (build 자체는 성공, output 있음).
    setErrorsProp(env, js_event, event.errors);

    // onRebuild(event) 호출
    var js_undefined: c.napi_value = undefined;
    _ = c.napi_get_undefined(env, &js_undefined);
    var js_result: c.napi_value = undefined;
    var call_args = [_]c.napi_value{js_event};
    _ = c.napi_call_function(env, js_undefined, js_func, 1, &call_args, &js_result);
}

/// Both the build and TSFN events use native_alloc. Transfer ownership
/// before enqueueing so event cleanup is independent of the build lifetime.
fn takeCssModulePaths(result: *bundler_mod.BundleResult) ?[]const []const u8 {
    const paths = result.css_module_paths;
    result.css_module_paths = &.{};
    return if (paths.len != 0) paths else null;
}

/// The watcher can publish a requested chunk and an edit together. Keep the
/// bundler's exact association even when equal chunk names need disambiguation.
const ChunkStyles = struct {
    path: []const u8,
    sheets: []const []const u8,

    /// Called after publication and tracking. Only the callback needs these
    /// names now, and its lifetime is independent of the result.
    fn take(result: *bundler_mod.BundleResult, lazy: bool) []const ChunkStyles {
        if (!lazy) return &.{};
        const outputs = result.outputs orelse return &.{};
        var count: usize = 0;
        for (outputs) |file| {
            if (file.stylesheets.len != 0) count += 1;
        }
        if (count == 0) return &.{};
        const chunks = native_alloc.alloc(ChunkStyles, count) catch return &.{};
        var index: usize = 0;
        for (outputs) |*file| {
            if (file.stylesheets.len == 0) continue;
            chunks[index] = .{ .path = file.path, .sheets = file.stylesheets };
            file.path = &.{};
            file.stylesheets = &.{};
            index += 1;
        }
        return chunks;
    }

    fn freeAll(allocator: std.mem.Allocator, chunks: []const ChunkStyles) void {
        for (chunks) |chunk| {
            allocator.free(chunk.path);
            for (chunk.sheets) |sheet| allocator.free(sheet);
            allocator.free(chunk.sheets);
        }
        allocator.free(chunks);
    }

    fn expose(env: c.napi_env, event: c.napi_value, chunks: []const ChunkStyles) void {
        if (chunks.len == 0) return;
        var entries: c.napi_value = undefined;
        if (c.napi_create_array_with_length(env, chunks.len, &entries) != c.napi_ok) return;
        for (chunks, 0..) |chunk, i| {
            var entry: c.napi_value = undefined;
            if (c.napi_create_object(env, &entry) != c.napi_ok) return;
            common.setStringProp(env, entry, "path", chunk.path);
            setStringArrayProp(env, entry, "stylesheets", chunk.sheets);
            _ = c.napi_set_element(env, entries, @intCast(i), entry);
        }
        _ = c.napi_set_named_property(env, event, "chunkStylesheets", entries);
    }
};

/// Only copy names retained by the callback. Ready and full recovery need
/// primary and asset names. Lazy requests also need confirmation of exactly
/// which chunks reached disk. Other incremental events only need asset names.
/// Maps are sidecars, never part of either event's paths or byte count.
const WatchOutput = struct {
    disk: *zntc_lib.app.DiskOutput,
    phase: Phase,
    primary_count: usize = 0,
    lazy_chunks: bool,
    skip_write: bool,
    paths: std.ArrayList([]const u8) = .empty,

    const Phase = enum { ready, rebuild, recover };

    pub fn write(self: *WatchOutput, file: publication.Artifact) !void {
        if (!self.skip_write) try self.disk.write(file);
        if (file.kind == .sourcemap or (self.phase == .rebuild and !self.lazy_chunks and file.kind != .asset)) return;
        const allocator = native_alloc;
        const path = try allocator.dupe(u8, file.path);
        errdefer allocator.free(path);
        try self.paths.append(allocator, path);
        if (file.kind != .asset) self.primary_count += 1;
    }

    const Report = struct {
        bytes: usize = 0,
        paths: ?[]const []const u8 = null,
        primary_count: usize = 0,
        failure: ?anyerror = null,
        blocked: bool = false,

        pub fn ok(self: Report) bool {
            return !self.blocked and self.failure == null;
        }
    };

    fn collect(self: *WatchOutput, result: *const bundler_mod.BundleResult, options: publication.Options) !Report {
        const allocator = native_alloc;
        errdefer {
            for (self.paths.items) |path| allocator.free(path);
            self.paths.deinit(allocator);
        }
        const stats = try publication.publish(allocator, result, options, self);
        if (!self.skip_write) {
            try result.protectInputs(self.disk);
            try self.disk.flush();
        }
        return .{
            .bytes = stats.code_bytes + stats.asset_bytes,
            .primary_count = self.primary_count,
            .paths = if (self.paths.items.len > 0) try self.paths.toOwnedSlice(allocator) else null,
        };
    }

    fn send(data: *WatchAsyncData, result: *bundler_mod.BundleResult, opts: *const BundleOptions, phase: Phase, outputs: *watch_scan.Outputs) Report {
        if (publication.hasBlockingError(result)) return .{ .blocked = true };
        const skip_write = phase == .ready and opts.skip_initial_output;
        var disk = zntc_lib.app.DiskOutput.init(native_alloc, common.io(), opts.outdir);
        defer disk.deinit();
        defer if (data.watch_roots.len > 0) outputs.recordWrites(&disk);
        disk.allow_overwrite = data.allow_overwrite;
        disk.kept = &outputs.kept;
        disk.protectAll(data.protected_inputs) catch |err| return .{ .failure = err };
        disk.protectAll(data.restart_inputs) catch |err| return .{ .failure = err };
        if (result.outputs == null and data.has_outfile) disk.explicit_bundle_path = opts.output_filename;
        var output: WatchOutput = .{
            .disk = &disk,
            .phase = phase,
            .lazy_chunks = opts.lazy_compilation,
            .skip_write = skip_write,
        };
        const report = output.collect(result, .{
            .single_path = if (opts.output_filename.len == 0) null else opts.output_filename,
            .maps = if (data.emit_disk_sourcemap and !skip_write and !opts.sourcemap.lazy) .eager else .none,
        }) catch |err| return .{ .failure = err };

        // Expose maps only for a published generation. swap takes ownership
        // and clears the transferred module builders before result.deinit.
        if (opts.sourcemap.lazy) {
            const codes: []types_mod.ModuleDevCode = if (result.module_dev_codes) |items| @constCast(items) else &.{};
            data.sm_cache.swap(native_alloc, result.sourcemap_builder, codes);
            result.sourcemap_builder = null;
        }
        return report;
    }
};

/// 워커 스레드의 모든 종료 경로 공통 처리. 종료를 알리는 `stop_complete` 를 먼저 set 한 뒤
/// worker 의 ref 를 내린다. set 은 unref 보다 먼저여야 한다 — unref 가 마지막이면 async_data
/// 가 free 되므로, 그 전에 stop_complete 를 건드려야 한다. set 시점엔 worker 가 아직 ref 를
/// 보유(이 함수가 unref 하기 전)하므로 async_data 는 살아있다.
fn finishWorker(async_data: *WatchAsyncData) void {
    async_data.stop_complete.set(common.io());
    async_data.unref();
}

/// The Node API as a host of a watch session: the outcome of every build goes to a callback on
/// the JS thread.
const NodeHost = struct {
    pub const Changes = zntc_lib.server.change_feed.Batch;
    const Session = bundler_mod.IncrementalBundler;

    data: *WatchAsyncData,
    config: *watch_config.State,
    session: *Session,
    feed: *ChangeFeed,
    build_timer: IoTimer,
    /// The first output is reported to onReady.
    ready: bool = false,

    /// The HMR client reloads on unaccepted modules. The JS CLI takes the complete result.
    pub fn policy(self: *NodeHost) ?Session.Policy {
        return if (self.data.cli_result) null else .{ .reparsed_only = true };
    }

    pub fn next(self: *NodeHost) error{}!?Changes {
        return self.feed.next(self.session);
    }

    pub fn build(self: *NodeHost, changes: Changes) !bundler_mod.BundleResult {
        // Profile counters reset — 이전 rebuild 의 누적치가 이월되지 않도록.
        // mask 와 level 은 유지 (`ZNTC_PROFILE=hmr` 등의 활성 상태는 보존).
        // profile 비활성 상태에선 skip — 불필요한 memset 회피.
        if (profile_mod.anyEnabled()) profile_mod.resetCounters();
        const forced = self.forcedSeeds();
        defer if (forced) |paths| native_alloc.free(paths);
        self.build_timer = .start(common.io());
        return self.config.build(common.io(), self.session, .{
            .changed_files = changes.touched,
            .changed_paths = changes.changed,
            .lazy_force_parse = forced,
        });
    }

    /// #4079 PR-2 — requestLazySeed 로 누적된 force-parse 집합을 이번 rebuild 에 주입(초기
    /// 옵션 set ∪ 누적). 헤더 배열만 복사(string 은 accum/options 소유) — 동시 append(realloc)
    /// 에도 스냅샷 안정. snapshot 은 이 rebuild 동안만 유효(pathInForceParse=eql 비교, 미보관).
    fn forcedSeeds(self: *NodeHost) ?[]const []const u8 {
        const data = self.data;
        data.lazy_force_mutex.lock();
        defer data.lazy_force_mutex.unlock();
        if (data.lazy_force_accum.items.len == 0) return null;
        return std.mem.concat(native_alloc, []const u8, &.{ self.session.options.lazy_force_parse, data.lazy_force_accum.items }) catch null;
    }

    pub fn failed(self: *NodeHost, err: anyerror) error{}!void {
        if (self.data.interrupted()) return;
        const event = native_alloc.create(WatchRebuildEvent) catch return;
        event.* = .{ .success = false, .error_msg = native_alloc.dupe(u8, error_report.failure(err)) catch null };
        _ = self.sendRebuild(event);
    }

    pub fn publish(self: *NodeHost, result: *bundler_mod.BundleResult, full: bool) error{}!WatchOutput.Report {
        if (self.data.cli_result or self.data.interrupted()) return .{};
        const phase: WatchOutput.Phase = if (!self.ready) .ready else if (full) .recover else .rebuild;
        return WatchOutput.send(self.data, result, &self.session.options, phase, &self.feed.outputs);
    }

    pub fn track(self: *NodeHost, result: *bundler_mod.BundleResult) error{}!void {
        self.subscribe(result);
        // Only now, so that the scan leaves out the output that was just written.
        if (!self.ready) self.feed.scanFolders();
    }

    fn subscribe(self: *NodeHost, result: *const bundler_mod.BundleResult) void {
        const options = &self.session.options;
        bundler_mod.watch.reconcile(native_alloc, self.feed.inputs(), options.entry_points, result) catch {};
        self.feed.retryUnreadable(unreadablePolyfill(options, result));
    }

    pub fn notify(self: *NodeHost, round: anytype) error{}!bool {
        if (self.data.interrupted()) return false;
        const changes = round.changes orelse return self.sendReady(round);
        const event = native_alloc.create(WatchRebuildEvent) catch return false;
        if (self.data.cli_result) {
            event.* = .{ .success = true, .cli = self.data.beginDelivery(round.result, self.build_timer) };
            _ = self.sendRebuild(event);
            return self.data.awaitDelivery(self.feed);
        }
        const result = round.result;
        const report = round.published;
        const ok = report.ok() and round.failure == null;
        event.* = .{
            .success = ok,
            .graph_changed = report.ok() and (round.delivery.full or round.delivery.other_modules),
            .error_msg = if (report.blocked) error_report.text(native_alloc, result) catch null else null,
            .output_error = report.failure orelse round.failure,
            .bytes = report.bytes,
            // Compilation diagnostics and filesystem errors can coexist (#3799).
            .errors = Errors.copy(native_alloc, result) catch .{},
            .paths = report.paths,
            .primary_count = report.primary_count,
            .css_modules = takeCssModulePaths(result),
            .chunk_styles = ChunkStyles.take(result, self.session.options.lazy_compilation),
            .changed = copyPaths(changes.changed),
            .updates = round.delivery.updates,
            .lazy_seeds = result.lazy_seed_paths,
            .reparsed_modules = result.reparsed_modules,
        };
        round.delivery.updates = null;
        result.lazy_seed_paths = null;
        const total_ns: u64 = @intCast(@max(0, std.Io.Timestamp.now(common.io(), .awake).toNanoseconds() - changes.started_ns));
        event.phase_durations = phaseDurations(result, changes.detect_ns, round.deliver_ns, total_ns);
        self.traceDiscovery();
        return self.sendRebuild(event);
    }

    /// onReady means the watcher is active. Disk failure is reported separately
    /// so a repaired destination can recover without restarting the watcher.
    fn sendReady(self: *NodeHost, round: anytype) bool {
        self.ready = true;
        const event = native_alloc.create(WatchReadyEvent) catch return false;
        const result = round.result;
        const report = round.published;
        event.* = if (self.data.cli_result) .{
            .files = self.feed.tracked.watchCount(),
            .bytes = 0,
            .cli = self.data.beginDelivery(result, self.build_timer),
        } else .{
            .files = self.feed.tracked.watchCount(),
            .bytes = report.bytes,
            .outputs = report.paths,
            .blocked = report.blocked,
            .error_msg = if (report.blocked) error_report.text(native_alloc, result) catch null else null,
            .output_error = report.failure,
            .lazy_seeds = result.lazy_seed_paths,
            .css_modules = takeCssModulePaths(result),
            .chunk_styles = ChunkStyles.take(result, self.session.options.lazy_compilation),
            // #3799 root-cause — initial build 의 diagnostics 에 error 가 있으면 별도 노출.
            // success/lifecycle 영향 없음, consumer (runServe onReady) 가 reportError 처리.
            .errors = Errors.copy(native_alloc, result) catch .{},
        };
        if (!self.data.cli_result) result.lazy_seed_paths = null;
        const sent = c.napi_call_threadsafe_function(self.data.ready_tsfn, @ptrCast(event), c.napi_tsfn_blocking) == c.napi_ok;
        if (!sent) event.deinit(native_alloc);
        return if (self.data.cli_result) self.data.awaitDelivery(self.feed) else sent;
    }

    fn sendRebuild(self: *NodeHost, event: *WatchRebuildEvent) bool {
        if (c.napi_call_threadsafe_function(self.data.rebuild_tsfn, @ptrCast(event), c.napi_tsfn_blocking) == c.napi_ok) return true;
        event.deinit();
        return false;
    }

    fn copyPaths(paths: []const []const u8) ?[]const []const u8 {
        var copies: std.ArrayList([]const u8) = .empty;
        defer copies.deinit(native_alloc);
        copies.ensureTotalCapacity(native_alloc, paths.len) catch return null;
        for (paths) |path| copies.appendAssumeCapacity(native_alloc.dupe(u8, path) catch continue);
        if (copies.items.len == 0) return null;
        return copies.toOwnedSlice(native_alloc) catch {
            for (copies.items) |path| native_alloc.free(path);
            return null;
        };
    }

    fn phaseDurations(result: *const bundler_mod.BundleResult, detect_ns: u64, delta_ns: u64, total_ns: u64) PhaseDurations {
        const nsToMs = bundler_mod.BundleResult.nsToMs;
        return .{
            // 기본 phase — BundleTimings 기반 (profile 비활성에서도 항상 측정).
            // 필드 이름과 실제 값이 정확히 일치.
            .detect_ms = nsToMs(detect_ns),
            .graph_ms = nsToMs(result.timings.graph_ns),
            .link_ms = nsToMs(result.timings.link_ns),
            .shake_ms = nsToMs(result.timings.shake_ns),
            .emit_ms = nsToMs(result.timings.emit_ns),
            .delta_ms = nsToMs(delta_ns),
            .total_ms = nsToMs(total_ns),

            // Sub-phase — profile 활성 시에만 의미있는 값. 비활성이면 0.
            // graph/link/shake 는 기본 phase 와 동일 의미라 중복 노출 안 함.
            .scan_ms = nsToMs(profile_mod.totalNs(.scan)),
            .parse_ms = nsToMs(profile_mod.totalNs(.parse)),
            .resolve_ms = nsToMs(profile_mod.totalNs(.resolve)),
            .semantic_ms = nsToMs(profile_mod.totalNs(.semantic)),
            .transform_ms = nsToMs(profile_mod.totalNs(.transform)),
            .codegen_ms = nsToMs(profile_mod.totalNs(.codegen)),
            .metadata_ms = nsToMs(profile_mod.totalNs(.metadata)),

            // Graph / Emit sub-phase — bundler.zig 내부 단계 분해.
            .graph_build_ms = nsToMs(profile_mod.totalNs(.graph_build)),
            .graph_worker_ms = nsToMs(profile_mod.totalNs(.graph_worker)),
            .graph_discover_ms = nsToMs(profile_mod.totalNs(.graph_discover)),
            .graph_finalize_ms = nsToMs(profile_mod.totalNs(.graph_finalize)),
            .emit_polyfill_ms = nsToMs(profile_mod.totalNs(.emit_polyfill)),
            .emit_refresh_ms = nsToMs(profile_mod.totalNs(.emit_refresh)),
            .emit_output_ms = nsToMs(profile_mod.totalNs(.emit_output)),
            .emit_metafile_ms = nsToMs(profile_mod.totalNs(.emit_metafile)),
            .emit_css_ms = nsToMs(profile_mod.totalNs(.emit_css)),
            .emit_prelude_ms = nsToMs(profile_mod.totalNs(.emit_prelude)),
            .emit_module_pass_ms = nsToMs(profile_mod.totalNs(.emit_module_pass)),
            .emit_concat_ms = nsToMs(profile_mod.totalNs(.emit_concat)),
            .emit_sourcemap_finalize_ms = nsToMs(profile_mod.totalNs(.emit_sourcemap_finalize)),

            // RFC #3940 Sub-PR-L.0e — Link sub-phase. lifecycle redesign 의 RenameTable
            // 도입 (Phase 2) 후 link_compute_renames 측정 baseline 으로 활용.
            .link_build_export_map_ms = nsToMs(profile_mod.totalNs(.link_build_export_map)),
            .link_resolve_imports_ms = nsToMs(profile_mod.totalNs(.link_resolve_imports)),
            .link_compute_renames_ms = nsToMs(profile_mod.totalNs(.link_compute_renames)),
            .link_populate_re_export_aliases_ms = nsToMs(profile_mod.totalNs(.link_populate_re_export_aliases)),
            .link_populate_import_symbols_ms = nsToMs(profile_mod.totalNs(.link_populate_import_symbols)),
            .link_populate_namespace_accesses_ms = nsToMs(profile_mod.totalNs(.link_populate_namespace_accesses)),
        };
    }

    fn traceDiscovery(self: *const NodeHost) void {
        const options = &self.session.options;
        const nsToMs = bundler_mod.BundleResult.nsToMs;
        // 측정용(ZNTC_DEBUG=topology_preserve + ZNTC_PROFILE=all): grph(graph_discover) 분해 —
        // fallback full discovery 의 lookup/miss_parse(plugin)/replay(edge 재구성)/miss_resolve 비중.
        const trace = options.runtime.traceForBuild(options.debug);
        if (trace.enabled(.topology_preserve)) {
            trace.print(.topology_preserve, "  grph sub(ms): lookup={d} miss_parse={d} replay={d}(add={d} reqExp={d} recDep={d} other={d}) miss_resolve={d}\n", .{
                nsToMs(profile_mod.totalNs(.graph_discover_incr_cache_lookup)),
                nsToMs(profile_mod.totalNs(.graph_discover_incr_miss_parse)),
                nsToMs(profile_mod.totalNs(.graph_discover_incr_replay)),
                nsToMs(profile_mod.totalNs(.graph_discover_incr_replay_add_module)),
                nsToMs(profile_mod.totalNs(.graph_discover_incr_replay_request_exports)),
                nsToMs(profile_mod.totalNs(.graph_discover_incr_replay_record_dep)),
                nsToMs(profile_mod.totalNs(.graph_discover_incr_replay_other)),
                nsToMs(profile_mod.totalNs(.graph_discover_incr_miss_resolve)),
            });
        }
    }
};

fn watchWorkerThread(async_data: *WatchAsyncData) void {
    // The session borrows options and plugin contexts from the worker.
    // Release its ref only after all borrowed state and callbacks are done.
    defer finishWorker(async_data);
    defer {
        _ = c.napi_release_threadsafe_function(async_data.ready_tsfn, c.napi_tsfn_release);
        _ = c.napi_release_threadsafe_function(async_data.rebuild_tsfn, c.napi_tsfn_release);
    }
    const io = common.io();
    var config = watch_config.State.init(native_alloc, async_data.config_source);
    defer config.deinit();
    var session = bundler_mod.IncrementalBundler.initWatch(native_alloc, async_data.options, if (async_data.cli_result) .disk else .live);
    defer session.deinit();
    var host: NodeHost = .{ .data = async_data, .config = &config, .session = &session, .feed = undefined, .build_timer = .start(io) };
    // Without a first build or a watcher there is nothing to wait for. Say so and end.
    var result = config.build(io, &session, .{}) catch |err| return host.failed(err) catch {};
    // Keep watching failed inputs so the first repair can publish a full bundle.
    var feed = ChangeFeed.init(native_alloc, io, .{
        .filesystem = session.options.filesystem,
        .folders = .{ .roots = async_data.watch_roots, .filter = .{ .include = async_data.watch_include, .exclude = async_data.watch_exclude } },
        .debounce_ms = async_data.debounce_ms,
        .stop = &async_data.stop_flag,
        .demand = &async_data.lazy_force_dirty,
    }) catch |err| {
        result.deinit(native_alloc);
        return host.failed(err) catch {};
    };
    defer feed.deinit();
    host.feed = &feed;
    if (async_data.watch_roots.len > 0) {
        for (async_data.restart_inputs) |path| feed.outputs.excludeRestartInput(io, path);
    }
    // Before the output is written, so that an edit in the meantime is not lost.
    host.subscribe(&result);
    bundler_mod.watch.run(&session, &host, io, &result) catch {};
}

/// handle.getBundleSourceMap() — 번들 전체 sourcemap JSON 을 lazy 생성해 반환.
/// handle 에 캐시된 `latest_bundle_sm` builder 가 있으면 `generateJSON` 을 호출해 V3 JSON
/// 문자열을 NAPI string 으로 돌려준다. sourcemap 비활성/미캐시/stop 후에는 null.
/// `sm_mutex` 로 rebuild swap 및 다른 getter 호출과 직렬화 (builder.buf 재진입 금지).
fn napiWatchGetBundleSourceMap(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argc: usize = 0;
    var this: c.napi_value = undefined;
    if (c.napi_get_cb_info(env, info, &argc, null, &this, null) != c.napi_ok) {
        return throwError(env, "failed to get this");
    }

    const async_data = unwrapNapi(WatchAsyncData, env, this) orelse {
        var js_null: c.napi_value = undefined;
        _ = c.napi_get_null(env, &js_null);
        return js_null;
    };

    async_data.sm_cache.mutex.lock();
    defer async_data.sm_cache.mutex.unlock();

    const builder = async_data.sm_cache.bundle orelse {
        var js_null: c.napi_value = undefined;
        _ = c.napi_get_null(env, &js_null);
        return js_null;
    };

    const json = builder.generateJSON(std.fs.path.basename(async_data.options.output_filename)) catch |err| {
        return throwError(env, @errorName(err));
    };

    var js_str: c.napi_value = undefined;
    if (c.napi_create_string_utf8(env, json.ptr, json.len, &js_str) != c.napi_ok) {
        return throwError(env, "failed to create string");
    }
    return js_str;
}

/// handle.getHmrSourceMap(moduleId) — per-module sourcemap JSON 을 lazy 생성해 반환.
/// 최신 rebuild 에서 수집된 모듈별 builder 중 `moduleId` 에 해당하는 것을 찾아 `generateJSON`.
/// 모듈이 최신 rebuild 에 포함되지 않았거나 sourcemap 비활성이면 null.
fn napiWatchGetHmrSourceMap(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argc: usize = 1;
    var argv: [1]c.napi_value = undefined;
    var this: c.napi_value = undefined;
    if (c.napi_get_cb_info(env, info, &argc, &argv, &this, null) != c.napi_ok) {
        return throwError(env, "failed to get arguments");
    }
    if (argc < 1) return throwError(env, "getHmrSourceMap requires moduleId argument");

    const async_data = unwrapNapi(WatchAsyncData, env, this) orelse {
        var js_null: c.napi_value = undefined;
        _ = c.napi_get_null(env, &js_null);
        return js_null;
    };

    const module_id = getStringArg(env, argv[0], native_alloc) orelse return throwError(env, "moduleId is empty");
    defer native_alloc.free(module_id);

    async_data.sm_cache.mutex.lock();
    defer async_data.sm_cache.mutex.unlock();

    const builder = async_data.sm_cache.modules.get(module_id) orelse {
        var js_null: c.napi_value = undefined;
        _ = c.napi_get_null(env, &js_null);
        return js_null;
    };

    const json = builder.generateJSON(module_id) catch |err| {
        return throwError(env, @errorName(err));
    };

    var js_str: c.napi_value = undefined;
    if (c.napi_create_string_utf8(env, json.ptr, json.len, &js_str) != c.napi_ok) {
        return throwError(env, "failed to create string");
    }
    return js_str;
}

/// handle.requestLazySeed(path) — #4079 PR-2. 동적 import 타겟(lazy seed)의 절대경로를 받아
/// worker 의 force-parse 누적 집합에 넣고(중복 skip) dirty 를 set 한다. worker 가 다음 poll
/// tick(≤200ms)에서 그 seed 를 force-parse 한 rebuild 를 돌려 watch 그래프에 정식 포함·감시
/// (dev materialize — 깊은 편집 HMR + warm 재빌드). stop 후/빈 인자/중복은 no-op. 반환 undefined.
fn napiRequestLazySeed(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argc: usize = 1;
    var argv: [1]c.napi_value = undefined;
    var this: c.napi_value = undefined;
    var js_undef: c.napi_value = undefined;
    _ = c.napi_get_undefined(env, &js_undef);
    if (c.napi_get_cb_info(env, info, &argc, &argv, &this, null) != c.napi_ok) return js_undef;
    if (argc < 1) return js_undef;

    const async_data = unwrapNapi(WatchAsyncData, env, this) orelse return js_undef;
    // stop 진행 중이면 누적 버퍼가 곧 해제될 수 있어 no-op (deinit race 방어). stop() 은 main
    // thread 동기 호출이고 napi_remove_wrap 이 1차 가드라, 이 flag 검사는 방어 심층.
    if (async_data.stop_flag.load(.acquire)) return js_undef;

    const path = getStringArg(env, argv[0], native_alloc) orelse return js_undef;
    // 성공 append 시 accum 이 소유 — 실패/중복 시 여기서 free.
    var owned = true;
    defer if (owned) native_alloc.free(path);

    async_data.lazy_force_mutex.lock();
    defer async_data.lazy_force_mutex.unlock();
    for (async_data.lazy_force_accum.items) |existing| {
        if (std.mem.eql(u8, existing, path)) return js_undef; // 중복 — owned=true → defer free
    }
    async_data.lazy_force_accum.append(native_alloc, path) catch return js_undef;
    owned = false; // accum 으로 소유 이관
    async_data.lazy_force_dirty.store(true, .release);
    return js_undef;
}

/// stop() 네이티브 메서드 — JS에서 handle.stop() 호출 시
fn napiWatchStop(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    // this 객체에서 WatchAsyncData 포인터 추출
    var argc: usize = 0;
    var this: c.napi_value = undefined;
    if (c.napi_get_cb_info(env, info, &argc, null, &this, null) != c.napi_ok) {
        return throwError(env, "failed to get this");
    }

    // napi_remove_wrap: 포인터를 추출하면서 wrap 해제 (double stop 방지)
    var async_data_ptr: ?*anyopaque = null;
    if (c.napi_remove_wrap(env, this, &async_data_ptr) != c.napi_ok) {
        // 이미 stop()이 호출된 경우 — 무시
        var js_undefined: c.napi_value = undefined;
        _ = c.napi_get_undefined(env, &js_undefined);
        return js_undefined;
    }
    if (async_data_ptr) |ptr| {
        const async_data: *WatchAsyncData = @ptrCast(@alignCast(ptr));
        // stop 측 ref 를 이미 보유(napiWatch 의 초기 refs=1) → 아래 wait 동안 async_data 와
        // stop_complete 는 항상 살아있다(worker 가 먼저 종료해 unref 해도 refs≥1). 마지막 unref
        // 만 실제 free 하므로 waitTimeout 의 stop_complete 재read 가 UAF 없이 안전.
        async_data.stop_flag.store(true, .release);

        // #3794 — caller (closeServerForRestart) 가 child process spawn 전에 부모 worker 의
        // outdir 쓰기가 멈췄음을 보장하려면 worker 종료까지 대기해야 한다. worker 는 polling
        // cycle(≤200ms)마다 stop_flag 를 확인 후 종료하며 종료 직전 stop_complete 를 set 한다.
        // plugin hook 의 답을 기다리던 worker 는 결과를 버리기로 하고 먼저 신호를 보낸다(`Handoff`).
        // 5초 timeout 은 worker 가 그 밖의 이유로 진행 못할 때의 best-effort 복귀.
        // (refcount 라 timeout 으로 stop 이 먼저 unref 해도 worker 의 ref 가 남아 free 안전.)
        const stop_io = common.io();
        const stop_deadline: std.Io.Timeout = (std.Io.Timeout{ .duration = .{ .raw = std.Io.Duration.fromSeconds(5), .clock = .awake } }).toDeadline(stop_io);
        while (true) {
            async_data.stop_complete.waitTimeout(stop_io, stop_deadline) catch {
                if (stop_deadline.toDurationFromNow(stop_io)) |d| {
                    if (d.raw.toNanoseconds() > 0) continue;
                }
                break;
            };
            break;
        }
        // stop 측 ref 해제. worker 가 이미 종료했으면 여기서 free, 아니면 worker 의 unref 가 free.
        async_data.unref();
    }

    var js_undefined: c.napi_value = undefined;
    _ = c.napi_get_undefined(env, &js_undefined);
    return js_undefined;
}

pub fn napiWatch(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argc: usize = 1;
    var argv: [1]c.napi_value = undefined;
    if (c.napi_get_cb_info(env, info, &argc, &argv, null, null) != c.napi_ok) {
        return throwError(env, "failed to get arguments");
    }
    if (argc < 1) return throwError(env, "watch requires an options object");

    // async data 할당
    const async_data = native_alloc.create(WatchAsyncData) catch return throwError(env, "OutOfMemory");
    async_data.* = .{
        .env = env,
        .options = undefined,
        .owned_strings = .empty,
        .owned_string_arrays = .empty,
        .napi_plugins = .empty,
        .zig_plugins = .empty,
        .ready_tsfn = undefined,
        .rebuild_tsfn = undefined,
        .stop_flag = std.atomic.Value(bool).init(false),
    };

    // watchFolders/watchInclude/watchExclude 파싱 (parseBuildOptions 바깥에서 수집)
    inline for (.{
        .{ "_protectedInputs", "protected_inputs" },
        .{ "_restartInputs", "restart_inputs" },
        .{ "watchFolders", "watch_roots" },
        .{ "watchInclude", "watch_include" },
        .{ "watchExclude", "watch_exclude" },
    }) |pair| {
        if (getObjectStringArray(env, argv[0], pair[0], native_alloc)) |arr| {
            // Align relative roots and symlink spellings with graph and disk paths.
            if (comptime std.mem.eql(u8, pair[1], "watch_roots")) {
                for (@constCast(arr)) |*path| {
                    const real = watch_scan.resolveRoot(common.io(), native_alloc, path.*) catch continue;
                    native_alloc.free(path.*);
                    path.* = real;
                }
            }
            const ok = blk: {
                for (arr) |s| async_data.owned_strings.append(native_alloc, s) catch break :blk false;
                async_data.owned_string_arrays.append(native_alloc, arr) catch break :blk false;
                break :blk true;
            };
            if (!ok) {
                // arr 는 owned_string_arrays 에 미등록 상태 → 컨테이너 직접 해제 후 full cleanup.
                native_alloc.free(arr);
                async_data.unref();
                return throwError(env, "OutOfMemory");
            }
            @field(async_data.*, pair[1]) = arr;
        }
    }

    // 옵션 파싱
    var project: watch_config.Source = .{};
    var opts = options_mod.parseOptions(env, argv[0], &async_data.owned_strings, &async_data.owned_string_arrays, &project) orelse {
        async_data.unref();
        return throwError(env, "invalid watch options");
    };
    // Inline JSON is no file that could change.
    if (project.raw == null) async_data.config_source = project;
    // typed slices 를 정리 대상으로 즉시 등록 — 이후 에러 경로의 unref→deinit 가 해제.
    async_data.options = opts;
    async_data.options_set = true;

    // _pluginDispatcher가 있으면 NapiPlugin 생성 (napiBuild와 동일 패턴)
    if (getNamedProperty(env, argv[0], "_pluginDispatcher")) |dispatcher_fn| {
        const np = native_alloc.create(NapiPlugin) catch {
            async_data.unref();
            return throwError(env, "OutOfMemory");
        };
        np.* = .{
            .name = native_alloc.dupe(u8, "js-plugin") catch {
                native_alloc.destroy(np);
                async_data.unref();
                return throwError(env, "OutOfMemory");
            },
            .tsfn = undefined,
            .has_ast_function_hooks = getObjectBool(env, dispatcher_fn, "hasAstFunctionHooks", false),
            .interrupt = .{ .stop = &async_data.stop_flag, .stopped = &async_data.stop_complete },
        };

        var resource_name_str: c.napi_value = undefined;
        _ = c.napi_create_string_utf8(env, "zntc_watch_plugin", "zntc_watch_plugin".len, &resource_name_str);
        if (c.napi_create_threadsafe_function(
            env,
            dispatcher_fn,
            null,
            resource_name_str,
            0,
            1,
            null,
            null,
            @ptrCast(np),
            NapiPlugin.callJsCallback,
            &np.tsfn,
        ) != c.napi_ok) {
            native_alloc.free(np.name);
            native_alloc.destroy(np);
            async_data.unref();
            return throwError(env, "failed to create threadsafe function");
        }

        async_data.napi_plugins.append(native_alloc, np) catch {};
        async_data.zig_plugins.append(native_alloc, np.toPlugin()) catch {};
        opts.plugins = async_data.zig_plugins.items;
    }

    // _manualChunks JS 함수가 있으면 TSFN 으로 감싸 Zig resolver 로 연결 (#1027 Phase 2).
    if (getNamedProperty(env, argv[0], "_manualChunks")) |fn_val| {
        if (installManualChunksResolver(env, fn_val, &opts)) |resolver| {
            resolver.interrupt = .{ .stop = &async_data.stop_flag, .stopped = &async_data.stop_complete };
            async_data.napi_manual_chunks = resolver;
        } else {
            async_data.unref();
            return throwError(env, "failed to install manualChunks resolver");
        }
    }

    // opts.plugins / manualChunks resolver 가 채워진 최종 상태로 갱신 (worker 가 읽음).
    async_data.options = opts;
    // `emitDiskSourcemap` 옵션 (기본 true) — bungae 등 lazy 라우트를 갖춘 dev server 는
    // false 로 보내 rebuild 경로의 `.map` 디스크 I/O 를 완전히 제거한다.
    async_data.cli_result = getObjectBool(env, argv[0], "_cliResult", false);
    async_data.allow_overwrite = getObjectBool(env, argv[0], "allowOverwrite", false);
    async_data.has_outfile = getNamedProperty(env, argv[0], "outfile") != null;
    async_data.emit_disk_sourcemap = getObjectBool(env, argv[0], "emitDiskSourcemap", true);
    // watch 디바운스(ms) — `watchDelay` 옵션(CLI `--watch-delay` 와 동명). 기본 16ms(연속
    // 저장 병합 윈도우 — 단일 편집 latency 절감, override 가능). 0 이면 디바운스 drain skip → 즉시 rebuild(저지연, 빠른 저장 다중 rebuild).
    async_data.debounce_ms = getObjectUint32(env, argv[0], "watchDelay", watch_debounce_ms);

    // onReady 콜백 추출
    const on_ready_fn = getNamedProperty(env, argv[0], "onReady");

    // onRebuild 콜백 추출
    const on_rebuild_fn = getNamedProperty(env, argv[0], "onRebuild");

    // onReady TSFN 생성
    {
        var resource_name: c.napi_value = undefined;
        _ = c.napi_create_string_utf8(env, "zntc_watch_ready", "zntc_watch_ready".len, &resource_name);
        if (c.napi_create_threadsafe_function(
            env,
            on_ready_fn orelse null,
            null,
            resource_name,
            0,
            1,
            null,
            null,
            null,
            watchReadyTsfn,
            &async_data.ready_tsfn,
        ) != c.napi_ok) {
            async_data.unref();
            return throwError(env, "failed to create ready tsfn");
        }
    }

    // onRebuild TSFN 생성
    {
        var resource_name: c.napi_value = undefined;
        _ = c.napi_create_string_utf8(env, "zntc_watch_rebuild", "zntc_watch_rebuild".len, &resource_name);
        if (c.napi_create_threadsafe_function(
            env,
            on_rebuild_fn orelse null,
            null,
            resource_name,
            0,
            1,
            null,
            null,
            null,
            watchRebuildTsfn,
            &async_data.rebuild_tsfn,
        ) != c.napi_ok) {
            _ = c.napi_release_threadsafe_function(async_data.ready_tsfn, c.napi_tsfn_release);
            async_data.unref();
            return throwError(env, "failed to create rebuild tsfn");
        }
    }

    // TSFN의 ref를 해제하여 watch 스레드만으로는 Node.js 프로세스가 종료되는 것을 막지 않도록 한다.
    // (stop() 호출 없이도 프로세스가 종료되도록)
    _ = c.napi_unref_threadsafe_function(env, async_data.ready_tsfn);
    _ = c.napi_unref_threadsafe_function(env, async_data.rebuild_tsfn);

    // 리턴할 handle 객체 생성: { stop() }
    var js_handle: c.napi_value = undefined;
    if (c.napi_create_object(env, &js_handle) != c.napi_ok) {
        _ = c.napi_release_threadsafe_function(async_data.ready_tsfn, c.napi_tsfn_release);
        _ = c.napi_release_threadsafe_function(async_data.rebuild_tsfn, c.napi_tsfn_release);
        async_data.unref();
        return throwError(env, "failed to create handle object");
    }

    // napi_wrap으로 async_data를 handle 객체에 연결
    if (c.napi_wrap(env, js_handle, @ptrCast(async_data), null, null, null) != c.napi_ok) {
        _ = c.napi_release_threadsafe_function(async_data.ready_tsfn, c.napi_tsfn_release);
        _ = c.napi_release_threadsafe_function(async_data.rebuild_tsfn, c.napi_tsfn_release);
        async_data.unref();
        return throwError(env, "failed to wrap handle");
    }

    // stop() 메서드 추가
    var stop_fn: c.napi_value = undefined;
    _ = c.napi_create_function(env, "stop", "stop".len, napiWatchStop, null, &stop_fn);
    _ = c.napi_set_named_property(env, js_handle, "stop", stop_fn);

    // Lazy sourcemap getter 2 개 추가 (Issue #1727 Phase B).
    // dev server (bungae 등) 가 `/bundle.js.map` / `/hmr-map/:id` 요청받으면 호출.
    var get_bundle_fn: c.napi_value = undefined;
    _ = c.napi_create_function(env, "getBundleSourceMap", "getBundleSourceMap".len, napiWatchGetBundleSourceMap, null, &get_bundle_fn);
    _ = c.napi_set_named_property(env, js_handle, "getBundleSourceMap", get_bundle_fn);

    var get_hmr_fn: c.napi_value = undefined;
    _ = c.napi_create_function(env, "getHmrSourceMap", "getHmrSourceMap".len, napiWatchGetHmrSourceMap, null, &get_hmr_fn);
    _ = c.napi_set_named_property(env, js_handle, "getHmrSourceMap", get_hmr_fn);

    // #4079 PR-2 — requestLazySeed(path) 메서드 추가 (dev materialize: 요청된 동적 라우트를
    // watch 그래프에서 force-parse·감시).
    var req_seed_fn: c.napi_value = undefined;
    _ = c.napi_create_function(env, "requestLazySeed", "requestLazySeed".len, napiRequestLazySeed, null, &req_seed_fn);
    _ = c.napi_set_named_property(env, js_handle, "requestLazySeed", req_seed_fn);

    // worker 의 ref 를 spawn **직전**에 올린다(refs 1→2: stop 측 + worker). spawn 후엔
    // worker 가 자기 ref 를 내리고(`finishWorker`), stop 측 ref 는 `napiWatchStop` 가 내린다.
    async_data.ref();

    // 워커 스레드 시작 — detach. worker 는 async_data 의 ref 한 개를 들고, 종료 시 stop_complete
    // 를 set + unref 한다(join 아님 — main 을 무기한 막지 않기 위함).
    const thread = std.Thread.spawn(.{}, watchWorkerThread, .{async_data}) catch {
        _ = c.napi_release_threadsafe_function(async_data.ready_tsfn, c.napi_tsfn_release);
        _ = c.napi_release_threadsafe_function(async_data.rebuild_tsfn, c.napi_tsfn_release);
        async_data.unref(); // worker 미기동 → worker ref 회수 (refs 2→1)
        async_data.unref(); // stop 측 ref 회수 → refs 0 → free
        return throwError(env, "failed to spawn watch thread");
    };
    thread.detach();

    return js_handle;
}

// ─── 모듈 등록 ───
