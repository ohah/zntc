//! NAPI build option parsing for `@zntc/core`.

const std = @import("std");
const zntc_lib = @import("zntc_lib");
const common = @import("common.zig");
const target_compat = @import("target_compat.zig");
const c = common.c;

const bundler_mod = zntc_lib.bundler;
const BundleOptions = bundler_mod.BundleOptions;
const Platform = zntc_lib.codegen.codegen.Platform;
const JsxRuntime = zntc_lib.codegen.codegen.JsxRuntime;
const EmitFormat = bundler_mod.emitter.EmitOptions.Format;
const SourceMap = zntc_lib.codegen.sourcemap;
const profile_mod = zntc_lib.profile;
const transformer_mod = zntc_lib.transformer.transformer;
const AutoLabelMode = transformer_mod.AutoLabelMode;
const DefineEntry = transformer_mod.DefineEntry;
const ModuleSpecifierMapEntry = transformer_mod.ModuleSpecifierMapEntry;
const compat = transformer_mod.TransformOptions.compat;
const config_mod = zntc_lib.config;
const TsConfig = config_mod.TsConfig;
const tsconfig_merge = zntc_lib.tsconfig_merge;

const native_alloc = common.nativeAlloc();

const throwError = common.throwError;
const getStringArg = common.getStringArg;
const getNamedProperty = common.getNamedProperty;
const getObjectBool = common.getObjectBool;
const getObjectBoolOptional = common.getObjectBoolOptional;
const getObjectUint32 = common.getObjectUint32;
const getObjectSafeInt = common.getObjectSafeInt;
const getObjectString = common.getObjectString;
const getObjectStringArray = common.getObjectStringArray;
const parseStringArray = common.parseStringArray;
const getObjectKeyValuePairs = common.getObjectKeyValuePairs;
const getObjectKeyValuePairsWithNullable = common.getObjectKeyValuePairsWithNullable;

/// `emotionAutoLabel` 옵션을 enum 값으로 파싱. JS 측에서 string ("never"/"always"/
/// "dev-only") 또는 boolean (legacy: false=never, true=always) 으로 보낼 수 있음.
/// 누락 시 기본 `.always`.
pub fn getAutoLabelMode(env: c.napi_env, obj: c.napi_value, alloc: std.mem.Allocator) AutoLabelMode {
    const val = getNamedProperty(env, obj, "emotionAutoLabel") orelse return .always;
    var ty: c.napi_valuetype = undefined;
    if (c.napi_typeof(env, val, &ty) != c.napi_ok) return .always;
    switch (ty) {
        c.napi_boolean => {
            var b: bool = true;
            _ = c.napi_get_value_bool(env, val, &b);
            return if (b) .always else .never;
        },
        c.napi_string => {
            const s = getStringArg(env, val, alloc) orelse return .always;
            defer alloc.free(s);
            if (std.mem.eql(u8, s, "never")) return .never;
            if (std.mem.eql(u8, s, "always")) return .always;
            if (std.mem.eql(u8, s, "dev-only")) return .dev_only;
            return .always;
        },
        else => return .always,
    }
}

/// `_sourceCopy: { originals, root }` of a host that builds from a private copy.
/// The strings belong to the lists of the caller.
pub fn getSourceCopy(
    env: c.napi_env,
    obj: c.napi_value,
    strings: *std.ArrayList([]const u8),
    arrays: *std.ArrayList([]const []const u8),
) error{OutOfMemory}!bundler_mod.types.SourceCopy {
    const value = getNamedProperty(env, obj, "_sourceCopy") orelse return .{};
    const root = getObjectString(env, value, "root", native_alloc) orelse return .{};
    strings.append(native_alloc, root) catch |err| {
        native_alloc.free(root);
        return err;
    };
    const originals = getObjectStringArray(env, value, "originals", native_alloc) orelse return .{};
    arrays.append(native_alloc, originals) catch |err| {
        for (originals) |name| native_alloc.free(name);
        native_alloc.free(originals);
        return err;
    };
    for (originals, 0..) |name, i| strings.append(native_alloc, name) catch |err| {
        for (originals[i..]) |rest| native_alloc.free(rest);
        return err;
    };
    var copy: bundler_mod.types.SourceCopy = .{ .originals = originals, .root = root };
    inline for (.{ "base", "top" }) |field| if (getObjectString(env, value, field, native_alloc)) |path| {
        strings.append(native_alloc, path) catch |err| {
            native_alloc.free(path);
            return err;
        };
        @field(copy, field) = path;
    };
    return copy;
}

/// `sourcemapMode` 옵션 (#2152) — `"linked"` / `"external"` / `"inline"` 한정.
/// 미지정 또는 invalid 면 `.linked` (default).
fn parseSourceMapMode(env: c.napi_env, obj: c.napi_value) SourceMap.SourceMapMode {
    var buf: [16]u8 = undefined;
    const val = getNamedProperty(env, obj, "sourcemapMode") orelse return .linked;
    var len: usize = 0;
    if (c.napi_get_value_string_utf8(env, val, &buf, buf.len, &len) != c.napi_ok) return .linked;
    return SourceMap.SourceMapMode.fromString(buf[0..len]) orelse .linked;
}

/// `logLevel` 옵션 (#2158) — `"silent"` / `"error"` / `"warning"` / `"info"` / `"debug"` / `"verbose"`.
/// 미지정 또는 invalid 면 `.warning` (default — errors + warnings 모두 emit).
pub const LogLevelFilter = struct { allow_errors: bool, allow_warnings: bool };
pub const LogFilterOptions = struct { filter: LogLevelFilter, limit: u32 };

fn parseLogLevelFilter(env: c.napi_env, obj: c.napi_value) LogLevelFilter {
    var buf: [16]u8 = undefined;
    const val = getNamedProperty(env, obj, "logLevel") orelse return .{ .allow_errors = true, .allow_warnings = true };
    var len: usize = 0;
    if (c.napi_get_value_string_utf8(env, val, &buf, buf.len, &len) != c.napi_ok) {
        return .{ .allow_errors = true, .allow_warnings = true };
    }
    const s = buf[0..len];
    if (std.mem.eql(u8, s, "silent")) return .{ .allow_errors = false, .allow_warnings = false };
    if (std.mem.eql(u8, s, "error")) return .{ .allow_errors = true, .allow_warnings = false };
    return .{ .allow_errors = true, .allow_warnings = true };
}

pub fn parseLogFilterOptions(env: c.napi_env, obj: c.napi_value) LogFilterOptions {
    return .{
        .filter = parseLogLevelFilter(env, obj),
        .limit = getObjectUint32(env, obj, "logLimit", 0),
    };
}

/// `outputExports` 옵션 (#2159) — `"auto"` / `"named"` / `"default"` / `"none"`.
/// 미지정 또는 invalid 면 `.auto` (Rollup default).
fn parseOutputExports(env: c.napi_env, obj: c.napi_value) bundler_mod.OutputExports {
    var buf: [16]u8 = undefined;
    const val = getNamedProperty(env, obj, "outputExports") orelse return .auto;
    var len: usize = 0;
    if (c.napi_get_value_string_utf8(env, val, &buf, buf.len, &len) != c.napi_ok) return .auto;
    return bundler_mod.OutputExports.fromString(buf[0..len]) orelse .auto;
}

fn resolveEntryPoint(alloc: std.mem.Allocator, path: []const u8) ?[]const u8 {
    // 0.16: realPathFileAlloc 는 [:0]u8(N+1). owned_strings 가 []const u8 로 free 하므로
    // sentinel 누락 size-mismatch → 정확 길이 dupe 후 원본 free (양 분기 동일 layout).
    const z = std.Io.Dir.cwd().realPathFileAlloc(common.io(), path, alloc) catch return alloc.dupe(u8, path) catch null;
    defer alloc.free(z);
    return alloc.dupe(u8, z) catch null;
}

// ─── runtimePolyfillPlan 객체 파싱 헬퍼 ───
// JS wrapper 가 8 개 parallel 배열 대신 단일 객체로 plan 을 넘기게 했으므로
// 여기서 한 번에 푼다. 길이 equality 같은 invariant 가 객체 구조에 자연스럽게 들어가
// 별도 검증이 필요 없다.

const RuntimePolyfillParseError = error{InvalidPlan} || std.mem.Allocator.Error;

// 호출처에서 alloc 은 항상 native_alloc 이라, 양쪽이 갈라지면 owned_strings 와
// 다른 allocator 로 free 시도해서 곧 망가진다. 시그니처에서 alloc 을 제거해
// 일관성을 강제한다.
fn ownPlanString(
    env: c.napi_env,
    elem: c.napi_value,
    key: [*:0]const u8,
    error_msg: [*:0]const u8,
    owned_strings: *std.ArrayList([]const u8),
) RuntimePolyfillParseError![]const u8 {
    const s = getObjectString(env, elem, key, native_alloc) orelse {
        _ = throwError(env, error_msg);
        return error.InvalidPlan;
    };
    errdefer native_alloc.free(s);
    try owned_strings.append(native_alloc, s);
    return s;
}

fn planArrayLen(env: c.napi_env, arr_val: c.napi_value, error_msg: [*:0]const u8) RuntimePolyfillParseError!u32 {
    var is_array: bool = false;
    _ = c.napi_is_array(env, arr_val, &is_array);
    if (!is_array) {
        _ = throwError(env, error_msg);
        return error.InvalidPlan;
    }
    var len: u32 = 0;
    _ = c.napi_get_array_length(env, arr_val, &len);
    return len;
}

fn parseRuntimePolyfillCandidatesArray(
    env: c.napi_env,
    plan_val: c.napi_value,
    owned_strings: *std.ArrayList([]const u8),
) RuntimePolyfillParseError![]const bundler_mod.runtime_polyfills.Candidate {
    const arr_val = getNamedProperty(env, plan_val, "candidates") orelse return &.{};
    const len = try planArrayLen(env, arr_val, "runtimePolyfillPlan.candidates must be an array");
    if (len == 0) return &.{};
    const buf = try native_alloc.alloc(bundler_mod.runtime_polyfills.Candidate, len);
    errdefer native_alloc.free(buf);
    for (0..len) |i| {
        var elem: c.napi_value = undefined;
        if (c.napi_get_element(env, arr_val, @intCast(i), &elem) != c.napi_ok) {
            _ = throwError(env, "runtimePolyfillPlan.candidates entry inaccessible");
            return error.InvalidPlan;
        }
        const feature = try ownPlanString(env, elem, "feature", "runtimePolyfillPlan.candidates[].feature missing", owned_strings);
        if (feature.len == 0) {
            _ = throwError(env, "runtimePolyfillPlan.candidates[].feature must be non-empty");
            return error.InvalidPlan;
        }
        const module = try ownPlanString(env, elem, "module", "runtimePolyfillPlan.candidates[].module missing", owned_strings);
        const path = try ownPlanString(env, elem, "path", "runtimePolyfillPlan.candidates[].path missing", owned_strings);
        buf[i] = .{ .feature = feature, .module = module, .path = path };
    }
    return buf;
}

fn parseRuntimePolyfillResolvedArray(
    env: c.napi_env,
    plan_val: c.napi_value,
    key: [*:0]const u8,
    owned_strings: *std.ArrayList([]const u8),
) RuntimePolyfillParseError![]const bundler_mod.runtime_polyfills.ResolvedModule {
    const arr_val = getNamedProperty(env, plan_val, key) orelse return &.{};
    const len = try planArrayLen(env, arr_val, "runtimePolyfillPlan resolved-module array must be an array");
    if (len == 0) return &.{};
    const buf = try native_alloc.alloc(bundler_mod.runtime_polyfills.ResolvedModule, len);
    errdefer native_alloc.free(buf);
    for (0..len) |i| {
        var elem: c.napi_value = undefined;
        if (c.napi_get_element(env, arr_val, @intCast(i), &elem) != c.napi_ok) {
            _ = throwError(env, "runtimePolyfillPlan resolved-module entry inaccessible");
            return error.InvalidPlan;
        }
        const module = try ownPlanString(env, elem, "module", "runtimePolyfillPlan resolved-module[].module missing", owned_strings);
        const path = try ownPlanString(env, elem, "path", "runtimePolyfillPlan resolved-module[].path missing", owned_strings);
        buf[i] = .{ .module = module, .path = path };
    }
    return buf;
}

fn parseRuntimePolyfillPlan(
    env: c.napi_env,
    opts_obj: c.napi_value,
    owned_strings: *std.ArrayList([]const u8),
    owned_string_arrays: *std.ArrayList([]const []const u8),
) RuntimePolyfillParseError!?bundler_mod.runtime_polyfills.Plan {
    const plan_val = getNamedProperty(env, opts_obj, "runtimePolyfillPlan") orelse return null;

    const mode_str = try ownPlanString(env, plan_val, "mode", "runtimePolyfillPlan.mode missing", owned_strings);
    const mode = bundler_mod.runtime_polyfills.Mode.fromString(mode_str) orelse {
        _ = throwError(env, "runtimePolyfillPlan.mode unknown");
        return error.InvalidPlan;
    };

    const candidates = try parseRuntimePolyfillCandidatesArray(env, plan_val, owned_strings);
    const entry_modules = try parseRuntimePolyfillResolvedArray(env, plan_val, "entry", owned_strings);
    const include = try parseRuntimePolyfillResolvedArray(env, plan_val, "include", owned_strings);

    var exclude: []const []const u8 = &.{};
    if (getNamedProperty(env, plan_val, "exclude")) |arr_val| {
        const parsed = parseStringArray(env, arr_val, native_alloc) orelse {
            _ = throwError(env, "runtimePolyfillPlan.exclude must be a string array");
            return error.InvalidPlan;
        };
        for (parsed) |s| try owned_strings.append(native_alloc, s);
        try owned_string_arrays.append(native_alloc, parsed);
        exclude = parsed;
    }

    return .{
        .mode = mode,
        .candidates = candidates,
        .entry_modules = entry_modules,
        .include = include,
        .exclude = exclude,
    };
}

/// BundleOptions 의 native_alloc-owned typed slices 일괄 free (#2396).
/// 내부 문자열은 owned_strings 가 소유 — 본 함수는 entry/target 배열 자체만 free.
/// 새 typed slice 옵션 추가 시 본 함수에 한 줄만 추가.
pub fn freeOptionsTypedSlices(opts: *const BundleOptions) void {
    if (opts.define.len > 0) native_alloc.free(opts.define);
    if (opts.module_specifier_map.len > 0) native_alloc.free(opts.module_specifier_map);
    if (opts.alias.len > 0) native_alloc.free(opts.alias);
    if (opts.external_alias.len > 0) native_alloc.free(opts.external_alias);
    if (opts.ts_paths.len > 0) {
        for (opts.ts_paths) |entry| {
            if (entry.targets.len > 0) native_alloc.free(entry.targets);
        }
        native_alloc.free(opts.ts_paths);
    }
    if (opts.config_warnings.len > 0) native_alloc.free(opts.config_warnings);
    if (opts.fallback.len > 0) native_alloc.free(opts.fallback);
    if (opts.globals.len > 0) native_alloc.free(opts.globals);
    if (opts.loader_overrides.len > 0) native_alloc.free(opts.loader_overrides);
    // #3318: mfb 의 dup 문자열 해제(freeMfBundle 단일 소스, CLI 와 공유).
    // ④ 로 seam 은 번들러가 하므로 NAPI 는 combined external/globals 를
    // 더 이상 할당 안 함 — opts.external/globals 는 기존 owned_string_
    // arrays/entries_buf 경로가 소유(여기 미해제, 이중해제 없음).
    if (opts.mf) |mfb| bundler_mod.mf_options.freeMfBundle(native_alloc, mfb);
    if (opts.runtime_polyfills) |plan| {
        if (plan.candidates.len > 0) native_alloc.free(plan.candidates);
        if (plan.entry_modules.len > 0) native_alloc.free(plan.entry_modules);
        if (plan.include.len > 0) native_alloc.free(plan.include);
    }
}

// tsconfig_holder is released before the build or worker starts.
fn copyConfigString(owned: *std.ArrayList([]const u8), value: []const u8, default: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, value, default)) return default;
    const copy = native_alloc.dupe(u8, value) catch return null;
    owned.append(native_alloc, copy) catch {
        native_alloc.free(copy);
        return null;
    };
    return copy;
}

/// `rnVersion` stands for React Native, too.
fn parsePlatform(env: c.napi_env, obj: c.napi_value) Platform {
    if (getObjectString(env, obj, "rnVersion", native_alloc)) |version| {
        native_alloc.free(version);
        return .react_native;
    }
    const name = getObjectString(env, obj, "platform", native_alloc) orelse return .browser;
    defer native_alloc.free(name);
    if (std.mem.eql(u8, name, "react-native")) return .react_native;
    return if (std.mem.eql(u8, name, "node")) .node else if (std.mem.eql(u8, name, "neutral")) .neutral else .browser;
}

fn explicitFormat(env: c.napi_env, obj: c.napi_value) ?EmitFormat {
    const name = getObjectString(env, obj, "format", native_alloc) orelse return null;
    defer native_alloc.free(name);
    return std.meta.stringToEnum(EmitFormat, name) orelse .esm;
}

fn defaultFormat(env: c.napi_env, obj: c.napi_value, platform: Platform) EmitFormat {
    const output = getObjectString(env, obj, "outfile", native_alloc) orelse getObjectString(env, obj, "outExtension", native_alloc);
    defer if (output) |name| native_alloc.free(name);
    return bundler_mod.defaultFormat(
        platform,
        getObjectBool(env, obj, "splitting", false),
        getObjectBool(env, obj, "preserveModules", false),
        output,
    );
}

/// outputFormat(buildOptions) → the format that a build with these options writes.
pub fn napiOutputFormat(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argc: usize = 1;
    var argv: [1]c.napi_value = undefined;
    if (c.napi_get_cb_info(env, info, &argc, &argv, null, null) != c.napi_ok or argc < 1)
        return throwError(env, "outputFormat requires options");
    const name = @tagName(explicitFormat(env, argv[0]) orelse defaultFormat(env, argv[0], parsePlatform(env, argv[0])));
    var value: c.napi_value = undefined;
    if (c.napi_create_string_utf8(env, name.ptr, name.len, &value) != c.napi_ok) return throwError(env, "failed to create format");
    return value;
}

/// Options of the bundler for a page. Only their defaults differ.
pub fn parsePageOptions(
    env: c.napi_env,
    opts_obj: c.napi_value,
    owned_strings: *std.ArrayList([]const u8),
    owned_string_arrays: *std.ArrayList([]const []const u8),
    source: *zntc_lib.server.watch_config.Source,
) ?BundleOptions {
    var opts = parseOptions(env, opts_obj, owned_strings, owned_string_arrays, source) orelse return null;
    const defaults = zntc_lib.app.build.default_bundle;
    inline for (.{
        .{ "splitting", "code_splitting" },
        .{ "entryNames", "entry_names" },
        .{ "chunkNames", "chunk_names" },
        .{ "cssNames", "css_names" },
    }) |names| {
        if (getNamedProperty(env, opts_obj, names[0]) == null) @field(opts, names[1]) = @field(defaults, names[1]);
    }
    return opts;
}

/// 옵션 파싱 함수. owned_strings/owned_string_arrays에 할당된 메모리를 추적.
/// 반환된 BundleOptions의 문자열은 owned 리스트가 소유.
pub fn parseBuildOptions(
    env: c.napi_env,
    opts_obj: c.napi_value,
    owned_strings: *std.ArrayList([]const u8),
    owned_string_arrays: *std.ArrayList([]const []const u8),
) ?BundleOptions {
    return parseOptions(env, opts_obj, owned_strings, owned_string_arrays, null);
}

/// With `source` the caller loads the tsconfig itself, from what is written there.
pub fn parseOptions(
    env: c.napi_env,
    opts_obj: c.napi_value,
    owned_strings: *std.ArrayList([]const u8),
    owned_string_arrays: *std.ArrayList([]const []const u8),
    source: ?*zntc_lib.server.watch_config.Source,
) ?BundleOptions {
    // 문자열 소유권 추적 헬퍼 (OOM 시 false 반환)
    const trackStr = struct {
        fn f(list: *std.ArrayList([]const u8), s: []const u8) bool {
            list.append(native_alloc, s) catch return false;
            return true;
        }
    }.f;
    const trackArr = struct {
        fn f(list: *std.ArrayList([]const []const u8), arr: []const []const u8) bool {
            list.append(native_alloc, arr) catch return false;
            return true;
        }
    }.f;

    // entryPoints
    const raw_entries = getObjectStringArray(env, opts_obj, "entryPoints", native_alloc) orelse return null;
    for (raw_entries) |e| if (!trackStr(owned_strings, e)) return null;
    if (!trackArr(owned_string_arrays, raw_entries)) return null;

    const entries = native_alloc.alloc([]const u8, raw_entries.len) catch return null;
    if (!trackArr(owned_string_arrays, entries)) return null;
    for (raw_entries, 0..) |e, i| {
        entries[i] = resolveEntryPoint(native_alloc, e) orelse return null;
        if (!trackStr(owned_strings, entries[i])) return null;
    }

    // rnVersion: 지정 시 react-native 플랫폼 함의 + 버전별 정밀 다운레벨 매트릭스(진실 소스 = RN 문서).
    // 형식 검증은 JS 측(index.ts)에서 수행 — 여기서 null 이면 blunt fromHermesPreset 으로 안전 fallback.
    const rn_version_str = getObjectString(env, opts_obj, "rnVersion", native_alloc);
    if (rn_version_str) |s| if (!trackStr(owned_strings, s)) return null;
    const rn_version_matrix: ?compat.UnsupportedFeatures = if (rn_version_str) |s| compat.fromReactNativeVersionSpec(s) else null;
    const platform = parsePlatform(env, opts_obj);
    const explicit_format = explicitFormat(env, opts_obj);
    const format = explicit_format orelse defaultFormat(env, opts_obj, platform);
    if (bundler_mod.splittingConflict(
        platform,
        format,
        getObjectBool(env, opts_obj, "splitting", false),
        getObjectBool(env, opts_obj, "preserveModules", false),
        getObjectBool(env, opts_obj, "devMode", false),
    )) |message| {
        _ = throwError(env, message);
        return null;
    }

    // #4438 디스크 캐시 (opt-in): cacheDir(경로) 우선, diskCache(bool)면 기본 node_modules/.cache/zntc.
    // bundler 가 이 경로로 내부 DiskModuleStore 를 생성/소유(disk_cache.init 이 root dupe — borrowed 안전).
    const cache_dir_str = getObjectString(env, opts_obj, "cacheDir", native_alloc);
    if (cache_dir_str) |s| if (!trackStr(owned_strings, s)) return null;
    const disk_cache_dir: ?[]const u8 = blk: {
        // 빈 cacheDir("")은 비활성으로 취급(main.zig env 가드 `dir.len > 0` 과 일관). cacheDir 우선.
        if (cache_dir_str) |s| if (s.len > 0) break :blk s;
        break :blk if (getObjectBoolOptional(env, opts_obj, "diskCache") orelse false) "node_modules/.cache/zntc" else null;
    };

    // external
    const external = getObjectStringArray(env, opts_obj, "external", native_alloc);
    if (external) |exts| {
        for (exts) |e| if (!trackStr(owned_strings, e)) return null;
        if (!trackArr(owned_string_arrays, exts)) return null;
    }

    // D105 PR-A: lazyForceParse — lazy 시에도 즉시 parse 할 동적타겟 절대경로 목록.
    // JS dev 서버의 on-demand 빌드가 요청된 seed 만 끌어올릴 때 쓴다.
    const lazy_force_parse = getObjectStringArray(env, opts_obj, "lazyForceParse", native_alloc);
    if (lazy_force_parse) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    // debug: 활성화할 디버그 로그 카테고리 목록 (ZNTC_DEBUG env 와 합집합).
    const debug_categories = getObjectStringArray(env, opts_obj, "debug", native_alloc);
    if (debug_categories) |cats| {
        for (cats) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, cats)) return null;
    }

    // profile / profileLevel / profileFormat: 프로세스 전역 `profile` 모듈 상태를 조작.
    // JS 에서 \{ profile: ["parse", "transform"], profileLevel: "detailed", profileFormat: "json" \}
    // 식으로 전달. env (ZNTC_PROFILE) 와 합집합. CLI `--profile=...` 와 동일한 의미.
    if (getObjectStringArray(env, opts_obj, "profile", native_alloc)) |cats| {
        for (cats) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, cats)) return null;
        profile_mod.resetCounters();
        profile_mod.addCategories(cats);
    }
    if (getObjectString(env, opts_obj, "profileLevel", native_alloc)) |lvl| {
        defer native_alloc.free(lvl);
        if (profile_mod.Level.fromString(lvl)) |parsed| {
            profile_mod.setLevel(parsed);
        }
    }
    // profileFormat 은 NAPI 반환 포맷 결정 — BundleOptions 에 별도 필드로 저장 (아래).

    // 문자열 옵션 헬퍼
    const ownStr = struct {
        fn f(e: c.napi_env, obj: c.napi_value, key: [*:0]const u8, list: *std.ArrayList([]const u8)) ?[]const u8 {
            const s = getObjectString(e, obj, key, native_alloc) orelse return null;
            list.append(native_alloc, s) catch {
                native_alloc.free(s);
                return null;
            };
            return s;
        }
    }.f;

    const banner_js = ownStr(env, opts_obj, "banner", owned_strings);
    const footer_js = ownStr(env, opts_obj, "footer", owned_strings);
    const intro_js = ownStr(env, opts_obj, "intro", owned_strings);
    const outro_js = ownStr(env, opts_obj, "outro", owned_strings);
    const global_name = ownStr(env, opts_obj, "globalName", owned_strings);
    const public_path = ownStr(env, opts_obj, "publicPath", owned_strings);
    const entry_names = ownStr(env, opts_obj, "entryNames", owned_strings);
    const chunk_names = ownStr(env, opts_obj, "chunkNames", owned_strings);
    const asset_names = ownStr(env, opts_obj, "assetNames", owned_strings);
    const css_names = ownStr(env, opts_obj, "cssNames", owned_strings);
    // assetRegistry: string (경로), null/undefined (플랫폼 프리셋 결정), false (명시적 off).
    // false를 구분하기 위해 boolean 타입을 별도 체크.
    const asset_registry: ?[]const u8 = blk: {
        if (getNamedProperty(env, opts_obj, "assetRegistry")) |v| {
            var t: c.napi_valuetype = undefined;
            _ = c.napi_typeof(env, v, &t);
            if (t == c.napi_boolean) {
                var b: bool = false;
                _ = c.napi_get_value_bool(env, v, &b);
                if (!b) break :blk null; // false → off (RN preset도 덮음)
            } else if (t == c.napi_string) {
                const s = getStringArg(env, v, native_alloc) orelse break :blk null;
                if (!trackStr(owned_strings, s)) return null;
                break :blk s;
            }
        }
        // 미지정 + RN 플랫폼 → 기본 경로. 그 외 → null.
        if (platform == .react_native) {
            break :blk bundler_mod.RN_DEFAULT_ASSET_REGISTRY;
        }
        break :blk null;
    };

    // JSX — string→enum 변환만 여기서. 최종 런타임/factory 결정은 tsconfig_merge 에 위임
    // (file/raw tsconfig 의 "jsx"/"jsxFactory" 등을 함께 고려).
    // 유효 vocab: "automatic" / "automatic-dev" / "classic" / "preserve"
    // (`transpile.zig::optionsFromJson` 의 enum-strict 동작과 일관). tsconfig vocab
    // ("react" / "react-jsx" / "react-jsxdev" / "react-native") 또는 typo 는 throw —
    // 이전 silent classic fallback 은 사용자 디버깅을 어렵게 했음.
    const jsx_str = ownStr(env, opts_obj, "jsx", owned_strings);
    const jsx_runtime_explicit: ?JsxRuntime = if (jsx_str) |s| blk: {
        if (JsxRuntime.fromString(s)) |r| break :blk r;
        // parseBuildOptions 반환 타입이 ?BundleOptions 라 throwError 의 napi_value 결과를 그대로
        // return 못 함 — discard 후 null 반환. caller 의 `orelse return throwError(...)` 가
        // already-pending exception 위에 다시 throw 시도하지만 NAPI spec 상 silent ignore 라 안전.
        _ = throwError(env, "invalid 'jsx' option (expected automatic / automatic-dev / classic / preserve)");
        return null;
    } else null;
    const jsx_factory = ownStr(env, opts_obj, "jsxFactory", owned_strings);
    const jsx_fragment = ownStr(env, opts_obj, "jsxFragment", owned_strings);
    const jsx_import_source = ownStr(env, opts_obj, "jsxImportSource", owned_strings);

    // inject
    const inject = getObjectStringArray(env, opts_obj, "inject", native_alloc);
    if (inject) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    // define: { "key": "value" } → []DefineEntry
    const define_pairs = getObjectKeyValuePairs(env, opts_obj, "define", native_alloc);
    var define_entries: []const DefineEntry = &.{};
    if (define_pairs) |pairs| {
        const defs = native_alloc.alloc(DefineEntry, pairs.len) catch return null;
        for (pairs, 0..) |pair, idx| {
            if (!trackStr(owned_strings, pair[0])) return null;
            if (!trackStr(owned_strings, pair[1])) return null;
            defs[idx] = .{ .key = pair[0], .value = pair[1] };
        }
        // pairs 배열 자체는 해제 (키/값은 owned_strings가 소유)
        native_alloc.free(pairs);
        define_entries = defs;
    }

    // moduleSpecifierMap: { 'lodash': 'lodash/{name}' } → []ModuleSpecifierMapEntry (#2393).
    // babel-plugin-lodash 등 cherry-pick 분해 generic 매핑.
    const msm_pairs = getObjectKeyValuePairs(env, opts_obj, "moduleSpecifierMap", native_alloc);
    var module_specifier_map: []const ModuleSpecifierMapEntry = &.{};
    if (msm_pairs) |pairs| {
        defer native_alloc.free(pairs);
        const msm_entries = native_alloc.alloc(ModuleSpecifierMapEntry, pairs.len) catch return null;
        for (pairs, 0..) |pair, idx| {
            if (!trackStr(owned_strings, pair[0])) return null;
            if (!trackStr(owned_strings, pair[1])) return null;
            msm_entries[idx] = .{ .module = pair[0], .template = pair[1] };
        }
        module_specifier_map = msm_entries;
    }

    // alias: { "from": "to" } → []AliasEntry (tsconfig paths 는 tsconfig 로드 후 아래에서 append).
    // `aliasExact: ["from1", "from2"]` — prefix-match 를 끄는 from 목록. wrapper 같은
    // 단일 파일 alias 가 subpath import 를 깨뜨리지 않도록 명시적 opt-in.
    const alias_pairs = getObjectKeyValuePairs(env, opts_obj, "alias", native_alloc);
    const alias_exact = getObjectStringArray(env, opts_obj, "aliasExact", native_alloc);
    if (alias_exact) |list| for (list) |item| if (!trackStr(owned_strings, item)) return null;
    defer if (alias_exact) |list| native_alloc.free(list);
    var alias_list: std.ArrayList(bundler_mod.types.AliasEntry) = .empty;
    if (alias_pairs) |pairs| {
        defer native_alloc.free(pairs);
        for (pairs) |pair| {
            if (!trackStr(owned_strings, pair[0])) return null;
            if (!trackStr(owned_strings, pair[1])) return null;
            const is_exact = blk: {
                if (alias_exact) |list| for (list) |ex| {
                    if (std.mem.eql(u8, ex, pair[0])) break :blk true;
                };
                break :blk false;
            };
            alias_list.append(native_alloc, .{
                .from = pair[0],
                .to = pair[1],
                .exact = is_exact,
            }) catch return null;
        }
    }

    // externalAlias: { "crypto": "crypto-browserify" } → []AliasEntry (#4616).
    // 해석에는 관여하지 않고 external 방출 시 지정자만 바꾼다 (rollup output.paths 대응).
    const ext_alias_pairs = getObjectKeyValuePairs(env, opts_obj, "externalAlias", native_alloc);
    var ext_alias_list: std.ArrayList(bundler_mod.types.AliasEntry) = .empty;
    if (ext_alias_pairs) |pairs| {
        defer native_alloc.free(pairs);
        for (pairs) |pair| {
            if (!trackStr(owned_strings, pair[0])) return null;
            if (!trackStr(owned_strings, pair[1])) return null;
            // #4616: 방출 문자열 리터럴에 그대로 들어가므로 검증 (빈 값·따옴표·백슬래시·개행).
            if (!bundler_mod.types.isValidExternalAliasTarget(pair[1])) continue;
            ext_alias_list.append(native_alloc, .{ .from = pair[0], .to = pair[1] }) catch return null;
        }
    }

    // fallback: { "crypto": "crypto-browserify", "fs": false } → []FallbackEntry
    // 값이 `false`면 빈 모듈, 문자열이면 해당 specifier로 재해석.
    const fallback_pairs = getObjectKeyValuePairsWithNullable(env, opts_obj, "fallback", native_alloc);
    var fallback_entries: []const bundler_mod.types.FallbackEntry = &.{};
    if (fallback_pairs) |pairs| {
        const fbs = native_alloc.alloc(bundler_mod.types.FallbackEntry, pairs.len) catch return null;
        for (pairs, 0..) |pair, idx| {
            if (!trackStr(owned_strings, pair[0])) return null;
            if (pair[1]) |v| if (!trackStr(owned_strings, v)) return null;
            fbs[idx] = .{ .from = pair[0], .to = pair[1] };
        }
        native_alloc.free(pairs);
        fallback_entries = fbs;
    }

    const global_pairs = getObjectKeyValuePairs(env, opts_obj, "globals", native_alloc);
    var globals: []const bundler_mod.types.GlobalEntry = &.{};
    if (global_pairs) |pairs| {
        const entries_buf = native_alloc.alloc(bundler_mod.types.GlobalEntry, pairs.len) catch return null;
        for (pairs, 0..) |pair, idx| {
            if (!trackStr(owned_strings, pair[0])) return null;
            if (!trackStr(owned_strings, pair[1])) return null;
            entries_buf[idx] = .{ .specifier = pair[0], .global_name = pair[1] };
        }
        native_alloc.free(pairs);
        globals = entries_buf;
    }

    // loader: { ".png": "file", ".svg": "text" } → []LoaderOverride
    const loader_pairs = getObjectKeyValuePairs(env, opts_obj, "loader", native_alloc);
    var loader_overrides: []const bundler_mod.types.LoaderOverride = &.{};
    if (loader_pairs) |pairs| {
        const overrides = native_alloc.alloc(bundler_mod.types.LoaderOverride, pairs.len) catch return null;
        var valid_count: usize = 0;
        for (pairs) |pair| {
            if (!trackStr(owned_strings, pair[0])) return null;
            if (!trackStr(owned_strings, pair[1])) return null;
            const parsed_loader = bundler_mod.types.ParsedLoader.fromString(pair[1]) orelse continue;
            overrides[valid_count] = .{
                .ext = pair[0],
                .loader = parsed_loader.loader,
                .module_type = parsed_loader.module_type,
            };
            valid_count += 1;
        }
        native_alloc.free(pairs);
        // unknown loader (`ParsedLoader.fromString → null`) skip 시 valid_count <
        // pairs.len → backing alloc(pairs.len) vs return-slice (valid_count) size
        // mismatch (`getStringArg` 와 동일 root cause, `c_allocator` silent /
        // `DebugAllocator` panic). valid_count==0 면 overrides 자체 누수도 발생.
        if (valid_count == 0) {
            native_alloc.free(overrides);
        } else {
            // LoaderOverride.ext 는 owned_strings borrow, .loader/.module_type 은
            // enum value — inner sub-alloc 없음. OOM catch 시 outer 만 free.
            loader_overrides = common.shrinkSlice(bundler_mod.types.LoaderOverride, native_alloc, overrides, valid_count) catch {
                native_alloc.free(overrides);
                return null;
            };
        }
    }

    const conditions = getObjectStringArray(env, opts_obj, "conditions", native_alloc);
    if (conditions) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    const resolve_extensions = getObjectStringArray(env, opts_obj, "resolveExtensions", native_alloc);
    if (resolve_extensions) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    const main_fields = getObjectStringArray(env, opts_obj, "mainFields", native_alloc);
    if (main_fields) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    const target_str = getObjectString(env, opts_obj, "target", native_alloc);
    if (target_str) |s| if (!trackStr(owned_strings, s)) return null;
    // JS side (browserslist 해석 등)에서 미리 계산한 unsupported bitmask가 있으면 우선.
    // 0이면 미설정으로 간주 — 어차피 unsupported=0은 esnext와 동일해서 target 기반 경로로 fallback해도 결과 동일.
    const unsupported_override = getObjectSafeInt(env, opts_obj, "unsupported", 0);
    // rnVersion 매트릭스가 최우선 (있으면 target/override 무시 — react-native 매트릭스가 지배).
    const unsupported: compat.UnsupportedFeatures = if (rn_version_matrix) |m|
        m
    else if (unsupported_override != 0)
        @bitCast(@as(compat.Bits, unsupported_override))
    else if (target_str) |s|
        // ES 버전이 아니면 엔진 매트릭스(`chrome80,safari14`)로 해석한다 — CLI 의 `--target=`
        // 과 같은 순서·같은 파서다. 예전엔 여기서 `.{}`(= esnext) 로 **조용히** 떨어져,
        // 엔진 이름 타겟을 준 빌드가 다운레벨 없이 나갔다 (#4602).
        // 해석 불가는 아래에서 throw — 조용한 esnext 는 그 자체가 원래 버그다.
        target_compat.unsupportedFromTargetSpec(s) orelse {
            var buf: [256]u8 = undefined;
            const msg = std.mem.printSentinel(
                &buf,
                "unknown target '{s}' (expected an ES version like es2020, or an engine matrix like chrome80,safari14,node16)",
                .{s[0..@min(s.len, 120)]},
                0,
            ) catch "unknown target";
            _ = common.throwError(env, msg);
            return null;
        }
    else
        .{};

    const outfile = ownStr(env, opts_obj, "outfile", owned_strings);
    // #3795 — `watch()` 경로에서 worker thread 가 outdir-relative output path 를 결합할 때 사용.
    // build/buildSync 는 JS 측 writeOutputFiles 가 처리하므로 bundler/emitter 는 이 필드를 보지 않음.
    const outdir = ownStr(env, opts_obj, "outdir", owned_strings);
    // Compared with the real paths of the entries.
    const outbase: ?[]const u8 = if (ownStr(env, opts_obj, "outbase", owned_strings)) |dir| blk: {
        const real = bundler_mod.fs.realpath(common.io(), native_alloc, dir) catch break :blk dir;
        if (!trackStr(owned_strings, real)) return null;
        break :blk real;
    } else null;
    const tsconfig_raw = ownStr(env, opts_obj, "tsconfigRaw", owned_strings);
    const tsconfig_path_js = ownStr(env, opts_obj, "tsconfigPath", owned_strings);

    // tsconfig 로드 + 머지 — JS 옵션이 명시적으로 설정된 필드가 우선 (ExplicitFlags 경로).
    // raw 우선 (esbuild 동등): `tsconfigRaw` 가 있으면 file 기반 path / 자동 탐색을 모두 무시.
    // raw parse 실패는 silent (빈 TsConfig) — JS 측이 NAPI 호출 전 사전 검증해 명시 에러를 던진다.
    // 머지 규칙은 `src/tsconfig_merge.zig` 의 공용 helper — transpile.zig 와 일관.
    var tsconfig_holder: TsConfig = .{};
    var autodiscovered_dir: ?[]const u8 = null;
    defer if (autodiscovered_dir) |d| native_alloc.free(d);
    const tsconfig_path_opt: ?[]const u8 = if (tsconfig_raw != null or source != null) null else tsconfig_path_js orelse blk: {
        // entry 가 하나라도 있으면 그 dirname 기준, 없으면 cwd ("." → dirname → ".") 부터 탐색.
        const start_path: []const u8 = if (entries.len > 0) entries[0] else ".";
        autodiscovered_dir = TsConfig.autodiscoverFromEntry(native_alloc, common.io(), start_path);
        break :blk autodiscovered_dir;
    };
    if (tsconfig_raw) |raw| {
        tsconfig_holder = TsConfig.parseFromString(native_alloc, raw) catch TsConfig{};
    } else if (tsconfig_path_opt) |p| {
        tsconfig_holder = TsConfig.loadForBuild(native_alloc, common.io(), p) catch return null;
    }
    defer tsconfig_holder.deinit();

    // Preserve the actual loader inputs before the temporary config is released.
    const extra_inputs = getObjectStringArray(env, opts_obj, "_configInputs", native_alloc) orelse &.{};
    defer if (extra_inputs.len > 0) native_alloc.free(extra_inputs);
    const config_inputs = native_alloc.alloc([]const u8, tsconfig_holder.input_paths.items.len + extra_inputs.len) catch return null;
    if (!trackArr(owned_string_arrays, config_inputs)) return null;
    for (tsconfig_holder.input_paths.items, 0..) |name, i| {
        config_inputs[i] = native_alloc.dupe(u8, name) catch return null;
        if (!trackStr(owned_strings, config_inputs[i])) return null;
    }
    for (extra_inputs, tsconfig_holder.input_paths.items.len..) |name, i| {
        config_inputs[i] = name;
        if (!trackStr(owned_strings, name)) return null;
    }

    const config_warnings = native_alloc.alloc(TsConfig.Warning, tsconfig_holder.warnings.items.len) catch return null;
    for (tsconfig_holder.warnings.items, config_warnings) |w, *copy| copy.* = .{
        .file = copyConfigString(owned_strings, w.file, "") orelse return null,
        .message = copyConfigString(owned_strings, w.message, "") orelse return null,
    };

    const explicit: tsconfig_merge.ExplicitFlags = .{
        .experimental_decorators = getObjectBoolOptional(env, opts_obj, "experimentalDecorators"),
        .emit_decorator_metadata = getObjectBoolOptional(env, opts_obj, "emitDecoratorMetadata"),
        .use_define_for_class_fields = getObjectBoolOptional(env, opts_obj, "useDefineForClassFields"),
        .verbatim_module_syntax = getObjectBoolOptional(env, opts_obj, "verbatimModuleSyntax"),
        .jsx_runtime = jsx_runtime_explicit,
        .jsx_factory = jsx_factory,
        .jsx_fragment = jsx_fragment,
        .jsx_import_source = jsx_import_source,
        .runnable = getObjectBool(env, opts_obj, "devMode", false) or getObjectBool(env, opts_obj, "_runnable", false),
    };
    if (source) |out| out.* = .{
        .project = tsconfig_path_js,
        .raw = tsconfig_raw,
        .explicit = explicit,
        .extra_inputs = config_inputs,
    };
    const merged_tsconfig = tsconfig_merge.merge(&tsconfig_holder, explicit);
    const experimental_decorators_eff = merged_tsconfig.experimental_decorators;
    const emit_decorator_metadata_eff = merged_tsconfig.emit_decorator_metadata;
    const use_define_for_class_fields_eff = merged_tsconfig.use_define_for_class_fields;
    const verbatim_module_syntax_eff = merged_tsconfig.verbatim_module_syntax;
    const jsx_runtime_eff = merged_tsconfig.jsx_runtime;
    const jsx_factory_eff = jsx_factory orelse (copyConfigString(owned_strings, merged_tsconfig.jsx_factory, "React.createElement") orelse return null);
    const jsx_fragment_eff = jsx_fragment orelse (copyConfigString(owned_strings, merged_tsconfig.jsx_fragment, "React.Fragment") orelse return null);
    const jsx_import_source_eff = jsx_import_source orelse (copyConfigString(owned_strings, merged_tsconfig.jsx_import_source, "react") orelse return null);

    const alias_entries: []const bundler_mod.types.AliasEntry = alias_list.toOwnedSlice(native_alloc) catch return null;
    // #4616: `alias` 와 **같은 소유권 계약**을 쓴다 — `toOwnedSlice` 로 넘기고
    // `freeOptionsTypedSlices` 가 해제한다. `.items` 를 그대로 넘기면 지역 ArrayList 의
    // 버퍼가 아무도 해제하지 않아 빌드 호출마다 샌다.
    const external_alias_entries: []const bundler_mod.types.AliasEntry =
        ext_alias_list.toOwnedSlice(native_alloc) catch return null;

    // tsconfig paths → resolver 의 ts_paths 로 전달 (alias 와 독립 경로).
    // TS 스펙대로 wildcard anywhere + 다중 후보 순차 시도를 resolver 가 담당.
    var ts_path_entries: []const TsConfig.PathEntry = &.{};
    if (tsconfig_path_opt != null and tsconfig_holder.paths.len > 0) {
        const dir_for_join = config_mod.tsconfigDirFromPath(tsconfig_path_opt.?);
        if (config_mod.resolveTsPaths(native_alloc, dir_for_join, &tsconfig_holder)) |resolved| {
            // target.prefix 로 join 된 절대 경로들을 tracker 에 등록 — opts 수명 동안 살아있도록.
            if (resolved.owned_strings.len > 0) {
                for (resolved.owned_strings) |s| if (!trackStr(owned_strings, s)) return null;
                if (!trackArr(owned_string_arrays, resolved.owned_strings)) return null;
            }
            ts_path_entries = resolved.entries;
            // entries 슬라이스와 각 entry.targets 슬라이스는 BundleOptions typed slice 정리 경로에서 해제.
        } else |_| {}
    }

    const out_extension_js = ownStr(env, opts_obj, "outExtension", owned_strings);
    const source_root = ownStr(env, opts_obj, "sourceRoot", owned_strings);
    const root_dir = ownStr(env, opts_obj, "rootDir", owned_strings);
    // 작업 폴더에서 시작하고 링크를 따라간다. 모듈의 경로도, CLI 가 넘기는 값도 그렇다.
    const preserve_modules_root: ?[]const u8 = if (ownStr(env, opts_obj, "preserveModulesRoot", owned_strings)) |given| root: {
        const resolved = resolveEntryPoint(native_alloc, given) orelse return null;
        if (!trackStr(owned_strings, resolved)) return null;
        break :root resolved;
    } else null;

    // quotes: "double" | "single" | "preserve"
    const quotes_str = getObjectString(env, opts_obj, "quotes", native_alloc);
    if (quotes_str) |s| if (!trackStr(owned_strings, s)) return null;
    const quotes = std.meta.stringToEnum(@FieldType(bundler_mod.BundleOptions, "quotes"), quotes_str orelse "double") orelse .double;

    // legalComments: "none" | "inline" | "eof" | "linked" | "external"
    // RN preset: 사용자가 명시 안 했으면 .none default (Metro 패턴 정합).
    const legal_str = getObjectString(env, opts_obj, "legalComments", native_alloc);
    if (legal_str) |s| if (!trackStr(owned_strings, s)) return null;
    const legal_comments: bundler_mod.types.LegalComments = if (legal_str) |s|
        bundler_mod.types.LegalComments.fromString(s) orelse .default
    else if (platform == .react_native)
        .none
    else
        .default;

    // globalIdentifiers: string[]
    const global_identifiers = getObjectStringArray(env, opts_obj, "globalIdentifiers", native_alloc);
    if (global_identifiers) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    // polyfills: string[]
    const polyfills = getObjectStringArray(env, opts_obj, "polyfills", native_alloc);
    if (polyfills) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    // runBeforeMain: string[]
    const run_before_main = getObjectStringArray(env, opts_obj, "runBeforeMain", native_alloc);
    if (run_before_main) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    const runtime_polyfill_plan = parseRuntimePolyfillPlan(env, opts_obj, owned_strings, owned_string_arrays) catch return null;

    // silentConsoleErrorPatterns: string[] (RegExp source strings)
    const silent_console_error_patterns = getObjectStringArray(env, opts_obj, "silentConsoleErrorPatterns", native_alloc);
    if (silent_console_error_patterns) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    // dropLabels: string[]
    const drop_labels = getObjectStringArray(env, opts_obj, "dropLabels", native_alloc);
    if (drop_labels) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    // emotionExtraCssSources / emotionExtraStyledSources: string[]
    const emotion_extra_css = getObjectStringArray(env, opts_obj, "emotionExtraCssSources", native_alloc);
    if (emotion_extra_css) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }
    const emotion_extra_styled = getObjectStringArray(env, opts_obj, "emotionExtraStyledSources", native_alloc);
    if (emotion_extra_styled) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    // styledComponentsMeaninglessFileNames: string[]
    const sc_meaningless = getObjectStringArray(env, opts_obj, "styledComponentsMeaninglessFileNames", native_alloc);
    if (sc_meaningless) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    // styledComponentsTopLevelImportPaths: string[]
    const sc_top_level = getObjectStringArray(env, opts_obj, "styledComponentsTopLevelImportPaths", native_alloc);
    if (sc_top_level) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }
    const styled_components_namespace = ownStr(env, opts_obj, "styledComponentsNamespace", owned_strings);
    const emotion_label_format = ownStr(env, opts_obj, "emotionLabelFormat", owned_strings);

    // pure: string[]
    const pure = getObjectStringArray(env, opts_obj, "pure", native_alloc);
    if (pure) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    // blockList: string[] (JS 쪽에서 RegExp는 .source로 변환해서 전달)
    const block_list = getObjectStringArray(env, opts_obj, "blockList", native_alloc);
    if (block_list) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    // nodePaths: string[]
    const node_paths = getObjectStringArray(env, opts_obj, "nodePaths", native_alloc);
    if (node_paths) |arr| {
        for (arr) |s| if (!trackStr(owned_strings, s)) return null;
        if (!trackArr(owned_string_arrays, arr)) return null;
    }

    // #3318: Module Federation. `mfRaw`(index.ts = JSON.stringify
    // (config.mf))를 JSON string 으로 받아 **CLI 와 동일 단일 소스**
    // (`mf_options`, applyZntcConfigJson arena+parseFromSliceLeaky 동형)로
    // **변환만** 한다. shared/remote external+글로벌 seam 유도는 옵션
    // 레이어가 아니라 **번들러 단일 지점(④, bundler.bundle())** — 여기선
    // BundleOptions.mf 만 세팅(CLI 와 대칭). mf 없으면 .mf=null(무회귀).
    // 메모리: `catch return null`(errdefer 무효)·호출자 null 시
    // freeOptionsTypedSlices 미실행. fromDto 실패는 내부 errdefer 가
    // 부분 mfb 해제(롤백 불요). ④ 로 seam 이 제거돼 leak window 는
    // 크게 줄었으나 *제로는 아님*: mfb 바인딩 *후* return literal 의
    // RN block_list `std.mem.concat/trackArr` 가 OOM 으로 `return null`
    // 하면 mfb 가 누수(RN+OOM 한정 — 이 파일 모든 null-path 가 동일
    // 패턴, 본 PR 범위 밖 파일전반 한계). 성공 mfb 는 BundleOptions.mf
    // 로 넘어가 freeOptionsTypedSlices 가 freeMfBundle.
    const mf_cfg: ?bundler_mod.mf_options.MfBundleConfig = blk: {
        const raw = getObjectString(env, opts_obj, "mfRaw", native_alloc) orelse break :blk null;
        defer native_alloc.free(raw);
        var mf_arena = std.heap.ArenaAllocator.init(native_alloc);
        defer mf_arena.deinit();
        const dto = std.json.parseFromSliceLeaky(zntc_lib.transpile.MfConfigDto, mf_arena.allocator(), raw, .{ .ignore_unknown_fields = true }) catch return null;
        zntc_lib.transpile.validateMf(&dto) catch return null;
        break :blk bundler_mod.mf_options.fromDto(native_alloc, &dto) catch return null;
    };

    const minify = getObjectBool(env, opts_obj, "minify", false);
    return .{
        .entry_points = entries,
        .config_inputs = config_inputs,
        .config_warnings = config_warnings,
        .format = format,
        .format_is_default = explicit_format == null,
        .platform = platform,
        .rn_version_matrix = rn_version_matrix,
        .disk_cache_dir = disk_cache_dir,
        .external = external orelse &.{},
        .mf = mf_cfg,
        .debug = debug_categories orelse &.{},
        .define = define_entries,
        .alias = alias_entries,
        .external_alias = external_alias_entries,
        .ts_paths = ts_path_entries,
        .source_copy = getSourceCopy(env, opts_obj, owned_strings, owned_string_arrays) catch return null,
        .fallback = fallback_entries,
        .block_list = blk: {
            const user = block_list orelse &.{};
            if (platform == .react_native) {
                const merged = std.mem.concat(native_alloc, []const u8, &.{ bundler_mod.RN_DEFAULT_BLOCK_LIST, user }) catch return null;
                if (!trackArr(owned_string_arrays, merged)) return null;
                break :blk merged;
            }
            break :blk user;
        },
        .minify_whitespace = if (minify) true else getObjectBool(env, opts_obj, "minifyWhitespace", false),
        .minify_identifiers = if (minify) true else getObjectBool(env, opts_obj, "minifyIdentifiers", false),
        .minify_syntax = if (minify) true else getObjectBool(env, opts_obj, "minifySyntax", false),
        // mf.exposes(remote) → expose=lazy 청크라 splitting 강제(CLI
        // options.zig 의 `if (mfb.exposes.len>0) opts.splitting=true` 미러).
        .code_splitting = getObjectBool(env, opts_obj, "splitting", false) or
            (if (mf_cfg) |m| m.exposes.len > 0 else false),
        // D105 PR-A: lazy on-demand 프리미티브 (dev_mode + splitting 조합 시 동작).
        .lazy_compilation = getObjectBool(env, opts_obj, "lazyCompilation", false),
        .lazy_force_parse = lazy_force_parse orelse &.{},
        .inline_dynamic_imports = getObjectBool(env, opts_obj, "inlineDynamicImports", false),
        .min_chunk_size = @as(usize, getObjectUint32(env, opts_obj, "minChunkSize", 0)),
        .sourcemap = .{
            .enable = getObjectBool(env, opts_obj, "sourcemap", false),
            .mode = parseSourceMapMode(env, opts_obj),
            .debug_ids = getObjectBool(env, opts_obj, "sourcemapDebugIds", false),
            .sources_content = getObjectBool(env, opts_obj, "sourcesContent", true),
            .source_root = source_root,
            // lazy 는 PR #2 에서 NAPI watch 세션에 한정해 true 로 설정.
        },
        .tree_shaking = getObjectBool(env, opts_obj, "treeShaking", true),
        .scope_hoist = getObjectBool(env, opts_obj, "scopeHoist", true),
        .metafile = getObjectBool(env, opts_obj, "metafile", false),
        .keep_names = getObjectBool(env, opts_obj, "keepNames", false),
        .shim_missing_exports = getObjectBool(env, opts_obj, "shimMissingExports", false),
        .flow = getObjectBool(env, opts_obj, "flow", false) or (platform == .react_native and bundler_mod.RN_BOOL_PRESET.flow),
        .jsx_in_js = getObjectBool(env, opts_obj, "jsxInJs", false) or (platform == .react_native and bundler_mod.RN_BOOL_PRESET.jsx_in_js),
        .charset_utf8 = getObjectBool(env, opts_obj, "charsetUtf8", false),
        .ascii_only = getObjectBool(env, opts_obj, "asciiOnly", false),
        .quotes = quotes,
        .use_define_for_class_fields = use_define_for_class_fields_eff,
        .experimental_decorators = experimental_decorators_eff,
        .emit_decorator_metadata = emit_decorator_metadata_eff,
        .module_specifier_map = module_specifier_map,
        .verbatim_module_syntax = verbatim_module_syntax_eff,
        .banner_js = banner_js,
        .footer_js = footer_js,
        .intro_js = intro_js,
        .outro_js = outro_js,
        .global_name = global_name,
        .globals = globals,
        .public_path = public_path orelse "",
        // PR B-4b sub-2 (breaking): default `[name]` → `[dir]/[name]` (esbuild parity).
        .entry_names = entry_names orelse "[dir]/[name]",
        .chunk_names = chunk_names orelse "[name]-[hash]",
        .asset_names = asset_names orelse "[name]-[hash]",
        // #4466: 이 byte 수 이하의 asset 은 별도 파일 대신 data URL 로 인라인.
        // 0 = 인라인 끔(항상 파일 emit). 미지정 시 default(4096) — Vite
        // `assetsInlineLimit` 상당. getObjectUint32 는 키 부재/undefined 면
        // default 를 그대로 돌려주므로 "명시 0" 과 "미지정" 이 구분된다.
        .asset_inline_limit = getObjectUint32(
            env,
            opts_obj,
            "assetInlineLimit",
            bundler_mod.types.default_asset_inline_limit,
        ),
        // cssNames: PR B-2 부터 Zig field 는 있었지만 NAPI 매핑이 누락돼 사용자
        // 명시값이 무시되던 pre-existing bug 동반 fix (PR B-4b sub-2 root cause).
        .css_names = css_names orelse "[dir]/[name]",
        .asset_registry = asset_registry,
        .jsx_runtime = jsx_runtime_eff,
        .jsx_factory = jsx_factory_eff,
        .jsx_fragment = jsx_fragment_eff,
        .jsx_import_source = jsx_import_source_eff,
        .inject = inject orelse &.{},
        .max_threads = getObjectUint32(env, opts_obj, "jobs", 0),
        .loader_overrides = loader_overrides,
        .conditions = conditions orelse &.{},
        .resolve_extensions = resolve_extensions orelse &.{},
        .main_fields = main_fields orelse &.{},
        .unsupported = unsupported,
        .output_filename = outfile orelse "bundle.js",
        // #3795 — watch worker thread 가 outputs[].path 를 outdir 와 결합하기 위해 사용.
        .outdir = outdir orelse "",
        .outbase = outbase,
        .packages_external = getObjectBool(env, opts_obj, "packagesExternal", false),
        .preserve_symlinks = getObjectBool(env, opts_obj, "preserveSymlinks", false),
        .resolve_symlink_siblings = getObjectBool(env, opts_obj, "resolveSymlinkSiblings", false),
        .disable_hierarchical_lookup = getObjectBool(env, opts_obj, "disableHierarchicalLookup", false),
        .ignore_annotations = getObjectBool(env, opts_obj, "ignoreAnnotations", false),
        .jsx_side_effects = getObjectBool(env, opts_obj, "jsxSideEffects", false),
        .analyze = getObjectBool(env, opts_obj, "analyze", false),
        .drop_labels = drop_labels orelse &.{},
        // #2155: bundle 모드에도 transpile 동일 drop console/debugger 적용.
        .drop_console = getObjectBool(env, opts_obj, "dropConsole", false),
        .drop_debugger = getObjectBool(env, opts_obj, "dropDebugger", false),
        // #2159: CJS / UMD entry export 형식 — auto / named / default / none.
        .output_exports = parseOutputExports(env, opts_obj),
        .pure = pure orelse &.{},
        .tsconfig_raw = tsconfig_raw,
        .node_paths = node_paths orelse &.{},
        .line_limit = getObjectUint32(env, opts_obj, "lineLimit", 0),
        .out_extension_js = out_extension_js,
        .legal_comments = legal_comments,
        .preserve_modules = getObjectBool(env, opts_obj, "preserveModules", false),
        .preserve_modules_root = preserve_modules_root,
        .dev_mode = getObjectBool(env, opts_obj, "devMode", false),
        .root_dir = root_dir,
        .react_refresh = getObjectBool(env, opts_obj, "reactRefresh", false),
        .styled_components = getObjectBool(env, opts_obj, "styledComponents", false),
        .styled_components_ssr = getObjectBool(env, opts_obj, "styledComponentsSsr", true),
        .styled_components_minify = getObjectBool(env, opts_obj, "styledComponentsMinify", false),
        .styled_components_file_name = getObjectBool(env, opts_obj, "styledComponentsFileName", true),
        .styled_components_pure = getObjectBool(env, opts_obj, "styledComponentsPure", false),
        .styled_components_namespace = styled_components_namespace orelse "",
        .styled_components_meaningless_file_names = sc_meaningless orelse &.{"index"},
        .styled_components_top_level_import_paths = sc_top_level orelse &.{},
        .styled_components_css_prop = getObjectBool(env, opts_obj, "styledComponentsCssProp", false),
        .emotion = getObjectBool(env, opts_obj, "emotion", false),
        .emotion_auto_label = getAutoLabelMode(env, opts_obj, native_alloc),
        .emotion_source_map = getObjectBool(env, opts_obj, "emotionSourceMap", false),
        .emotion_label_format = emotion_label_format orelse "",
        .emotion_extra_css_sources = emotion_extra_css orelse &.{},
        .emotion_extra_styled_sources = emotion_extra_styled orelse &.{},
        .collect_module_codes = getObjectBool(env, opts_obj, "collectModuleCodes", false),
        // #3779 follow-up — watch handle 의 initial 빌드가 outdir 출력을 skip. caller
        // (`runServe`) 가 이미 별도 `runBundle` 로 outdir 를 채운 후 watch 만 띄우는 패턴.
        .skip_initial_output = getObjectBool(env, opts_obj, "skipInitialOutput", false),
        // RN 프리셋(bundler.zig의 RN_BOOL_PRESET 단일 소스): platform=react-native이면
        // 사용자가 명시하지 않아도 CLI와 동일하게 auto-enable. worklet_transform 없이는
        // node_modules/react-native-reanimated의 'worklet' directive가 serialize되지
        // 않아 LayoutAnimation 등에서 JSI getObject assert 실패로 크래시 발생.
        .configurable_exports = getObjectBool(env, opts_obj, "configurableExports", false) or (platform == .react_native and bundler_mod.RN_BOOL_PRESET.configurable_exports),
        .strict_execution_order = getObjectBool(env, opts_obj, "strictExecutionOrder", false) or (platform == .react_native and bundler_mod.RN_BOOL_PRESET.strict_execution_order),
        // RN supplies the default; an explicit false remains an override.
        .entry_error_guard = getObjectBool(env, opts_obj, "entryErrorGuard", platform == .react_native and bundler_mod.RN_BOOL_PRESET.entry_error_guard),
        .worklet_transform = getObjectBool(env, opts_obj, "workletTransform", false) or (platform == .react_native and bundler_mod.RN_BOOL_PRESET.worklet_transform),
        .worklet_plugin_version = ownStr(env, opts_obj, "workletPluginVersion", owned_strings),
        // ZNTC native codegen — default 가 RN preset (platform=react-native 시 true). 사용자가
        // `codegenTransform: false` 명시하면 그게 우선 (escape hatch 동작 보장). OR 패턴은
        // false override 가 RN preset 의 true 에 묻혀 무력화되는 버그 있었음.
        .codegen_transform = getObjectBool(env, opts_obj, "codegenTransform", platform == .react_native and bundler_mod.RN_BOOL_PRESET.codegen_transform),
        // PR-3: 호출자(RN preset)가 명시적으로 켜는 opt-in 신호. default false(보수적 — 임의 custom
        // plugin 은 비결정 가능). preset 이 자기 plugin 구성이 결정적·모듈별 순수일 때만 true 로 보낸다.
        .preserve_safe_plugins = getObjectBool(env, opts_obj, "preserveSafePlugins", false),
        .global_identifiers = global_identifiers orelse &.{},
        .polyfills = polyfills orelse &.{},
        .run_before_main = run_before_main orelse &.{},
        .runtime_polyfills = runtime_polyfill_plan,
        .silent_console_error_patterns = silent_console_error_patterns orelse &.{},
    };
}
