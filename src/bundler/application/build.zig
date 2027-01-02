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
//!   const result = try bundler.bundle(io);
//!   defer result.deinit(allocator);

const std = @import("std");
const Inputs = @import("inputs.zig").Inputs;
const page_cache = @import("page_cache.zig");
const page_inputs = @import("page_inputs.zig");
const PageLog = @import("page_observations.zig").Log;
const worker_build = @import("worker.zig");
const package_path = @import("../../util/package_path.zig");
const application = @import("phases.zig");
const linkAndLowerLegacyOwned = application.linkAndLowerLegacyOwned;
const plugin_mod = @import("../ports/plugin.zig");
const types = @import("../domain/types.zig");
const fs = @import("../ports/filesystem.zig");
const BundlerDiagnostic = types.BundlerDiagnostic;
const ModuleIndex = types.ModuleIndex;
const ModuleGraph = @import("../domain/graph/graph.zig").ModuleGraph;
const EmitStore = @import("../domain/emission/emit_store.zig").EmitStore;
const HotImporters = @import("../domain/emission/hot_importers.zig").HotImporters;
const ResolveCache = @import("../domain/dependency/resolve_cache.zig").ResolveCache;
const Platform = @import("../domain/dependency/resolve_cache.zig").Platform;
const emitter = @import("../domain/emission/emitter.zig");
const output_collision = @import("../domain/emission/output_collision.zig");
const EmitOptions = emitter.EmitOptions;
const output_format = @import("../../output_format.zig");
const OutputFile = emitter.OutputFile;
const legal_comments = @import("../domain/emission/legal_comments.zig");
const graph_assets = @import("../domain/graph/assets.zig");
pub const RnAssetMetadata = graph_assets.RnAssetMetadata;
const chunk_mod = @import("../domain/chunk/chunk.zig");
const linker_mod = @import("../domain/linking/linker.zig");
const Linker = linker_mod.Linker;
const MangleReportCollector = linker_mod.MangleReportCollector;
const TreeShaker = @import("../domain/tree_shaking/tree_shaker.zig").TreeShaker;
const module_store = @import("../domain/graph/module_store.zig");
const runtime_polyfills = @import("../domain/graph/polyfill_plan.zig");
const transpile_mod = @import("../../transpile.zig");
const compat = @import("../../transformer/transformer.zig").TransformOptions.compat;
const DefineEntry = @import("../../transformer/transformer.zig").DefineEntry;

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

    /// Sets every flag, so that a new one cannot be forgotten by a caller.
    pub fn applyTo(self: ReactNativeBoolPreset, options: anytype) void {
        inline for (@typeInfo(ReactNativeBoolPreset).@"struct".field_names) |name| @field(options, name) = @field(self, name);
    }
};
pub const RN_BOOL_PRESET: ReactNativeBoolPreset = .{};

/// The format of a bundle without an explicit one. The name of the output, if there is one, decides
/// first. Otherwise it is an ES module (D107), except for React Native: it runs its bundle as a classic
/// script, where every top-level variable is a property of the global object. One that has the name
/// of a global replaces it: `import ErrorUtils` took React Native its error handler.
pub fn defaultFormat(platform: Platform, code_splitting: bool, preserve_modules: bool, output: ?[]const u8) EmitOptions.Format {
    if (output) |name| if (output_format.ofFile(EmitOptions.Format, name)) |format| return format;
    return if (platform == .react_native and !code_splitting and !preserve_modules) .iife else .esm;
}

fn reportFormatConflicts(graph: *ModuleGraph, options: anytype) !void {
    const names = [_][]const u8{ options.output_filename, options.out_extension_js orelse "" };
    const messages = [_]?[]const u8{
        output_format.conflict(EmitOptions.Format, names[0], options.format),
        output_format.conflict(EmitOptions.Format, names[1], options.format),
        // With an explicit format it can be one of several outputs that share their options.
        if (options.format_is_default and (options.format == .esm or options.format == .cjs) and
            (options.global_name != null or options.globals.len > 0))
            "globalName and globals have no effect without a format that has a global name. Set the format to iife or umd"
        else
            null,
    };
    for (messages, [_][]const u8{ names[0], names[1], names[0] }) |message, name| if (message) |text| try graph.addOwnedDiagnostic(.{
        .code = .output_format_conflict,
        .severity = .warning,
        .message = text,
        .file_path = name,
        .span = @import("../../lexer/token.zig").Span.EMPTY,
        .step = .emit,
    });
}

/// What is wrong with a split build for this platform and format, or null. React Native loads one
/// file, and Hermes cannot run `import` and `export`. The formats that register their chunks work
/// for an app that loads further files itself. A dev build is one file even with splitting.
pub fn splittingConflict(platform: Platform, format: EmitOptions.Format, code_splitting: bool, preserve_modules: bool, dev_mode: bool) ?[:0]const u8 {
    if (platform != .react_native or !code_splitting or preserve_modules or dev_mode or format.isWrappedFormat()) return null;
    return "splitting does not work with platform react-native: React Native loads one file. " ++
        "Leave splitting out; import() works without it, the module is in the bundle and runs when import() is called. " ++
        "An app that loads further files itself can use splitting with format iife and set globalThis.__zntc_load_chunk to a function that loads a file by name and returns a promise.";
}

/// RN 프리셋에서 asset_registry 미지정 시 사용할 기본 AssetRegistry 모듈 경로.
/// 설치된 버전에 맞는 실제 경로는 자산을 읽을 때 정한다 (`loaders.assetRegistryPath`).
pub const RN_DEFAULT_ASSET_REGISTRY: []const u8 = @import("../domain/graph/assets.zig").default_asset_registry;

/// RN 프리셋의 기본 blockList 패턴. Metro의 `metro-config/defaults/exclusionList.js`와 동등.
/// 사용자가 추가 패턴 주면 이 기본값에 append된다.
pub const RN_DEFAULT_BLOCK_LIST: []const []const u8 = &.{
    "\\/android\\/app\\/build\\/",
    "\\/ios\\/Pods\\/",
    "\\/ios\\/build\\/",
    "\\/__tests__\\/",
    "\\/__fixtures__\\/",
};

pub const OutputExports = types.OutputExports;
pub const ModuleCache = @import("../ports/module_cache.zig").ModuleCache;

/// Module Federation 번들 옵션 (#3318 P1-1). 정의는 `types.zig`
/// (federation.zig ↔ bundler.zig circular import 회피, types 는 양쪽 공통).
pub const MfBundleConfig = types.MfBundleConfig;

/// The most threads a build takes without `--jobs`. Transforming and writing modules gains from
/// every core: a React Native app of 1,000 modules took 580 ms with 4 threads, 480 with 8 and
/// 425 with 12 (M4 Max). 16, with the efficiency cores, were not slower, and the memory stayed
/// the same within 1 percent. 4 used to be the limit because the threads got in each other's
/// way while they opened files; the filesystem adapter limits just that now. More than 16
/// threads have not been measured.
const max_default_threads = 16;

/// `--jobs` (`max_threads`) as the `async_limit` of an `Io`. A build gets its `Io` from outside
/// and cannot change it, so the owner, the CLI or the addon, sets the limit before the build
/// (#4004). The limit does not count the calling thread: with 1 job everything runs on that one.
/// A number that the user gives is taken as it is. Null: the number of cores is unknown, keep
/// the limit.
pub fn asyncLimitForJobs(max_threads: u32, cpu_count: ?usize) ?std.Io.Limit {
    if (max_threads != 0) return .limited(max_threads - 1);
    const cores = @max(1, cpu_count orelse return null);
    return .limited(@min(cores, max_default_threads) - 1);
}

test asyncLimitForJobs {
    const Limit = ?std.Io.Limit;
    try std.testing.expectEqual(@as(Limit, .limited(3)), asyncLimitForJobs(4, null));
    try std.testing.expectEqual(@as(Limit, .limited(0)), asyncLimitForJobs(1, 16));
    try std.testing.expectEqual(@as(Limit, .limited(99)), asyncLimitForJobs(100, 16));
    try std.testing.expectEqual(@as(Limit, null), asyncLimitForJobs(0, null));
    try std.testing.expectEqual(@as(Limit, .limited(0)), asyncLimitForJobs(0, 1));
    try std.testing.expectEqual(@as(Limit, .limited(7)), asyncLimitForJobs(0, 8));
    try std.testing.expectEqual(@as(Limit, .limited(max_default_threads - 1)), asyncLimitForJobs(0, 64));
}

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
    sourcemap_builder: ?*@import("../../codegen/sourcemap.zig").SourceMapBuilder = null,
    /// 다중 출력 파일. code_splitting=true일 때 사용. allocator 소유.
    /// null이면 단일 파일 모드 (output 필드 사용).
    outputs: ?[]OutputFile = null,
    /// A page hit keeps both output lists in one owned cache view.
    cached_page: ?page_cache.View = null,
    /// Multi-format emit 결과 (`BundleOptions.output.len >= 2` 시 사용). allocator 소유.
    /// null 이면 단일 format 모드 (`output`/`outputs` 필드 사용). 첫 entry 의 결과가
    /// `output` 필드에 alias 로 노출되어 backward-compat.
    outputs_by_format: ?[]types.FormatOutput = null,
    /// 빌드 중 발생한 진단 메시지들. deep copy — 내부 문자열도 allocator 소유.
    diagnostics: ?[]OwnedDiagnostic,
    /// Watch inputs, including worker subgraphs and explicit polyfills. Allocator owned.
    module_paths: ?[]const []const u8 = null,
    /// Those of module_paths that are real paths of regular files, as the resolver has found them.
    real_inputs: []const []const u8 = &.{},
    /// Loaded styles in the parent graph, independent of watch subscriptions.
    css_module_paths: []const []const u8 = &.{},
    /// Borrowed part of full_reload_inputs retained for the protectedInputs API.
    protected_inputs: []const []const u8 = &.{},
    /// Aliases the suffix of module_paths outside the parent's HMR registry.
    full_reload_inputs: []const []const u8 = &.{},
    /// The end of full_reload_inputs: files that do not exist, any of which
    /// would have satisfied an import that failed.
    missing_inputs: []const []const u8 = &.{},
    /// When a session began this build, by the clock that stamps files. What is written later may
    /// differ from what the build read.
    started: i96 = std.math.maxInt(i96),
    /// Folders in which a new file could be found instead of another one. Set by a session, see
    /// `IncrementalBundler.arrivals`.
    followed_folders: []const []const u8 = &.{},
    /// PR-3b-iii (lazy compilation): 이 빌드에서 미파싱 lazy seed 로 남은 동적 import
    /// 타겟들의 절대 경로(`graph.lazy_seeds[].path`). `lazy_compilation` 빌드에서만 채워짐
    /// (아니면 null). dev server 가 on-demand 라우트의 *역참조* 에 쓴다 — 요청된 청크 이름
    /// `<stem>-<pathhash>.js` 의 pathhash(=truncate(Wyhash(path))) 를 이 목록과 매칭해
    /// force-parse 할 seed 경로를 찾는다. allocator 소유 — `deinit` 이 해제.
    lazy_seed_paths: ?[]const []const u8 = null,
    /// dev mode: JS 모듈별 __zntc_register(...) 코드. HMR 모듈 단위 업데이트용.
    /// id로 매칭 (module_paths와 인덱스 대응 아님). allocator 소유.
    module_dev_codes: ?[]const ModuleDevCode = null,
    /// Their importers. Null without module codes.
    hot_importers: ?HotImporters = null,
    /// asset 파일 출력 (file/copy 로더). allocator 소유.
    /// JS 청크와 별도로 출력 디렉토리에 복사해야 하는 파일들.
    asset_outputs: ?[]OutputFile = null,
    /// RN AssetRegistry.registerAsset 호출에 emit 된 asset metadata.
    /// `rn-asset-copy` 가 bundle string 파싱 없이 직접 사용.
    /// allocator 소유 (strings + scales slice).
    rn_asset_metadata: ?[]RnAssetMetadata = null,
    /// metafile JSON (--metafile). allocator 소유.
    metafile_json: ?[]const u8 = null,
    /// Optional statistics, never part of JS output files or asset byte counts.
    mangle_report_json: ?[]const u8 = null,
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
    rename_snapshot: ?@import("../domain/symbol/symbol.zig").PreservedRenames = null,

    /// F5 보수적 fail-safe: `computeRenames` 가 실제로 실행됐으나(초기/fallback)
    /// `buildRenameSnapshot` 이 불완전 스냅샷을 폐기(null 반환)한 빌드를 표시한다.
    /// 이 경우 `rename_snapshot` 은 null 이지만 **reuse-hit 의 null 과 의미가 정반대** —
    /// reuse-hit 은 "새 deconflict 없음 → 기존 보존본 유지", invalidated 는 "fallback
    /// 재계산했는데 capture 실패 → 기존(stale) 보존본을 **drop** 해야 함"이다. caller
    /// (IncrementalBundler/watch)가 이 둘을 구분해, invalidated 면 preserved_renames 를
    /// 버려 다음 빌드가 또 fallback→capture 를 시도하게 한다. 이 플래그가 없으면 stale
    /// 보존본이 살아남아 다음 reuse-hit 에 잘못 주입될 수 있다(silent wrong-binding).
    rename_snapshot_invalidated: bool = false,

    /// The build ended before it looked at a file. Who watches keeps the files he follows.
    inputs_unknown: bool = false,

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

    pub const OwnedDiagnostic = @import("../ports/diagnostic.zig").OwnedDiagnostic;

    pub fn deinit(self: *const BundleResult, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
        if (self.sourcemap) |sm| allocator.free(sm);
        if (self.sourcemap_builder) |sm| sm.destroy(allocator);
        if (self.cached_page) |view| {
            view.deinit(allocator);
        } else if (self.outputs) |outs| {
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
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        for ([_][]const []const u8{ self.css_module_paths, self.followed_folders }) |paths| {
            for (paths) |path| allocator.free(path);
            allocator.free(paths);
        }
        allocator.free(self.real_inputs);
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
        if (self.hot_importers) |importers| importers.deinit(allocator);
        if (self.cached_page == null) if (self.asset_outputs) |outs| {
            for (outs) |o| {
                allocator.free(o.path);
                allocator.free(o.contents);
            }
            allocator.free(outs);
        };
        if (self.rn_asset_metadata) |metas| {
            for (metas) |m| graph_assets.freeRnAssetMetadata(allocator, m);
            allocator.free(metas);
        }
        if (self.metafile_json) |mf| allocator.free(mf);
        if (self.mangle_report_json) |json| allocator.free(json);
        if (self.rename_snapshot) |snap| {
            // arena 소유 — caller 가 move 하지 않았으면 여기서 해제. const-self 라 로컬
            // 복사본에 대고 deinit (arena 핸들은 값이라 복사돼도 같은 backing 을 가리킴).
            var s = snap;
            s.deinit();
        }
    }

    /// The watch set includes every resolver input. Deferred imports also
    /// need protection before a lazy build has loaded their source.
    pub fn protectInputs(self: *const BundleResult, disk: anytype) !void {
        try disk.protectFound(self.readPaths(), self.real_inputs);
        try disk.protectAll(self.lazy_seed_paths orelse &.{});
    }

    /// Every file this build read. The watch set also has names it only tried.
    pub fn readPaths(self: *const BundleResult) []const []const u8 {
        const paths = self.module_paths orelse return &.{};
        return paths[0 .. paths.len - self.missing_inputs.len];
    }

    pub fn requiresFullReload(self: *const BundleResult, changed: []const []const u8) bool {
        for (changed) |path| {
            if (@import("../../util/string_list.zig").contains(self.full_reload_inputs, path)) return true;
        }
        return false;
    }

    pub fn hasErrors(self: *const BundleResult) bool {
        return @import("../domain/diagnostic_policy.zig").firstError(self.getDiagnostics(), .all) != null;
    }

    pub fn getDiagnostics(self: *const BundleResult) []const OwnedDiagnostic {
        return self.diagnostics orelse &[_]OwnedDiagnostic{};
    }
};

/// react-refresh/runtime 의 entry 모듈(`react-refresh/runtime.js`) 경로인지 판별한다.
/// RN 의 setUpReactRefresh 가 `require('react-refresh/runtime')` 로 로드하는 바로 그 모듈이라,
/// 이 모듈의 dev_id 를 __zntc_resolveRefresh 에 넘겨야 동일 인스턴스를 공유할 수 있다.
/// (pnpm `.pnpm/react-refresh@.../node_modules/react-refresh/runtime.js` 도 endsWith 로 매칭.)
/// An app without React has nothing that could be refreshed.
fn usesReact(graph: *const ModuleGraph) bool {
    var modules = graph.modulesIterator();
    while (modules.next()) |module| if (package_path.isBelow(module.path, "react")) return true;
    return false;
}

fn isReactRefreshRuntimePath(path: []const u8) bool {
    if (std.mem.indexOf(u8, path, "react-refresh") == null) return false;
    return std.mem.endsWith(u8, path, "/react-refresh/runtime.js") or
        std.mem.endsWith(u8, path, "\\react-refresh\\runtime.js");
}

const diagnosticSpanBelongsToSource = @import("../ports/diagnostic.zig").diagnosticSpanBelongsToSource;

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
    var cache = ResolveCache.init(alloc, .{
        .inputs = @import("../tests/test_helpers.zig").inputs,
    });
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
    var module = @import("../domain/graph/module.zig").Module.init(@fromBackingInt(0), "source.cjs");
    module.source = "value";
    try graph.modules.append(alloc, module);
    try graph.path_to_module.put(alloc, "source.cjs", @fromBackingInt(0));
    for ([_]@import("../../lexer/token.zig").Span{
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
pub fn copyDiagnostics(
    allocator: std.mem.Allocator,
    dest: []BundleResult.OwnedDiagnostic,
    src: []const types.BundlerDiagnostic,
    filled: *usize,
    graph: *ModuleGraph,
) !void {
    for (src) |d| {
        var validated_span: ?@import("../../lexer/token.zig").Span = null;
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
                    const source_info: @import("../../rich_diagnostic.zig").SourceInfo = .{ .source = module.source, .line_offsets = module.line_offsets };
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
        const stack = if (d.stack) |text| try allocator.dupe(u8, text) else null;
        errdefer if (stack) |text| allocator.free(text);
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
            .stack = stack,
        };
        filled.* += 1;
    }
}

/// A failed input still needs diagnostics and a complete watch set so that
/// the graph can be rebuilt once the file appears. Both outlive the graph.
fn snapshotInputs(
    allocator: std.mem.Allocator,
    graph: *ModuleGraph,
    linker: ?*const Linker,
    inputs: *Inputs,
) !BundleResult {
    var snapshot: BundleResult = .{ .output = "", .diagnostics = null };
    errdefer snapshot.deinit(allocator);
    const link_diags = if (linker) |l| l.fatal_diagnostics.items else &.{};
    const total = graph.diagnostics.items.len + link_diags.len;
    if (total > 0) {
        const diags = try allocator.alloc(BundleResult.OwnedDiagnostic, total);
        errdefer allocator.free(diags);
        var filled: usize = 0;
        errdefer for (diags[0..filled]) |*d| d.deinit(allocator);
        try copyDiagnostics(allocator, diags, graph.diagnostics.items, &filled, graph);
        try copyDiagnostics(allocator, diags, link_diags, &filled, graph);
        snapshot.diagnostics = diags;
    }
    try inputs.snapshot(graph, &snapshot);
    return snapshot;
}

/// The result of a build whose `buildStart` failed.
fn notStarted(allocator: std.mem.Allocator, lifecycle: *application.Lifecycle, hook_ctx: *const plugin_mod.HookContext) !BundleResult {
    var result: BundleResult = .{ .output = "", .outputs = &.{}, .diagnostics = null, .inputs_unknown = true };
    errdefer result.deinit(allocator);
    try addHookFailure(allocator, &result, hook_ctx.failure orelse .{
        .allocator = allocator,
        .plugin_name = "",
        .hook_name = "buildStart",
        .message = "Plugin hook failed",
        .file_path = "",
    });
    const failed = &result.diagnostics.?[0];
    lifecycle.finish(&.{
        .code = failed.code,
        .severity = failed.severity,
        .message = failed.message,
        .file_path = failed.file_path,
        .span = @import("../../lexer/token.zig").Span.EMPTY,
        .step = failed.step,
    });
    if (lifecycle.failed.failure) |failure| try addHookFailure(allocator, &result, failure);
    return result;
}

/// The hooks that run while the output is made. When one fails, the build has no output.
const OutputHooks = struct {
    graph: *ModuleGraph,
    ctx: plugin_mod.HookContext = .{},
    failed: bool = false,

    fn report(self: *OutputHooks, err: anytype) @TypeOf(err)!void {
        if (err != error.PluginFailed) return err;
        self.graph.addPluginFailureDiag(self.ctx.failure, "", @import("../../lexer/token.zig").Span.EMPTY, .emit);
        self.ctx.failure = null;
        self.failed = true;
    }
};

/// Adds what a plugin said when a hook failed before there was a graph or after its end.
fn addHookFailure(allocator: std.mem.Allocator, result: *BundleResult, failure: plugin_mod.PluginFailure) !void {
    const message = try failure.formatMessage(allocator);
    errdefer allocator.free(message);
    const file_path = try allocator.dupe(u8, failure.file_path);
    errdefer allocator.free(file_path);
    const stack = if (failure.stack.len > 0) try allocator.dupe(u8, failure.stack) else null;
    errdefer if (stack) |text| allocator.free(text);
    const before = result.getDiagnostics();
    const all = try allocator.alloc(BundleResult.OwnedDiagnostic, before.len + 1);
    @memcpy(all[0..before.len], before);
    all[before.len] = .{
        .code = .plugin_error,
        .severity = .@"error",
        .message = message,
        .file_path = file_path,
        .step = .emit,
        .suggestion = null,
        .stack = stack,
    };
    if (result.diagnostics) |old| allocator.free(old);
    result.diagnostics = all;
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

    const diagnostics = graph.runtime.diagnostics;
    const pct = @as(f64, @floatFromInt(nm)) * 100.0 / @as(f64, @floatFromInt(@max(total, 1)));
    diagnostics.emit(
        .raw,
        "[module_stats] module stats\n" ++
            "  total={d}  node_modules={d} ({d:.0}%)  has_semantic={d}  prepass_ran(transform_cache)={d}\n" ++
            "  wrap_kind: none={d} cjs={d} esm={d}\n" ++
            "  features: jsx={d} decorator={d} ts(ns|enum|import=|export=)={d}\n" ++
            "  plain(no jsx/deco/ts) in node_modules: none={d} cjs={d} esm={d}  | of which has_semantic={d}\n" ++
            "  module_type:",
        .{ total, nm, pct, has_sem, prepass_ran, w_none, w_cjs, w_esm, jsx, deco, ts_feat, plain_none_nm, plain_cjs_nm, plain_esm_nm, plain_nm_has_sem },
    );
    var hit = type_hist.iterator();
    while (hit.next()) |e| diagnostics.emit(.raw, " {s}={d}", .{ e.key_ptr.*, e.value_ptr.* });
    diagnostics.emit(.raw, "\n", .{});
}

/// metafile 의 모든 경로는 작업 폴더에서 시작한다. 번들러가 아는 출력 이름은 출력 폴더에서 시작한다.
const MetafilePaths = struct {
    arena: std.mem.Allocator,
    cwd: []const u8,
    outdir: []const u8,

    /// 플러그인이나 헬퍼의 모듈처럼 파일이 아닌 이름은 그대로 둔다.
    fn source(self: MetafilePaths, path: []const u8) ![]const u8 {
        return @import("../domain/symbol/build_path.zig").fromRoot(self.arena, self.cwd, path);
    }

    fn output(self: MetafilePaths, name: []const u8) ![]const u8 {
        return self.source(try std.fs.path.resolve(self.arena, &.{ self.cwd, self.outdir, name }));
    }
};

/// 링크를 푼 폴더 이름. 아직 없는 폴더는 있는 곳까지만 푼다.
fn realFolder(filesystem: fs.FileSystem, io: std.Io, arena: std.mem.Allocator, folder: []const u8) ![]const u8 {
    var known = folder;
    while (true) {
        if (filesystem.realpath(io, arena, known)) |real| {
            const rest = std.mem.trimStart(u8, folder[known.len..], "/\\");
            return std.fs.path.resolve(arena, &.{ real, rest });
        } else |_| known = std.fs.path.dirname(known) orelse return folder;
    }
}

const MetaReport = @import("../domain/emission/metafile.zig").Report;
const Contributions = @import("../domain/emission/metafile.zig").Contributions;

const MetafileWriter = struct {
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    paths: MetafilePaths,
    graph: *const ModuleGraph,
    linker: ?*const Linker,
    format: EmitOptions.Format,
    entries: std.AutoHashMapUnmanaged(ModuleIndex, []const u8) = .empty,
    outputs: std.StringHashMapUnmanaged(void) = .empty,

    fn append(self: MetafileWriter, text: []const u8) !void {
        try self.buf.appendSlice(self.allocator, text);
    }

    fn string(self: MetafileWriter, text: []const u8) !void {
        try appendJsonString(self.buf, self.allocator, text);
    }

    fn importPath(self: MetafileWriter, first: *bool, path: []const u8, kind: []const u8, external: bool) !void {
        if (!first.*) try self.append(", ");
        first.* = false;
        try self.append("{\"path\":");
        try self.string(if (external) path else try self.paths.output(path));
        try self.append(",\"kind\":");
        try self.string(kind);
        if (external) try self.append(",\"external\":true");
        try self.append("}");
    }

    fn write(self: *MetafileWriter, o: OutputFile, file: ?*Contributions) !void {
        const arena = self.paths.arena;
        const name = try self.paths.output(o.path);
        const seen = try self.outputs.getOrPut(arena, name);
        if (seen.found_existing) return; // identical sheets can share one name
        if (self.outputs.count() > 1) try self.append(",");
        try self.append("\n    ");
        try self.string(name);
        try self.append(": { \"bytes\": ");
        try appendInt(self.buf, self.allocator, o.contents.len);

        const entry = if (file) |f| if (f.entry) |index| self.graph.getModule(index) else null else null;
        if (o.public_entry_facade) |facade| {
            try self.append(", \"entryPoint\": ");
            try self.string(try self.paths.source(facade.source_path));
        } else if (entry) |m| {
            if (m.is_entry_point or m.dynamic_importers.items.len != 0) {
                try self.append(", \"entryPoint\": ");
                try self.string(try self.paths.source(m.path));
            }
        }

        try self.append(", \"inputs\": {");
        const sizes: Contributions.Sizes = if (file) |f| try f.sizes(o.contents) else .empty;
        var first = true;
        for (sizes.keys(), sizes.values()) |index, bytes| {
            const m = self.graph.getModule(index) orelse continue;
            if (bytes == 0 or m.path.len == 0) continue;
            if (!first) try self.append(", ");
            first = false;
            try self.string(try self.paths.source(m.path));
            try self.append(": { \"bytesInOutput\": ");
            try appendInt(self.buf, self.allocator, bytes);
            try self.append(" }");
        }

        try self.append("}, \"imports\": [");
        first = true;
        const static_kind = if (self.format == .esm) "import-statement" else "require-call";
        for (o.imports) |path| try self.importPath(&first, path, static_kind, false);
        // Some entries only import or re-export, and emit no module body.
        var modules: std.ArrayList(ModuleIndex) = .empty;
        try modules.appendSlice(arena, sizes.keys());
        if (entry) |m| if (!sizes.contains(m.index)) try modules.append(arena, m.index);
        for (modules.items) |index| {
            const m = self.graph.getModule(index) orelse continue;
            for (m.import_records) |rec| {
                if (rec.ts_elided or rec.added_by_linker) continue;
                if (rec.is_external) {
                    const kind: []const u8 = switch (rec.kind) {
                        .dynamic_import => "dynamic-import",
                        .require => "require-call",
                        .css_url => "url-token",
                        else => if (m.module_type == .css) "import-rule" else static_kind,
                    };
                    try self.importPath(&first, rec.externalName(), kind, true);
                } else if (rec.kind == .dynamic_import) {
                    const target = self.entries.get(rec.resolved) orelse continue;
                    if (!std.mem.eql(u8, target, o.path)) try self.importPath(&first, target, "dynamic-import", false);
                }
            }
        }

        try self.append("], \"exports\": [");
        var names: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (o.exports) |key| try names.put(arena, key, {});
        if (file) |f| for (f.extra_exports.items) |key| try names.put(arena, key, {});
        // The chunk's own export list records cross-chunk bindings. Include
        // the entry's public keys, resolving export * as in the JS writer.
        if (self.format == .esm) if (entry) |m| if (self.linker) |l| {
            var owned: std.ArrayList([]const u8) = .empty;
            defer {
                for (owned.items) |text| l.allocator.free(text);
                owned.deinit(l.allocator);
            }
            if (try l.buildFinalExports(true, m.index.toU32(), m.export_bindings, &owned)) |exports| {
                defer l.allocator.free(exports);
                const keys = @import("../domain/symbol/public_export_key.zig");
                for (exports) |e| {
                    const key = if (e.public_key_literal) |lit| try keys.fromLiteralSyntax(arena, lit) else try keys.fromSyntax(arena, e.exported);
                    try names.put(arena, try arena.dupe(u8, key.text), {});
                }
            }
        };
        std.mem.sort([]const u8, names.keys(), {}, types.stringLessThan);
        for (names.keys(), 0..) |key, i| {
            if (i != 0) try self.append(", ");
            try self.string(key);
        }
        try self.append("] }");
    }
};

/// metafile JSON을 생성한다 (esbuild 호환 형식).
/// inputs: 각 모듈의 경로, 바이트 수, import 목록
/// outputs: 출력 파일의 경로, 바이트 수, 포함된 입력 모듈
fn generateMetafileJson(
    allocator: std.mem.Allocator,
    paths: MetafilePaths,
    graph: *const @import("../domain/graph/graph.zig").ModuleGraph,
    single_name: []const u8,
    single_output: []const u8,
    multi_outputs: ?[]const OutputFile,
    css_outputs: []const OutputFile,
    report: *const MetaReport,
    linker: ?*const Linker,
    format: EmitOptions.Format,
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
        try appendJsonString(&buf, allocator, try paths.source(m.path));
        try buf.appendSlice(allocator, ": { \"bytes\": ");
        try appendInt(&buf, allocator, m.ownSource().len);
        // imports
        try buf.appendSlice(allocator, ", \"imports\": [");
        var first_imp = true;
        for (m.import_records) |rec| {
            // What linking adds for its own code is no import of the source.
            if (rec.is_external or rec.added_by_linker) continue;
            if (rec.resolved.isNone()) continue;
            const dep = graph.getModule(rec.resolved) orelse continue;
            if (!first_imp) try buf.appendSlice(allocator, ", ");
            first_imp = false;
            try buf.appendSlice(allocator, "{ \"path\": ");
            try appendJsonString(&buf, allocator, try paths.source(dep.path));
            try buf.appendSlice(allocator, ", \"kind\": ");
            try appendJsonString(&buf, allocator, @tagName(rec.kind));
            try buf.appendSlice(allocator, " }");
        }
        try buf.appendSlice(allocator, "] }");
    }

    try buf.appendSlice(allocator, "\n  },\n  \"outputs\": {");

    var writer: MetafileWriter = .{
        .allocator = allocator,
        .buf = &buf,
        .paths = paths,
        .graph = graph,
        .linker = linker,
        .format = format,
    };
    if (multi_outputs) |outs| {
        for (outs) |o| {
            if (report.get(o.metafile_index)) |file| if (file.entry) |entry| try writer.entries.put(paths.arena, entry, o.path);
        }
        for (outs) |o| try writer.write(o, report.get(o.metafile_index));
    } else if (single_output.len > 0) {
        try writer.write(.{ .path = single_name, .contents = single_output }, report.single);
    }
    for (css_outputs) |o| if (report.get(o.metafile_index)) |file| try writer.write(o, file);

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
const appendJsonString = @import("../../string_escape.zig").appendJsonString;

fn appendInt(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, val: usize) !void {
    var tmp: [20]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d}", .{val}) catch unreachable;
    try buf.appendSlice(allocator, s);
}

/// Instantiate the build use case with host defaults at the composition root.
/// A caller may override those defaults for any individual build.
pub fn Build(comptime Host: type) type {
    return struct {
        pub const BundleOptions = struct {
            /// Immutable for the lifetime of a build and its persistent resolver.
            filesystem: fs.FileSystem = Host.filesystem,
            runtime: @import("../ports/runtime.zig").Runtime = Host.runtime,
            entry_points: []const []const u8,
            format: EmitOptions.Format = .esm,
            /// Nobody asked for this format, see `defaultFormat`.
            format_is_default: bool = false,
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
            /// Whether plugins may emit chunks. `init` sets it to what the caller asked for: a dev build in
            /// one file has no `code_splitting`, but takes the module of such a chunk into that file.
            emitted_chunks: bool = false,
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
            manual_chunks_resolver: ?plugin_mod.ManualChunksResolveFn = null,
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
            emotion_auto_label: @import("../../transformer/transformer.zig").AutoLabelMode = .always,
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
            define: []const @import("../../transformer/transformer.zig").DefineEntry = &.{},
            /// legacy decorator 변환 (--experimental-decorators / tsconfig)
            experimental_decorators: bool = false,
            /// emitDecoratorMetadata: __metadata 호출 주입 (NestJS/Angular DI)
            emit_decorator_metadata: bool = false,
            /// `import { x } from 'mod'` cherry-pick 분해 매핑. babel-plugin-lodash 동등 (#2393).
            module_specifier_map: []const @import("../../transformer/transformer.zig").ModuleSpecifierMapEntry = &.{},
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
            ts_paths: []const @import("../../config.zig").TsConfig.PathEntry = &.{},
            /// Set by a host that prepares stylesheets.
            prepared_styles: types.PreparedStyles = .{},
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
            sourcemap: @import("../../codegen/sourcemap.zig").SourceMapOptions = .{},
            /// 출력 파일명 (소스맵 참조용)
            output_filename: []const u8 = "bundle.js",
            /// Host configuration files read before graph construction.
            config_inputs: []const []const u8 = &.{},
            /// What the host could not apply of its configuration, for the build result.
            config_warnings: []const @import("../../config.zig").TsConfig.Warning = &.{},
            /// 출력 디렉터리 (#3795). `watch()` worker 가 outputs[].path 를 outdir-relative 로
            /// 받아도 outdir 정보가 없으면 cwd 기준 fallback — JS 측 caller 가 명시한 outdir 와
            /// 어긋날 위험. 기본 빈 문자열 = "디렉터리 명시 없음". bundler 자체는 path 생성 시
            /// 이 필드를 보지 않고 (entry-relative 그대로), `watch.zig` 의 createFile 호출에서
            /// outdir 와 join 한다. metafile 에 적는 출력 경로도 여기서 시작한다.
            outdir: []const u8 = "",
            /// UTF-8 문자를 이스케이프하지 않고 그대로 출력 (--charset=utf8)
            charset_utf8: bool = false,
            /// 출력에 ASCII 가 아닌 글자를 두지 않는다 (--ascii-only). charset_utf8 이 우선한다.
            ascii_only: bool = false,
            /// 문자열 따옴표 (--quotes)
            quotes: @import("../../codegen/options.zig").QuoteStyle = .double,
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
            /// The page links the style sheets that the entries need at the start.
            page_links_css: bool = false,
            /// 확장자별 로더 오버라이드 (--loader:.png=file)
            loader_overrides: []const types.LoaderOverride = &.{},
            /// legal comments 처리 모드 (--legal-comments)
            legal_comments: types.LegalComments = .default,
            /// metafile JSON 생성 (--metafile)
            metafile: bool = false,
            /// Collect mangling statistics as owned JSON on BundleResult (#1760).
            mangle_report: bool = false,
            /// Compatibility for Zig callers. A non-null path requests collection only.
            /// The host owns the destination and decides whether to publish the report.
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
            jsx_runtime: @import("../../codegen/codegen.zig").JsxRuntime = .classic,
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
            module_store: ?*@import("../domain/graph/module_store.zig").PersistentModuleStore = null,
            /// Watcher 가 이번 rebuild 동안 변경됐다고 보고한 절대경로 set (Issue #1727 §3).
            /// 주입되면 `graph.buildIncremental` 이 set 에 없는 모듈의 mtime stat syscall 을 skip
            /// — cached mtime 을 신뢰. 수백 모듈 규모에서 graphDiscover 주 병목이었음.
            /// null 이면 initial build / CLI / 변경 정보 없음 → 전체 stat (기존 동작).
            changed_files: ?*const std.StringHashMapUnmanaged(void) = null,
            /// The numbers of modules in development bundles. IncrementalBundler owns them.
            module_numbers: ?*@import("../domain/graph/module_numbers.zig").ModuleNumbers = null,
            /// Compiled output cache. HMR/watch 에서 변경 안 된 모듈의 emit 을 스킵.
            /// IncrementalBundler 가 소유.
            compiled_cache: ?*@import("../domain/cache/compiled_cache.zig").CompiledOutputCache = null,
            /// Compatibility option for callers with a borrowed native cache.
            disk_module_cache: ?Host.cache.Borrowed = null,
            /// Borrowed, host-supplied cache. Takes precedence over disk configuration.
            module_cache: ?ModuleCache = null,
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
            preserved_renames: ?*@import("../domain/symbol/symbol.zig").PreservedRenames = null,
            /// perf/hmr-graph-topology-reuse Phase B — 위상(topology) 보존 모드.
            /// `external_graph` (initWithGraph) 와 함께일 때만 의미. true 면 (1) bundle() 이 매
            /// 빌드 graph 를 전량 clear(prepareForPreservedRebuild)하지 않고 graph.buildIncrementalPreserved
            /// 가 변경 모듈만 선택 재파싱(edge-reuse short-circuit, 위상 변화 시 내부 full fallback),
            /// (2) `transferModulesToStore` 를 비활성(graph 가 parse_arena 단독 owner — store 양도 0).
            /// IncrementalBundler.enable_persistence / RN watch worker 가 set. default false → Phase A 동작.
            preserve_topology: bool = false,
            /// 활성화할 디버그 로그 카테고리 (ZNTC_DEBUG env 와 합집합).
            /// 예: `&.{"compiled_cache", "hmr"}`. 카테고리 enum 은 `src/debug_category.zig` 참조.
            debug: []const []const u8 = &.{},
            /// --outbase: 엔트리 포인트 공통 기준 경로 (`[dir]` 의 시작). 진입점처럼 실제 절대 경로여야 한다.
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

            pub fn isPolyfill(self: *const BundleOptions, path: []const u8) bool {
                return @import("../../util/string_list.zig").contains(self.polyfills, path);
            }

            pub const AliasEntry = types.AliasEntry;
        };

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
            define_with_hot: []const DefineEntry = &.{},
            cache_binding: Host.cache.Binding = .{},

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

                // (#4595) 단일 번들 경로(아래 single_file)에서는 dynamic import 를 처리할 방법이
                // 인라인밖에 없다 — 청크로 분리할 chunk graph 가 애초에 없다. inline_dynamic_imports 를
                // 켜지 않으면 emitter(rewriteDynamicImportsSingleFile) 가 `import("./x")` 를 원문 그대로
                // 흘려보내 청크 분리·경로 재작성·진단이 셋 다 빠진 채 런타임에 반드시 깨진다(빌드는
                // 성공 보고 → 무증상 실패). esbuild(splitting:false)·
                // rolldown(codeSplitting:false) 모두 이 경우 dynamic import 를 인라인한다.
                //
                // 이 승격은 그동안 CLI(cli/options.zig) 프론트엔드에만 있어 NAPI/app 빌더 경로에서
                // 누락됐다(프론트엔드별 발산 → #4595). 모든 진입점(init/initWithResolveCache/
                // initWithGraph)이 통과하는 여기를 **단일 권위 지점**으로 삼아 드리프트를 원천 차단한다.
                // (CLI 의 중복 승격은 제거했고, `--no-inline-dynamic-imports` 명시 에러만 남겼다.)
                //
                // 게이트 근거:
                //  - code_splitting / preserve_modules: 각자 chunk 재작성 경로가 있어 건드리지 않는다.
                //  - dev_mode: lazy 청크(dev_split)만 여러 파일을 만든다. 나머지 dev 빌드는 한 파일이고
                //    `import()` 는 HMR 레지스트리에서 대상을 찾아 실행한다. 그래서 그때는 code_splitting 도
                //    끈다: 뒤의 모든 단계가 code_splitting 을 "출력 파일이 여럿" 으로 읽는다.
                //  - external dynamic import 는 resolved==.none 이라 인라인 대상에서 자연히 제외된다.
                //
                // 참고: 단일 번들에서 inline_dynamic_imports=false 는 "처리 불가능한 상태"이지 존중할
                // preference 가 아니다(어떤 번들러도 청크 없이 raw import 를 유지하지 못한다). 따라서
                // 여기서 true 로 정규화하는 것은 옵션을 override 하는 게 아니라 invalid 조합을 유일한
                // 유효값으로 normalize 하는 것이다. CLI 는 이 조합에 친절한 에러를 추가로 낸다.
                if (opts.code_splitting or opts.preserve_modules) opts.emitted_chunks = true;
                if (opts.dev_mode and !opts.lazy_compilation) opts.code_splitting = false;
                const single_file = !opts.code_splitting and (opts.dev_mode or !opts.preserve_modules);
                if (single_file) opts.inline_dynamic_imports = true;

                // An update redefines the exports of a module that is already running.
                if (opts.dev_mode) opts.configurable_exports = true;
            }

            pub fn initResolveCacheFromOptions(allocator: std.mem.Allocator, options: BundleOptions) ResolveCache {
                return ResolveCache.init(allocator, .{
                    .inputs = .{ .filesystem = options.filesystem, .builtins = Host.builtins },
                    .platform = options.platform,
                    .external_patterns = options.external,
                    .external_alias = options.external_alias,
                    .custom_conditions = options.conditions,
                    .preserve_symlinks = options.preserve_symlinks,
                    .resolve_symlink_siblings = options.resolve_symlink_siblings,
                    .disable_hierarchical_lookup = options.disable_hierarchical_lookup,
                    .alias = options.alias,
                    .ts_paths = options.ts_paths,
                    .prepared_styles = options.prepared_styles,
                    .fallback = options.fallback,
                    .block_list = options.block_list,
                    .resolve_extensions = options.resolve_extensions,
                    .main_fields = options.main_fields,
                    .packages_external = options.packages_external,
                    .node_paths = options.node_paths,
                });
            }

            /// Only a dev build answers `import.meta.hot`. Defined as undefined, the code behind it
            /// goes away, and so does what only that code imports.
            fn defineWithHot(allocator: std.mem.Allocator, opts: *const BundleOptions) []const DefineEntry {
                const hot: DefineEntry = .{ .key = "import.meta.hot", .value = "undefined" };
                if (opts.dev_mode) return &.{};
                for (opts.define) |entry| if (std.mem.eql(u8, entry.key, hot.key)) return &.{};
                return std.mem.concat(allocator, DefineEntry, &.{ opts.define, &.{hot} }) catch &.{};
            }

            pub fn init(allocator: std.mem.Allocator, options: BundleOptions) Bundler {
                var opts = options;
                applyPlatformPreset(&opts);
                return .{
                    .allocator = allocator,
                    .define_with_hot = defineWithHot(allocator, &opts),
                    .options = opts,
                    .resolve_cache = initResolveCacheFromOptions(allocator, opts),
                };
            }

            /// 외부에서 소유하는 ResolveCache를 사용하는 생성자.
            /// resolve_cache_ref 포인터를 저장하므로 얕은 복사 없이 원본을 직접 참조한다.
            pub fn initWithResolveCache(allocator: std.mem.Allocator, options: BundleOptions, rc: *ResolveCache) Bundler {
                var opts = options;
                applyPlatformPreset(&opts);
                return .{
                    .allocator = allocator,
                    .define_with_hot = defineWithHot(allocator, &opts),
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
            pub fn getResolveCache(self: *Bundler) *ResolveCache {
                return self.resolve_cache_ref orelse &self.resolve_cache;
            }

            pub fn deinit(self: *Bundler) void {
                if (self.resolve_cache_ref == null) {
                    self.resolve_cache.deinit();
                }
                // #3318 ④ combined seam 버퍼(컨테이너만; 원소 borrow).
                if (self.mf_eff_external) |x| self.allocator.free(x);
                if (self.mf_eff_globals) |x| self.allocator.free(x);
                self.allocator.free(self.define_with_hot);
                self.cache_binding.deinit();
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
            pub fn buildTransformOptionsBase(self: *const Bundler, format: EmitOptions.Format) @import("../../transformer/transformer.zig").TransformOptions {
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
                    .early_export_reads_undefined = self.options.platform == .react_native,
                    .native_async_module_boundaries = format == .esm and !self.options.dev_mode and
                        !self.options.code_splitting and !self.options.preserve_modules and
                        !self.options.unsupported.using and !self.options.unsupported.top_level_await and
                        !self.options.unsupported.async_await and !self.options.unsupported.generator,
                    .define = self.options.define,
                    .define_with_hot = self.define_with_hot,
                    .host_names = .{
                        .require = true,
                        // The writer of ES modules for Node declares a `require` of its own.
                        .needs_helper = format != .cjs and !(format == .esm and self.options.platform == .node),
                        .to_every_file = self.options.platform == .react_native,
                        .paths_in_meta = format == .esm and self.options.platform == .node,
                        // A preserved entry only opens the file with its code. That one is never the main file.
                        .main = if (self.options.platform != .node or self.options.preserve_modules) .unknown else switch (format) {
                            .cjs => .commonjs,
                            .esm => .esm,
                            else => .unknown,
                        },
                    },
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

            /// Adds the files with the licence comments of `outputs` (or of the single output,
            /// whose comments are `single`) and of the stylesheets in `files`. Takes over `single`.
            fn addLegalFiles(self: *const Bundler, files: *std.ArrayList(OutputFile), mode: types.LegalComments, outputs: []OutputFile, single: ?[]const u8) !void {
                if (single) |text| {
                    errdefer self.allocator.free(text);
                    const path = try legal_comments.separatePath(self.allocator, std.fs.path.basename(self.options.output_filename));
                    errdefer self.allocator.free(path);
                    try files.append(self.allocator, .{ .path = path, .contents = text, .kind = .asset });
                }
                const stylesheets = files.items.len - @intFromBool(single != null);
                for (outputs) |*file| try self.addLegalFile(files, file);
                for (0..stylesheets) |i| {
                    if (files.items[i].legal_text != null and mode == .linked) {
                        const file = &files.items[i];
                        // The name of a stylesheet follows from its contents.
                        var linked: std.ArrayList(u8) = .empty;
                        errdefer linked.deinit(self.allocator);
                        try linked.appendSlice(self.allocator, file.contents);
                        try legal_comments.appendLink(self.allocator, &linked, file.path);
                        const contents = try linked.toOwnedSlice(self.allocator);
                        self.allocator.free(file.contents);
                        file.contents = contents;
                    }
                    var file = files.items[i];
                    try self.addLegalFile(files, &file);
                    files.items[i].legal_text = null;
                }
            }

            fn addLegalFile(self: *const Bundler, files: *std.ArrayList(OutputFile), file: *OutputFile) !void {
                const text = file.legal_text orelse return;
                const path = try legal_comments.separatePath(self.allocator, file.path);
                errdefer self.allocator.free(path);
                try files.append(self.allocator, .{ .path = path, .contents = text, .kind = .asset });
                file.legal_text = null;
            }

            /// BundleOptions → EmitOptions 변환. 3개 경로(단일/splitting/dev)에서 공용.
            /// transformer 옵션 mirror 필드는 모두 `transform_options_base` 에서 derived —
            /// `self.options` 와 `base` 양쪽이 single source 두 곳이 되는 drift 위험 제거 (#1961 후속).
            /// `format` 은 **모듈이 변환된 기준 format** (= 그래프의 `transform_options_base` 를
            /// 만들 때 쓴 값). 보통 방출 format 과 같지만 multi-format 은 하나의 그래프를 여러
            /// format 으로 방출하므로 다르다 — 그 경우 이 인자는 그래프 기준값을 그대로 넘기고
            /// `emit_opts.format` 만 덮어쓴다. #4598 게이트가 그래프의 변환 결과를 따라가야 하기
            /// 때문이다 (emit 만 다른 값으로 계산하면 변환된 모듈과 어긋난다).
            pub fn makeEmitOptions(self: *const Bundler, format: EmitOptions.Format, graph: *ModuleGraph) EmitOptions {
                const base = self.buildTransformOptionsBase(format);
                return .{
                    .transform_options_base = base,
                    .format = format,
                    // transformer-mirror 필드는 base 에서 derived (single source).
                    .minify_whitespace = base.minify_whitespace,
                    .minify_syntax = base.minify_syntax,
                    .decl_coalesce_disabled = graph.runtime.flags.decl_coalesce_disabled,
                    .dead_toplevel_audit = graph.deadToplevelAudit(),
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
                    .ascii_only = self.options.ascii_only,
                    // The container of Module Federation is written around finished
                    // chunks, which it recognizes by their double quotes.
                    .quotes = if (self.options.mf != null and self.options.quotes == .single) .double else self.options.quotes,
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

            fn collectAuxiliaryInputs(self: *Bundler, io: std.Io, inputs: *Inputs) !void {
                const allocator = self.allocator;
                for (self.options.config_inputs) |path| try inputs.add(path);
                for (self.options.polyfills) |path| try inputs.add(path);
                if (self.options.mf == null and self.options.mf_sign_key_path == null) return;
                const cwd = @import("../domain/federation/federation.zig").cwdRealpath(self.options.filesystem, io, allocator);
                defer if (cwd) |dir| allocator.free(dir);
                const root = if (self.options.project_root.len > 0) self.options.project_root else null;
                if (self.options.mf_sign_key_path) |key| {
                    const path = try std.fs.path.resolve(allocator, &.{ cwd orelse ".", key });
                    defer allocator.free(path);
                    try inputs.add(path);
                }
                const mf = self.options.mf orelse return;
                for (mf.remotes) |kv| {
                    const remote = @import("../domain/federation/federation_emit.zig").parseRemote(kv);
                    const local = @import("../domain/federation/mf_contract.zig").resolveManifestPath(allocator, root, remote.entry) catch |err| switch (err) {
                        error.MfContractNetworkUnsupported => continue,
                        else => return err,
                    };
                    defer allocator.free(local);
                    const manifest = try std.fs.path.resolve(allocator, &.{ cwd orelse ".", local });
                    defer allocator.free(manifest);
                    // Include absent optional inputs: creating one changes validation too.
                    try inputs.add(manifest);
                    for ([_][]const u8{ ".integrity.json", ".integrity.json.sig" }) |suffix| {
                        const path = try std.mem.concat(allocator, u8, &.{ manifest, suffix });
                        defer allocator.free(path);
                        try inputs.add(path);
                    }
                }
            }

            /// 번들 파이프라인 실행: resolve → graph → emit.
            pub fn bundle(self: *Bundler, io: std.Io) !BundleResult {
                return self.runBundle(io, false, null);
            }

            /// The page publisher consumes file bytes and import metadata.
            /// It does not expose the emitter's in-memory compiler programs.
            pub fn bundlePage(self: *Bundler, io: std.Io) !BundleResult {
                if (self.resolve_cache_ref != null or self.external_graph != null or
                    self.options.disk_cache_dir == null or self.options.plugins.len != 0 or
                    self.options.module_cache != null or self.options.disk_module_cache != null or
                    self.options.module_store != null or self.options.dev_mode or
                    !self.options.filesystem.sameBackend(Host.filesystem))
                    return self.runBundle(io, true, null);

                // Use a fresh resolver so that no answer can come from an
                // earlier build without passing through the recording backend.
                var log: PageLog = .{ .allocator = self.allocator, .inner = self.options.filesystem, .base = self.options.prepared_styles.base };
                defer log.deinit();
                self.options.filesystem = log.filesystem();
                defer self.options.filesystem = log.inner;
                var resolver = initResolveCacheFromOptions(self.allocator, self.options);
                defer resolver.deinit();
                self.resolve_cache_ref = &resolver;
                defer self.resolve_cache_ref = null;
                return self.runBundle(io, true, &log);
            }

            fn restorePage(
                self: *Bundler,
                io: std.Io,
                id: [32]u8,
                graph: *ModuleGraph,
                auxiliary: *Inputs,
                discovery: application.Discovery,
                timings: BundleResult.BundleTimings,
                last: ?std.Io.Timestamp,
            ) !?BundleResult {
                const files = page_cache.restore(&self.cache_binding, io, self.allocator, id) orelse return null;
                errdefer files.deinit(self.allocator);
                // Rebuild input protection even when a new alias or symlink
                // names a file whose emitted bytes are identical.
                var result = try snapshotInputs(self.allocator, graph, null, auxiliary);
                result.cached_page = files;
                result.outputs = files.chunks;
                result.asset_outputs = files.assets;
                result.reparsed_modules = discovery.count;
                result.reparsed_paths = discovery.paths;
                result.timings = timings;
                if (last) |t| result.timings.emit_ns = @intCast(@max(0, t.untilNow(io, .awake).toNanoseconds()));
                return result;
            }

            fn runBundle(self: *Bundler, io: std.Io, page: bool, observations: ?*PageLog) !BundleResult {
                const filesystem = self.options.filesystem;
                const cache_owner = self.getResolveCache();
                if (!cache_owner.usesFilesystem(filesystem)) return error.FilesystemOwnerMismatch;
                if (self.external_graph) |existing| {
                    if (existing.resolve_cache != cache_owner) return error.ResolveCacheOwnerMismatch;
                    if (!filesystem.sameBackend(existing.filesystem)) return error.FilesystemOwnerMismatch;
                }
                const profile = @import("../../profile.zig");

                var t_graph: u64 = 0;
                var t_link: u64 = 0;
                var t_shake: u64 = 0;
                var t_emit: u64 = 0;

                var lifecycle = application.Lifecycle.init(self.options.plugins);
                defer lifecycle.deinit();
                defer lifecycle.finish(null);
                var start_ctx: plugin_mod.HookContext = .{};
                defer start_ctx.deinit();
                lifecycle.start(&start_ctx) catch |err| {
                    if (err != error.PluginFailed) return err;
                    return notStarted(self.allocator, &lifecycle, &start_ctx);
                };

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

                // The caller may have picked it already, from its own project root.
                const has_init_core = for (self.options.run_before_main) |path| {
                    if (std.mem.eql(u8, std.fs.path.basename(path), "InitializeCore.js")) break true;
                } else false;
                if (self.options.dev_mode and self.options.react_refresh and
                    self.options.platform == .react_native and !has_init_core)
                {
                    const entry_dir = if (self.options.entry_points.len > 0)
                        std.fs.path.dirname(self.options.entry_points[0]) orelse "."
                    else
                        ".";
                    const init_core_rel = "node_modules/react-native/Libraries/Core/InitializeCore.js";

                    auto_init_core_path = blk: {
                        // entry 의 import 가 찾는 것과 같은 react-native 여야 하므로 위로 올라가며 찾는다.
                        var ancestor: ?[]const u8 = entry_dir;
                        while (ancestor) |dir| : (ancestor = std.fs.path.dirname(dir)) {
                            const full = std.fs.path.join(self.allocator, &.{ dir, init_core_rel }) catch break :blk null;
                            // preserve_symlinks=true 에서는 runBeforeMain 도 Metro-style logical path 를
                            // 써야 한다. 여기서 realpath 로 주입하면 entry/import 경로의 logical
                            // react-native 와 별도 module id 가 되어 InitializeCore 가 중복 실행된다.
                            if (self.options.preserve_symlinks) {
                                if (filesystem.statFile(io, full)) |stat| {
                                    if (stat.kind == .file) break :blk full;
                                } else |_| {}
                            }
                            // 기본 경로는 fs.realpath 통과 (#1885: VirtualFS 호환).
                            if (filesystem.realpath(io, self.allocator, full)) |real| {
                                self.allocator.free(full);
                                break :blk real;
                            } else |_| {}
                            self.allocator.free(full);
                        }
                        // CWD 기준 탐색
                        if (self.options.preserve_symlinks) {
                            if (filesystem.statFile(io, init_core_rel)) |stat| {
                                if (stat.kind == .file) {
                                    break :blk self.allocator.dupe(u8, init_core_rel) catch break :blk null;
                                }
                            } else |_| {}
                        }
                        break :blk filesystem.realpath(io, self.allocator, init_core_rel) catch null;
                    };

                    if (auto_init_core_path) |init_path| {
                        const new_rbm = try self.allocator.alloc([]const u8, self.options.run_before_main.len + 1);
                        // InitializeCore를 맨 앞에 배치 (다른 run_before_main보다 먼저 실행)
                        new_rbm[0] = init_path;
                        @memcpy(new_rbm[1..], self.options.run_before_main);
                        self.options.run_before_main = new_rbm;
                    }
                }

                // --mangle-report (#1760) property harness. main linker path 에만 연결.
                // mangle_report_enabled=false 여도 storage 는 만들어 두지만 deinit/연결 skip.
                var mangle_collector: MangleReportCollector = .init(self.allocator);
                const mangle_report_enabled = self.options.mangle_report or self.options.mangle_report_path != null;
                defer if (mangle_report_enabled) mangle_collector.deinit();

                // PR-2 (#3459): 정적 remote import specifier 수집(metadata.zig 가
                // remote seam 합성 시 append) → emitHostInit async preload-gate.
                var mf_static_remotes: @import("../domain/federation/federation.zig").MfStaticRemotes = .{};
                defer mf_static_remotes.deinit(self.allocator);

                // #3318 ④: MF seam 단일 적용점(옵션 레이어가 아닌 번들러 1곳).
                // 소유/수명·watch 불변식은 `mf_eff_external` 필드 doc, 주입이
                // resolve 전이라 안전한 근거는 setExternalPatterns doc 참조.
                // 실패 시 명시 free(잔존 errdefer 0 → 소유권이 필드로 이전된
                // *뒤* bundle() 후속 try 실패해도 이중해제 없음). mf 없으면 미진입.
                if (self.options.mf) |mfb| {
                    const mfo = @import("../domain/federation/mf_options.zig");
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
                    // Only a graph transferred to the persistent module store
                    // will replay these resolutions. External graphs keep
                    // their own policy because they outlive this build.
                    owned_graph_storage.record_resolution_replay = self.options.module_store != null;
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
                const previous_rbm = graph.run_before_main_files;
                const previous_emit_store = graph.emit_store;
                graph.emit_store = @ptrCast(&emit_store);
                defer if (has_external_graph) {
                    graph.emit_store = previous_emit_store;
                    graph.run_before_main_files = previous_rbm;
                };
                graph.dev_mode = self.options.dev_mode;
                graph.incremental_mode = self.options.module_store != null or
                    self.options.changed_files != null or
                    self.options.compiled_cache != null;
                const runtime = self.options.runtime.snapshotForBuild(self.options.max_threads, self.options.debug);
                application.configureGraph(graph, &self.options, self.buildTransformOptionsBase(self.options.format), runtime);
                // A cached AST does not know what `--inject` binds in it.
                const selected_cache = if (self.options.inject.len == 0) self.cache_binding.select(self.allocator, io, &self.options) else null;
                const previous_cache = graph.disk_cache;
                const previous_hash = graph.disk_options_hash;
                const previous_id = graph.disk_compiler_build_id;
                const previous_load = graph.disk_load_enabled;
                defer if (has_external_graph) {
                    graph.disk_cache = previous_cache;
                    graph.disk_options_hash = previous_hash;
                    graph.disk_compiler_build_id = previous_id;
                    graph.disk_load_enabled = previous_load;
                };
                graph.disk_cache = selected_cache;
                graph.disk_load_enabled = false;
                if (selected_cache != null) {
                    const eo = self.makeEmitOptions(self.options.format, graph);
                    graph.disk_options_hash = @import("../domain/cache/compiled_cache.zig").computeDiskOptionsHash(&eo);
                    graph.disk_compiler_build_id = @import("../../build_id.zig").current();
                    graph.disk_load_enabled = true;
                }
                if (self.options.module_store) |store| store.pm_cjs_module_environments = graph.pm_cjs_module_environments;
                graph.lazy_compilation = self.options.lazy_compilation;
                graph.lazy_force_parse = self.options.lazy_force_parse;
                // RFC #3933 Sub-PR-B.2: external_graph 면 deinit skip (caller 보존).
                defer if (!has_external_graph) graph.deinitWithIo(io);
                defer if (graph.deadToplevelAudit()) |audit| audit.dump();

                const page_store = page and !has_external_graph and selected_cache != null and
                    self.cache_binding.canStoreBundle() and (observations != null or filesystem.sameBackend(Host.filesystem));
                const request = if (page_store and observations != null) page_cache.requestKey(graph, &self.options, io) else null;
                const discovery = blk: {
                    // Deserialization copies into module arenas. Once discovery
                    // joins the workers the packs need not survive linking.
                    defer self.cache_binding.finish(io);
                    if (request) |key| {
                        if (page_inputs.restore(&self.cache_binding, io, observations.?, key, graph.runtime.parallelism(self.options.max_threads))) |hit| {
                            graph_scope.end();
                            var cached = hit;
                            if (timer_last) |last| cached.timings.graph_ns = @intCast(@max(0, last.untilNow(io, .awake).toNanoseconds()));
                            return cached;
                        }
                    }
                    break :blk try application.discover(self.allocator, io, graph, &self.options, has_external_graph);
                };
                const reparsed_count = discovery.count;
                const reparsed_paths_out = discovery.paths;
                errdefer discovery.deinit(self.allocator);
                // Discovery starts from an empty list of diagnostics.
                for (self.options.config_warnings) |w| try graph.addOwnedDiagnostic(.{
                    .code = .read_error,
                    .severity = .warning,
                    .message = w.message,
                    .file_path = w.file,
                    .span = @import("../../lexer/token.zig").Span.EMPTY,
                    .step = .resolve,
                });
                try reportFormatConflicts(graph, &self.options);

                const current_rbm = self.options.run_before_main;
                const startup = try application.startupOrder(self.allocator, graph, current_rbm);
                if (startup.ptr != current_rbm.ptr) {
                    if (current_rbm.len > 0 and current_rbm.ptr != original_rbm.ptr) {
                        self.allocator.free(current_rbm);
                    }
                    self.options.run_before_main = startup;
                    // (#4586) graph.run_before_main_files 미러도 startup 으로 갱신 — 위 1323 스냅샷은
                    // 폴리필 merge *전* 값이라 stale. emitter/linker(appendRunBeforeMainCalls·
                    // collectUnifiedInput 의 mangle 제외)는 이 미러를 authoritative 로 읽으므로,
                    // 갱신하지 않으면 폴리필 RBM 의 래퍼 require/init 이 common 청크서 mangle 되고
                    // entry 는 canonical 을 참조 → `require_core_js_... is not a function`.
                    graph.run_before_main_files = startup;
                }

                // Worker 별도 빌드: new Worker(new URL(...)) 패턴에서 수집된 worker 경로를 독립 IIFE로 빌드
                var auxiliary = Inputs.init(self.allocator);
                defer auxiliary.deinit();
                try self.collectAuxiliaryInputs(io, &auxiliary);
                try auxiliary.collectGraph(io, graph, .parent);
                if (@import("../domain/diagnostic_policy.zig").firstSourceError(graph.diagnostics.items)) |index| {
                    var failure = try snapshotInputs(self.allocator, graph, null, &auxiliary);
                    errdefer failure.deinit(self.allocator);
                    graph_scope.end();
                    lifecycle.finish(&graph.diagnostics.items[index]);
                    if (lifecycle.failed.failure) |said| try addHookFailure(self.allocator, &failure, said);
                    failure.outputs = &.{};
                    failure.reparsed_modules = reparsed_count;
                    failure.reparsed_paths = reparsed_paths_out;
                    failure.rename_snapshot_invalidated = true;
                    return failure;
                }
                var worker_output_files: std.ArrayList(OutputFile) = .empty;
                defer worker_output_files.deinit(self.allocator);
                var worker_files_owned = true;
                defer if (worker_files_owned) {
                    for (worker_output_files.items) |file| {
                        self.allocator.free(file.path);
                        self.allocator.free(file.contents);
                    }
                };

                // codegen.emitNew lookup 용 per-module map. outer key = module 절대 경로 (graph 소유),
                // inner key = import_record specifier (graph 소유), value = worker chunk filename
                // (worker_state 소유). 본 map 은 reference 만 보관 — deinit 시 inner 만 정리.
                var worker_map_per_module: worker_build.WorkerMap = .empty;
                defer worker_build.freeWorkerMap(self.allocator, &worker_map_per_module);

                if (timer_last) |last| {
                    t_graph = @intCast(@max(0, last.untilNow(io, .awake).toNanoseconds()));
                    timer_last = std.Io.Timestamp.now(io, .awake);
                }
                graph_scope.end();

                const discovery_diagnostics = graph.diagnostics.items.len;
                const base_key = if (page_store) page_cache.key(graph, &self.options) else null;
                const has_workers = graph.worker_entries.items.len != 0;
                var page_key = if (!has_workers) base_key else null;
                if (page_key) |id| {
                    if (try self.restorePage(io, id, graph, &auxiliary, discovery, .{ .graph_ns = t_graph }, timer_last)) |cached| {
                        if (request) |key| page_inputs.remember(&self.cache_binding, io, observations.?, key, id, &cached);
                        return cached;
                    }
                }

                // ZNTC_DEBUG=module_stats → 모듈 분류 히스토그램 (docs/DEBUG.md §1).
                if (graph.runtime.trace.enabled(.module_stats)) dumpModuleStats(graph);

                // Candidate preparation does not create an entry root or execute any
                // helper. The live consumer pass activates it after tree-shaking.
                if (self.options.scope_hoist and !self.options.code_splitting and !self.options.preserve_modules and !self.options.dev_mode) {
                    var may_need_interop = false;
                    var modules = graph.modulesIterator();
                    while (modules.next()) |module| {
                        if (module.wrap_kind.isWrapped() or try @import("../domain/emission/runtime_helpers.zig").cjsEntryDescriptorCandidate(graph, module, self.options.format, self.options.output_exports)) {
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
                    if (may_need_dynamic) try @import("../domain/emission/runtime/runtime_dynamic_import_ast.zig").installCandidate(graph, io);
                    if (may_need_interop) try @import("../domain/emission/runtime/runtime_interop_ast.zig").installCandidate(graph, io, .{
                        .minify = self.options.minify_whitespace,
                        .es5 = self.options.unsupported.arrow,
                        .configurable_exports = self.options.configurable_exports,
                        .leaves_out_name = @import("../domain/linking/star_sources.zig").passesCommonJs(graph),
                    });
                }

                // Split ready namespaces consume the same registered descriptor role,
                // but the ordinary single-output candidate gate above excludes them.
                if (self.options.scope_hoist and self.options.code_splitting and
                    !self.options.preserve_modules and self.options.format != .esm and !self.options.dev_mode)
                {
                    var candidates = graph.modulesIterator();
                    while (candidates.next()) |candidate| {
                        if (!try @import("../domain/emission/runtime_helpers.zig").asyncReadyMarkerCandidate(graph, candidate) and
                            !try @import("../domain/emission/runtime_helpers.zig").splitDescriptorCandidate(graph, candidate, self.options.format, self.options.output_exports)) continue;
                        try @import("../domain/emission/runtime/runtime_interop_ast.zig").installCandidate(graph, io, .{
                            .minify = self.options.minify_whitespace,
                            .es5 = self.options.unsupported.arrow,
                            .configurable_exports = self.options.configurable_exports,
                            .leaves_out_name = @import("../domain/linking/star_sources.zig").passesCommonJs(graph),
                        });
                        break;
                    }
                }

                // First bounded self-namespace producer: main single-output path only.
                // The worker path intentionally retains the existing implementation.
                try @import("../domain/emission/runtime/self_namespace_ast.zig").lower(graph, .{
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
                var rename_snapshot_out: ?@import("../domain/symbol/symbol.zig").PreservedRenames = null;
                errdefer if (rename_snapshot_out) |*s| s.deinit();
                // F5: computeRenames 가 돌았지만 buildRenameSnapshot 이 불완전 스냅샷을 폐기(null)
                // 했을 때 true. caller 가 stale preserved 를 drop 하도록 신호.
                var rename_snapshot_invalidated = false;
                var link_scope = profile.begin(.link);
                var linker: ?Linker = if (self.options.scope_hoist or self.options.dev_mode) blk: {
                    var l = application.initLinker(self.allocator, graph, &self.options, .entry, &mf_static_remotes);
                    if (mangle_report_enabled) l.mangle_report = &mangle_collector;
                    l.module_io = io;
                    l = try linkAndLowerLegacyOwned(l);
                    errdefer l.deinit();
                    const names = try application.prepareNames(self.allocator, io, &l, &self.options, will_tree_shake);
                    rename_snapshot_out = names.snapshot;
                    rename_snapshot_invalidated = names.invalidated;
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
                var shaker: ?TreeShaker = null;
                defer if (shaker) |*active| active.deinit();
                defer if (linker) |*l| {
                    l.reachability = null;
                };
                if (will_tree_shake) {
                    shaker = try application.analyze(self.allocator, io, graph, &linker.?, self.options.entry_points);
                }
                if (linker) |*l| {
                    try application.prepareEmission(io, graph, l, &self.options, if (shaker) |*active| active else null);
                } else if (graph.entry_guard_invocations.items.len != 0) {
                    try @import("../domain/emission/runtime/runtime_entry_guard_ast.zig").activate(graph, null);
                }

                if (timer_last) |last| {
                    t_shake = @intCast(@max(0, last.untilNow(io, .awake).toNanoseconds()));
                    timer_last = std.Io.Timestamp.now(io, .awake);
                }
                shake_scope.end();

                // Only the post-shake selected, retained initializer can require a
                // waiter. Preserve the normal diagnostic result and emit no partial JS.
                var tla_publication_options = self.makeEmitOptions(self.options.format, graph);
                // makeEmitOptions leaves PM selection to the physical chunk caller.
                // Publication must use that same selected layout before emission too.
                tla_publication_options.preserve_modules = self.options.preserve_modules;
                const output_reachability: ?*const @import("../domain/analysis/reachability.zig").Reachability = if (linker) |*l|
                    (if (l.reachability) |*view| view else null)
                else
                    null;
                const lowered_tla_publication_blocked = try @import("../domain/emission/runtime/lowered_tla_publication.zig").diagnose(graph, &tla_publication_options, output_reachability);
                const async_require_blocked = try @import("../domain/analysis/async_require.zig").diagnose(graph, output_reachability);
                var native_disposal_publication_blocked = try @import("../domain/emission/runtime/native_async_disposal_publication.zig").diagnose(graph, &tla_publication_options, output_reachability, null);
                if (!native_disposal_publication_blocked and self.options.output.len > 1) {
                    for (self.options.output) |config| {
                        var layout = tla_publication_options;
                        layout.format = config.format;
                        if (try @import("../domain/emission/runtime/native_async_disposal_publication.zig").diagnose(graph, &layout, output_reachability, null)) {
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
                errdefer polyfill_scope.end();
                for (self.options.polyfills) |poly_path| {
                    const raw = filesystem.readBytes(io, self.allocator, poly_path, 10 * 1024 * 1024) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        const message = try std.fmt.allocPrint(self.allocator, "Cannot read polyfill file '{s}' ({s})", .{ poly_path, @errorName(err) });
                        defer self.allocator.free(message);
                        try graph.addOwnedDiagnostic(.{
                            .code = .read_error,
                            .severity = .@"error",
                            .blocks_output = true,
                            .file_path = poly_path,
                            .span = @import("../../lexer/token.zig").Span.EMPTY,
                            .step = .emit,
                            .message = message,
                        });
                        // No worker, script or asset may be emitted with a missing prelude.
                        var failure = try snapshotInputs(self.allocator, graph, if (linker) |*l| l else null, &auxiliary);
                        failure.outputs = &.{};
                        failure.reparsed_modules = reparsed_count;
                        failure.reparsed_paths = reparsed_paths_out;
                        failure.rename_snapshot_invalidated = true;
                        if (rename_snapshot_out) |*snapshot| snapshot.deinit();
                        polyfill_scope.end();
                        lifecycle.finish(&graph.diagnostics.items[graph.diagnostics.items.len - 1]);
                        return failure;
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
                        var result = transpile_mod.transpileWithRuntime(self.allocator, raw, poly_path, .{
                            .flow = self.options.flow,
                            .jsx_in_js = self.options.jsx_in_js,
                            // 폴리필도 verbatim 규칙을 따라야 함 — 그래야 번들 본체와 동일한 import 처리 정책.
                            .verbatim_module_syntax = self.options.verbatim_module_syntax,
                            .minify_whitespace = minify_ws,
                        }, graph.runtime) catch |err| {
                            // 트랜스파일 실패 시 원본 사용 — 단 진단 없이 조용히 넘어가면 minify 번들에
                            // 원본 주석/들여쓰기가 다시 새는 것을 알아챌 수 없으므로 경고를 남긴다(#3649 후속).
                            graph.runtime.diagnostics.emit(.warn, "zntc: polyfill '{s}' 트랜스파일 실패 ({s}), 원본 사용", .{ poly_path, @errorName(err) });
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
                        // Move code and release the remaining transpile metadata (#3649).
                        const code = result.code;
                        result.code = "";
                        result.deinit(self.allocator);
                        break :blk code;
                    } else raw;
                    errdefer self.allocator.free(content);
                    const path = try self.allocator.dupe(u8, poly_path);
                    errdefer self.allocator.free(path);
                    try polyfill_entries.append(self.allocator, .{
                        .name = basename,
                        .content = content,
                        .path = path,
                    });
                }
                polyfill_scope.end();

                var worker_state: worker_build.WorkerState = .{ .inputs = &auxiliary, .files = &worker_output_files };
                defer worker_state.deinit(self.allocator);
                try worker_build.buildWorkers(self, io, graph, output_reachability, original_rbm, polyfill_entries.items, &worker_state, &worker_map_per_module);

                if (has_workers and base_key != null and rename_snapshot_out == null and
                    graph.diagnostics.items.len == discovery_diagnostics and
                    (linker == null or linker.?.fatal_diagnostics.items.len == 0) and
                    !lowered_tla_publication_blocked and !async_require_blocked and !native_disposal_publication_blocked)
                {
                    page_key = page_cache.withWorkers(base_key.?, graph, &worker_map_per_module, worker_output_files.items);
                    if (page_key) |id| {
                        const timings: BundleResult.BundleTimings = .{ .graph_ns = t_graph, .link_ns = t_link, .shake_ns = t_shake };
                        if (try self.restorePage(io, id, graph, &auxiliary, discovery, timings, timer_last)) |cached| return cached;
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
                    const raw = try auxiliary.readRefresh(filesystem, io, entry_dir) orelse {
                        if (usesReact(graph)) graph.runtime.diagnostics.emit(.warn, "zntc: react-refresh not found — install react-refresh for HMR", .{});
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
                    defer self.allocator.free(raw);
                    const wrapped = std.mem.concat(self.allocator, u8, &.{ preamble, raw, epilogue }) catch break :blk;
                    errdefer self.allocator.free(wrapped);
                    try polyfill_entries.append(self.allocator, .{
                        .name = "react-refresh-runtime",
                        .content = wrapped,
                    });
                }

                refresh_scope.end();

                // 3. 번들 출력 생성
                var output_scope = profile.begin(.emit_output);
                var meta_arena = std.heap.ArenaAllocator.init(self.allocator);
                defer meta_arena.deinit();
                var report: MetaReport = .{ .arena = meta_arena.allocator() };
                const metafile: ?*MetaReport = if (self.options.metafile or self.options.analyze) &report else null;
                if (metafile) |meta| try meta.prepare(graph);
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
                    for (f) |o| o.deinit(self.allocator);
                    self.allocator.free(f);
                };
                const legal_mode = self.options.legal_comments.resolveDefault(self.options.dev_mode);

                // dev mode용 per-module codes + sourcemap
                var module_delta = false;
                var module_dev_codes_from_emit: ?[]const types.ModuleDevCode = null;
                var dev_sourcemap: ?[]const u8 = null;
                // Licence comments of the single output, for the file next to it.
                var legal_text: ?[]const u8 = null;
                errdefer if (legal_text) |text| self.allocator.free(text);
                // Lazy sourcemap builder (Issue #1727) — emit 단계에서 JSON 생성을 skip 하고 builder 를
                // BundleResult 로 이관. NAPI handle 이 캐시하고 `/bundle.js.map` 요청 시 직렬화.
                var dev_sourcemap_builder: ?*@import("../../codegen/sourcemap.zig").SourceMapBuilder = null;

                // Lazy compilation (RFC docs/RFC_LAZY_COMPILATION.md): dev_mode + code_splitting +
                // lazy_compilation 이면 단일 번들 경로 대신 아래 청크 경로로 우회한다. dev 의 단일번들
                // init lowering(__zntc_modules[dev_id])은 청크 경계를 못 넘으므로(issue #4038),
                // linker/emit 의 code_splitting 게이트가 splitting 시 프로덕션 init 으로 fallback 한다.
                // kill-switch — lazy_compilation=false(또는 code_splitting=false)면 기존 dev 단일 번들 100% 보존.
                const dev_split = self.options.dev_mode and self.options.code_splitting and self.options.lazy_compilation;
                const host_transform: ?@import("../domain/federation/federation_emit.zig").HostTransform = if (self.options.mf) |*mf| if (mf.remotes.len != 0) .{
                    .io = io,
                    .filesystem = filesystem,
                    .diagnostics = graph.runtime.diagnostics,
                    .mf = mf,
                    .cwd = if (self.options.project_root.len != 0) self.options.project_root else null,
                    .static_remotes = &mf_static_remotes,
                } else null else null;
                const host: ?emitter.HostTransform = if (host_transform) |*transform| transform.asTransform() else null;
                var output_hooks: OutputHooks = .{ .graph = graph };
                defer output_hooks.ctx.deinit();
                if (lowered_tla_publication_blocked or native_disposal_publication_blocked or async_require_blocked) {
                    output = try self.allocator.dupe(u8, "");
                    outputs = try self.allocator.alloc(OutputFile, 0);
                } else if (self.options.dev_mode and !dev_split) {
                    // Dev mode: 프로덕션 파이프라인 재사용 (__commonJS/__esm 래핑 + HMR 런타임).
                    var dev_emit_opts = self.makeEmitOptions(self.options.format, graph);
                    dev_emit_opts.metafile = metafile;
                    dev_emit_opts.sourcemap.enable = true;
                    dev_emit_opts.dev_mode = true;
                    // 단일번들 dev 는 code_splitting=false 라 useDevModuleRegistry 가 lazy 와 무관히 true 지만,
                    // 일관성 위해 전파(단일번들 경로에서도 dev lowering 유지).
                    dev_emit_opts.lazy_compilation = self.options.lazy_compilation;
                    dev_emit_opts.react_refresh = self.options.react_refresh;
                    dev_emit_opts.collect_module_codes = self.options.collect_module_codes;
                    dev_emit_opts.skip_bundle_output = self.options.skip_bundle_output;
                    // An inline prelude or a worker URL cannot be delivered as a
                    // per-module HMR update. They need a complete parent bundle.
                    if (self.options.changed_files) |changed| {
                        if (auxiliary.changed(graph, changed)) dev_emit_opts.skip_bundle_output = false;
                    }
                    dev_emit_opts.polyfills = polyfill_entries.items;
                    dev_emit_opts.run_before_main = self.options.run_before_main;
                    dev_emit_opts.worker_map_per_module = &worker_map_per_module;
                    dev_emit_opts.host = host;
                    dev_emit_opts.hook_ctx = &output_hooks.ctx;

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

                    const emit_result = emitter.emitWithTreeShaking(
                        io,
                        self.allocator,
                        graph,
                        &dev_emit_opts,
                        if (linker) |*l| l else null,
                        null, // dev mode: tree-shaking 비활성
                    ) catch |err| failed: {
                        try output_hooks.report(err);
                        break :failed emitter.EmitResult{ .output = try self.allocator.dupe(u8, "") };
                    };
                    output = emit_result.output;
                    module_delta = emit_result.module_delta;
                    module_dev_codes_from_emit = emit_result.module_codes;
                    legal_text = emit_result.legal_text;
                    dev_sourcemap = emit_result.sourcemap;
                    dev_sourcemap_builder = emit_result.sourcemap_builder;
                } else if (self.options.code_splitting or self.options.preserve_modules) chunks: {
                    // Code splitting / preserve-modules 경로: 청크 그래프 생성 → 다중 파일 출력
                    var chunk_graph = if (self.options.preserve_modules)
                        try chunk_mod.generatePreserveModulesChunks(
                            self.allocator,
                            graph,
                            self.options.entry_points,
                            output_reachability,
                            self.options.preserve_modules_root,
                        )
                    else
                        chunk_mod.generateChunks(self.allocator, graph, self.options.entry_points, .{
                            .reachability = output_reachability,
                            .manual_chunks = self.options.manual_chunks,
                            .manual_resolver = self.options.manual_chunks_resolver,
                            .manual_resolver_ctx = self.options.manual_chunks_ctx,
                            .hook_ctx = &output_hooks.ctx,
                            .inline_dynamic_imports = self.options.inline_dynamic_imports,
                            .run_before_main = self.options.run_before_main,
                            .reg_split = self.options.format.isWrappedFormat() and !self.options.preserve_modules,
                            .shares_namespaces = !self.options.dev_mode,
                        }) catch |err| {
                            try output_hooks.report(err);
                            output = try self.allocator.dupe(u8, "");
                            outputs = try self.allocator.alloc(OutputFile, 0);
                            break :chunks;
                        };
                    defer chunk_graph.deinit();
                    try @import("../domain/emission/runtime/runtime_entry_guard_calls.zig").place(graph, &chunk_graph);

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

                    var emit_opts = self.makeEmitOptions(self.options.format, graph);
                    emit_opts.metafile = metafile;
                    emit_opts.preserve_modules = self.options.preserve_modules;
                    emit_opts.preserve_modules_root = self.options.preserve_modules_root;
                    emit_opts.hook_ctx = &output_hooks.ctx;
                    emit_opts.polyfills = polyfill_entries.items;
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

                    if (self.options.mf) |*mf| emit_opts.entry_name_salt = mf.containerHash();

                    // CSS 코드스플리팅 계획을 emitChunks *전* 에 세워, 시트를 불러오는 코드를
                    // content-hash 계산 전에 넣는다(JS 청크 해시 무결성). CSS 실패는 번들 실패로
                    // 번지지 않게 흡수(기존 css emit 의 관용과 동일).
                    const css_emit = @import("../domain/emission/css_emitter.zig");
                    var css_plan: ?[]css_emit.CssChunkPlanEntry = null;
                    errdefer if (css_plan) |p| {
                        for (p) |e| e.deinit(self.allocator);
                        self.allocator.free(p);
                    };
                    var css_hrefs: ?[]?[]const u8 = null;
                    errdefer if (css_hrefs) |h| self.allocator.free(h);
                    var css_sheets: ?css_emit.ChunkSheets = null;
                    defer if (css_sheets) |sheets| sheets.deinit(self.allocator);
                    if (!self.options.preserve_modules) {
                        css_plan = css_emit.planCssChunks(self.allocator, graph, &chunk_graph, self.options.css_names, legal_mode, metafile) catch null;
                        if (css_plan) |p| {
                            css_hrefs = css_emit.planChunkHrefs(self.allocator, p, chunk_graph.chunkCount()) catch null;
                            emit_opts.chunk_css_hrefs = css_hrefs;
                            if (p.len > 0) if (css_hrefs) |hrefs| {
                                css_sheets = try css_emit.planChunkSheets(self.allocator, &chunk_graph, hrefs);
                                emit_opts.chunk_css_sheets = css_sheets.?.lists;
                                emit_opts.page_links_css = self.options.page_links_css;
                            };
                        }
                    }

                    if (try @import("../domain/emission/runtime/native_async_disposal_publication.zig").diagnose(graph, &emit_opts, output_reachability, &chunk_graph)) {
                        output = try self.allocator.dupe(u8, "");
                        outputs = try self.allocator.alloc(OutputFile, 0);
                    } else outputs = emitter.emitChunksWithHost(
                        io,
                        self.allocator,
                        graph,
                        &chunk_graph,
                        &emit_opts,
                        if (linker) |*l| l else null,
                        host,
                    ) catch |err| failed: {
                        try output_hooks.report(err);
                        output = try self.allocator.dupe(u8, "");
                        break :failed try self.allocator.alloc(OutputFile, 0);
                    };
                    errdefer if (outputs) |outs| {
                        for (outs) |o| o.deinit(self.allocator);
                        self.allocator.free(outs);
                    };
                    _ = try output_collision.diagnoseChunks(graph, outputs.?);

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
                        mf_manifest = try @import("../domain/federation/federation_emit.zig").wrapContainer(filesystem, io, self.allocator, outputs.?, mf, graph, &chunk_graph, css_hrefs, self.options.public_path);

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
                        var emit_opts = self.makeEmitOptions(self.options.format, graph);
                        emit_opts.metafile = if (i == 0) metafile else null;
                        emit_opts.format = cfg.format;
                        emit_opts.hook_ctx = &output_hooks.ctx;
                        emit_opts.polyfills = polyfill_entries.items;
                        emit_opts.worker_map_per_module = &worker_map_per_module;
                        if (self.options.sourcemap.enable) emit_opts.sourcemap.enable = true;
                        const nothing: emitter.EmitResult = .{ .output = "" };
                        const emit_result = if (output_hooks.failed) nothing else emitter.emitWithTreeShaking(
                            io,
                            self.allocator,
                            graph,
                            &emit_opts,
                            if (linker) |*l| l else null,
                            output_reachability,
                        ) catch |err| failed: {
                            try output_hooks.report(err);
                            break :failed nothing;
                        };
                        by[i] = .{
                            .format = cfg.format,
                            .output = emit_result.output,
                            .sourcemap = emit_result.sourcemap,
                        };
                        // The formats contain the same modules.
                        if (legal_text == null) legal_text = emit_result.legal_text else if (emit_result.legal_text) |text| self.allocator.free(text);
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
                    var emit_opts = self.makeEmitOptions(self.options.format, graph);
                    emit_opts.metafile = metafile;
                    emit_opts.hook_ctx = &output_hooks.ctx;
                    emit_opts.polyfills = polyfill_entries.items;
                    emit_opts.worker_map_per_module = &worker_map_per_module;
                    emit_opts.host = host;
                    if (self.options.sourcemap.enable) emit_opts.sourcemap.enable = true;
                    const emit_result = emitter.emitWithTreeShaking(
                        io,
                        self.allocator,
                        graph,
                        &emit_opts,
                        if (linker) |*l| l else null,
                        output_reachability,
                    ) catch |err| failed: {
                        if (err == error.PluginFailed) try output_hooks.report(err);
                        // Emission can stumble over a module that already failed to
                        // transform. That module's own error says more than this one.
                        if (err == error.OutOfMemory or
                            @import("../domain/diagnostic_policy.zig").firstError(graph.diagnostics.items, .all) == null) return err;
                        break :failed emitter.EmitResult{ .output = try self.allocator.dupe(u8, "") };
                    };
                    output = emit_result.output;
                    legal_text = emit_result.legal_text;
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

                // Plugin: generateBundle 훅 — 번들 완료 후 모든 플러그인에 알림
                if (self.options.plugins.len > 0 and !output_hooks.failed) {
                    const runner = plugin_mod.PluginRunner.init(self.options.plugins);
                    const gen_outputs: []const emitter.OutputFile = if (outputs) |outs|
                        outs
                    else
                        &.{.{ .path = "bundle.js", .contents = output }};
                    // PR7-2c: emit_store 를 hook_ctx 로 전달 → generateBundle 의 this.getFileName(chunkRef)
                    // 가 back-fill 된 chunk 파일명을 반환(청킹 후라 확정).
                    output_hooks.ctx.emit_store = @ptrCast(&emit_store);
                    runner.runGenerateBundle(gen_outputs, &output_hooks.ctx) catch |err| try output_hooks.report(err);
                }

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
                const asset_outputs = try worker_build.collectGraphAssets(self, graph);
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
                const hot_importers = if (module_dev_codes) |codes| try HotImporters.init(self.allocator, graph, codes) else null;
                errdefer if (hot_importers) |importers| importers.deinit(self.allocator);

                // 5.6. CSS 번들 수집 (엔트리별 CSS 모듈 연결)
                var css_scope = profile.begin(.emit_css);
                defer css_scope.end();
                var css_output_files: std.ArrayList(OutputFile) = .empty;
                defer css_output_files.deinit(self.allocator);
                var css_files_owned = true;
                errdefer if (css_files_owned) {
                    for (css_output_files.items) |file| file.deinit(self.allocator);
                };
                {
                    const css_emit = @import("../domain/emission/css_emitter.zig");
                    if (css_chunk_files) |files| {
                        // code splitting: 청크별 CSS 를 그대로 사용 (소유권 이전).
                        for (files) |f| {
                            css_output_files.append(self.allocator, f) catch f.deinit(self.allocator);
                        }
                        self.allocator.free(files);
                        css_chunk_files = null;
                    } else {
                        // 비-splitting / preserve-modules: entry 당 단일 CSS (기존 동작).
                        for (self.options.entry_points) |ep| {
                            const resolved = graph.path_to_module.get(ep) orelse continue;
                            if (css_emit.emitCssBundle(self.allocator, graph, resolved, self.options.css_names, legal_mode, metafile)) |css_out| {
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
                    const single = legal_text;
                    legal_text = null;
                    try self.addLegalFiles(&css_output_files, legal_mode, outputs orelse &.{}, single);
                }

                // 7. Metafile JSON 생성 (--metafile / --analyze)
                var metafile_scope = profile.begin(.emit_metafile);
                const metafile_json: ?[]const u8 = if (metafile) |meta| json: {
                    const cwd = @import("../domain/federation/federation.zig").cwdRealpath(self.options.filesystem, io, meta.arena) orelse "";
                    break :json try generateMetafileJson(
                        self.allocator,
                        .{
                            .arena = meta.arena,
                            .cwd = if (std.fs.path.isAbsolute(cwd)) cwd else "",
                            .outdir = if (std.fs.path.isAbsolute(self.options.outdir))
                                try realFolder(self.options.filesystem, io, meta.arena, self.options.outdir)
                            else
                                self.options.outdir,
                        },
                        graph,
                        self.options.output_filename,
                        output,
                        outputs,
                        css_output_files.items,
                        meta,
                        if (linker) |*l| l else null,
                        if (self.options.output.len > 0) self.options.output[0].format else self.options.format,
                        if (self.options.mf) |*mf| mf else null,
                        self.options.mf_sign_key_path != null,
                    );
                } else null;
                metafile_scope.end();
                errdefer if (metafile_json) |json| self.allocator.free(json);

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
                        const sidecar = try @import("../domain/federation/mf_integrity.zig").buildSidecar(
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
                            const key_txt = filesystem.readBytes(io, self.allocator, keypath, 4096) catch
                                return error.MfSignKeyRead;
                            defer self.allocator.free(key_txt);
                            const trimmed = std.mem.trim(u8, key_txt, " \t\r\n");
                            const Dec = std.base64.standard.Decoder;
                            var seed: [32]u8 = undefined;
                            if ((Dec.calcSizeForSlice(trimmed) catch return error.MfSignKeyInvalid) != seed.len)
                                return error.MfSignKeyInvalid;
                            Dec.decode(&seed, trimmed) catch return error.MfSignKeyInvalid;
                            sig_json = try @import("../domain/federation/mf_integrity.zig").signSidecar(self.allocator, sidecar, seed);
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
                        if (executable_paths.contains(file.path)) try output_collision.report(graph, outputs orelse &.{}, file.path);
                    }
                    // The index borrows paths until all validation and allocation succeeds.
                    var first_by_path: std.StringHashMapUnmanaged(usize) = .empty;
                    defer first_by_path.deinit(self.allocator);
                    for (merged, 0..) |file, i| {
                        const slot = try first_by_path.getOrPut(self.allocator, file.path);
                        if (slot.found_existing) {
                            if (!std.mem.eql(u8, merged[slot.value_ptr.*].contents, file.contents))
                                try output_collision.report(graph, &.{}, file.path);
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

                // Snapshot diagnostics and watch inputs before releasing the graph. Names of output files
                // that collide are known only here.
                var inputs = try snapshotInputs(self.allocator, graph, if (linker) |*l| l else null, &auxiliary);
                errdefer inputs.deinit(self.allocator);

                // The collector borrows module paths. Snapshot them before the graph
                // transfers its modules to the incremental store. A report is optional
                // instrumentation, so allocation failure cannot invalidate the bundle.
                const mangle_report_json: ?[]const u8 = if (mangle_report_enabled and !module_delta and !inputs.hasErrors()) report: {
                    var total_bytes: usize = output.len;
                    if (outputs) |outs| {
                        total_bytes = 0;
                        for (outs) |o| total_bytes += o.contents.len;
                    }
                    mangle_collector.bundle_size_bytes = total_bytes;
                    var buffer = std.Io.Writer.Allocating.init(self.allocator);
                    defer buffer.deinit();
                    mangle_collector.writeJson(&buffer.writer) catch break :report null;
                    break :report buffer.toOwnedSlice() catch null;
                } else null;
                errdefer if (mangle_report_json) |json| self.allocator.free(json);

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

                const first_err = @import("../domain/diagnostic_policy.zig").buildError(
                    if (linker) |*l| l.fatal_diagnostics.items else &.{},
                    graph.diagnostics.items,
                );
                lifecycle.finish(first_err);
                if (lifecycle.failed.failure) |said| try addHookFailure(self.allocator, &inputs, said);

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

                const result: BundleResult = .{
                    .output = output,
                    .module_delta = module_delta,
                    .sourcemap = dev_sourcemap,
                    .sourcemap_builder = dev_sourcemap_builder,
                    .outputs = outputs,
                    .outputs_by_format = outputs_by_format,
                    .diagnostics = inputs.diagnostics,
                    .module_paths = inputs.module_paths,
                    .real_inputs = inputs.real_inputs,
                    .css_module_paths = inputs.css_module_paths,
                    .protected_inputs = inputs.protected_inputs,
                    .full_reload_inputs = inputs.full_reload_inputs,
                    .missing_inputs = inputs.missing_inputs,
                    .lazy_seed_paths = lazy_seed_paths,
                    .module_dev_codes = module_dev_codes,
                    .hot_importers = hot_importers,
                    .asset_outputs = final_asset_outputs,
                    .rn_asset_metadata = rn_asset_metadata_out,
                    .metafile_json = metafile_json,
                    .mangle_report_json = mangle_report_json,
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
                if (page_key) |id| {
                    if (page_cache.remember(&self.cache_binding, io, id, discovery_diagnostics, &result) and !has_workers) {
                        if (request) |key| page_inputs.remember(&self.cache_binding, io, observations.?, key, id, &result);
                    }
                }
                return result;
            }
        };
    };
}
