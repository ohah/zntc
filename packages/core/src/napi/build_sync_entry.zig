const std = @import("std");
const zntc_lib = @import("zntc_lib");
const bundler_mod = zntc_lib.bundler;
const Bundler = bundler_mod.Bundler;
const transformer_mod = zntc_lib.transformer.transformer;
const JsxRuntime = zntc_lib.codegen.codegen.JsxRuntime;
const common = @import("common.zig");
const env_adapter = @import("env.zig");
const options_mod = @import("options.zig");
const result_napi_mod = @import("result.zig");
const plugin_bridge = @import("plugin_bridge.zig");
const c = common.c;

const native_alloc = common.nativeAlloc();

const throwError = common.throwError;
const getNamedProperty = common.getNamedProperty;
const getObjectBool = common.getObjectBool;
const getObjectBoolOptional = common.getObjectBoolOptional;
const getObjectString = common.getObjectString;
const getObjectStringArray = common.getObjectStringArray;
const getObjectKeyValuePairs = common.getObjectKeyValuePairs;

const getAutoLabelMode = options_mod.getAutoLabelMode;
const parseLogFilterOptions = options_mod.parseLogFilterOptions;
const parseBuildOptions = options_mod.parseBuildOptions;
const freeOptionsTypedSlices = options_mod.freeOptionsTypedSlices;
const buildResultToJS = result_napi_mod.buildResultToJS;
const Plugin = bundler_mod.plugin.Plugin;
const NapiSyncPlugin = plugin_bridge.NapiSyncPlugin;

pub fn napiBuildSync(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argc: usize = 1;
    var argv: [1]c.napi_value = undefined;
    if (c.napi_get_cb_info(env, info, &argc, &argv, null, null) != c.napi_ok) {
        return throwError(env, "failed to get arguments");
    }
    if (argc < 1) return throwError(env, "buildSync requires an options object");

    var owned_strings: std.ArrayList([]const u8) = .empty;
    defer {
        for (owned_strings.items) |s| native_alloc.free(s);
        owned_strings.deinit(native_alloc);
    }
    var owned_string_arrays: std.ArrayList([]const []const u8) = .empty;
    defer {
        for (owned_string_arrays.items) |arr| {
            // 개별 문자열은 owned_strings에서 해제되므로 배열 자체만 해제
            native_alloc.free(arr);
        }
        owned_string_arrays.deinit(native_alloc);
    }

    var bundle_opts = parseBuildOptions(env, argv[0], &owned_strings, &owned_string_arrays) orelse {
        return throwError(env, "invalid build options (entryPoints required)");
    };
    defer freeOptionsTypedSlices(&bundle_opts);

    var sync_plugin: ?*NapiSyncPlugin = null;
    defer if (sync_plugin) |sp| sp.deinit();
    var sync_plugin_storage: [1]Plugin = undefined;
    if (getNamedProperty(env, argv[0], "_pluginDispatcherSync")) |dispatcher_fn| {
        const sp = native_alloc.create(NapiSyncPlugin) catch return throwError(env, "OutOfMemory");
        sp.* = .{
            .name = native_alloc.dupe(u8, "js-plugin") catch {
                native_alloc.destroy(sp);
                return throwError(env, "OutOfMemory");
            },
            .env = env,
            .callback_ref = undefined,
            .has_ast_function_hooks = getObjectBool(env, dispatcher_fn, "hasAstFunctionHooks", false),
        };
        if (c.napi_create_reference(env, dispatcher_fn, 1, &sp.callback_ref) != c.napi_ok) {
            native_alloc.free(sp.name);
            native_alloc.destroy(sp);
            return throwError(env, "failed to create plugin reference");
        }
        sync_plugin = sp;
        sync_plugin_storage[0] = sp.toPlugin();
        bundle_opts.plugins = sync_plugin_storage[0..1];
    }

    common.setJobs(bundle_opts.max_threads); // #4004: --jobs → io async_limit
    var bundler = Bundler.init(native_alloc, bundle_opts);
    defer bundler.deinit();
    const io = if (sync_plugin != null) common.callerThreadIo() else common.io();
    var result = bundler.bundle(io) catch |err| {
        return throwError(env, bundler_mod.report.failure(err));
    };
    defer result.deinit(native_alloc);

    return buildResultToJS(env, &result, parseLogFilterOptions(env, argv[0])) orelse return throwError(env, "failed to create result");
}

pub fn napiBuildAppSync(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argc: usize = 1;
    var argv: [1]c.napi_value = undefined;
    if (c.napi_get_cb_info(env, info, &argc, &argv, null, null) != c.napi_ok) {
        return throwError(env, "failed to get arguments");
    }
    if (argc < 1) return throwError(env, "buildAppSync requires an options object");

    var owned_strings: std.ArrayList([]const u8) = .empty;
    defer {
        for (owned_strings.items) |s| native_alloc.free(s);
        owned_strings.deinit(native_alloc);
    }
    var owned_arrays: std.ArrayList([]const []const u8) = .empty;
    defer {
        for (owned_arrays.items) |arr| native_alloc.free(arr);
        owned_arrays.deinit(native_alloc);
    }

    const opts_obj = argv[0];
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

    const root = ownStr(env, opts_obj, "root", &owned_strings) orelse ".";
    const outdir = ownStr(env, opts_obj, "outdir", &owned_strings) orelse "dist";
    const entry_html = ownStr(env, opts_obj, "entryHtml", &owned_strings) orelse "index.html";
    const public_dir_value = ownStr(env, opts_obj, "publicDir", &owned_strings);
    const public_dir: ?[]const u8 = if (getObjectBool(env, opts_obj, "disablePublicDir", false)) null else (public_dir_value orelse "public");
    const base = ownStr(env, opts_obj, "base", &owned_strings) orelse "/";
    const mode = ownStr(env, opts_obj, "mode", &owned_strings) orelse "production";
    const env_dir = ownStr(env, opts_obj, "envDir", &owned_strings);

    const config_inputs = getObjectStringArray(env, opts_obj, "_configInputs", native_alloc);
    defer if (config_inputs) |paths| {
        for (paths) |name| native_alloc.free(name);
        native_alloc.free(paths);
    };
    var env_arena = std.heap.ArenaAllocator.init(native_alloc);
    defer env_arena.deinit();
    const host = env_adapter.Host.init(env, opts_obj, env_arena.allocator()) catch |err| return throwError(env, @errorName(err));

    const define_pairs = getObjectKeyValuePairs(env, opts_obj, "define", native_alloc);
    var define_entries: []const transformer_mod.DefineEntry = &.{};
    if (define_pairs) |pairs| {
        const defs = native_alloc.alloc(transformer_mod.DefineEntry, pairs.len) catch return throwError(env, "OutOfMemory");
        for (pairs, 0..) |pair, i| {
            owned_strings.append(native_alloc, pair[0]) catch return throwError(env, "OutOfMemory");
            owned_strings.append(native_alloc, pair[1]) catch return throwError(env, "OutOfMemory");
            defs[i] = .{ .key = pair[0], .value = pair[1] };
        }
        native_alloc.free(pairs);
        define_entries = defs;
    }
    defer if (define_entries.len > 0) native_alloc.free(define_entries);

    // #4649 — app 파이프라인도 `alias` 를 받는다. `define` 과 같은 key-value 형태.
    // 예전엔 여기서 안 읽어 config 의 alias 가 native 까지 도달하지 못했다.
    const alias_pairs = getObjectKeyValuePairs(env, opts_obj, "alias", native_alloc);
    var alias_entries: []const bundler_mod.types.AliasEntry = &.{};
    if (alias_pairs) |pairs| {
        const items = native_alloc.alloc(bundler_mod.types.AliasEntry, pairs.len) catch return throwError(env, "OutOfMemory");
        for (pairs, 0..) |pair, i| {
            owned_strings.append(native_alloc, pair[0]) catch return throwError(env, "OutOfMemory");
            owned_strings.append(native_alloc, pair[1]) catch return throwError(env, "OutOfMemory");
            items[i] = .{ .from = pair[0], .to = pair[1] };
        }
        native_alloc.free(pairs);
        alias_entries = items;
    }
    defer if (alias_entries.len > 0) native_alloc.free(alias_entries);

    const emotion_extra_css = getObjectStringArray(env, opts_obj, "emotionExtraCssSources", native_alloc);
    if (emotion_extra_css) |arr| {
        for (arr) |s| owned_strings.append(native_alloc, s) catch return throwError(env, "OutOfMemory");
        owned_arrays.append(native_alloc, arr) catch return throwError(env, "OutOfMemory");
    }
    const emotion_extra_styled = getObjectStringArray(env, opts_obj, "emotionExtraStyledSources", native_alloc);
    if (emotion_extra_styled) |arr| {
        for (arr) |s| owned_strings.append(native_alloc, s) catch return throwError(env, "OutOfMemory");
        owned_arrays.append(native_alloc, arr) catch return throwError(env, "OutOfMemory");
    }
    const sc_meaningless = getObjectStringArray(env, opts_obj, "styledComponentsMeaninglessFileNames", native_alloc);
    if (sc_meaningless) |arr| {
        for (arr) |s| owned_strings.append(native_alloc, s) catch return throwError(env, "OutOfMemory");
        owned_arrays.append(native_alloc, arr) catch return throwError(env, "OutOfMemory");
    }
    const sc_top_level = getObjectStringArray(env, opts_obj, "styledComponentsTopLevelImportPaths", native_alloc);
    if (sc_top_level) |arr| {
        for (arr) |s| owned_strings.append(native_alloc, s) catch return throwError(env, "OutOfMemory");
        owned_arrays.append(native_alloc, arr) catch return throwError(env, "OutOfMemory");
    }

    // Unset fields stay null, so the app's tsconfig can supply them. An unknown
    // runtime is rejected like in buildSync: a silent fallback hides typos.
    const jsx_str = ownStr(env, opts_obj, "jsx", &owned_strings);
    const explicit: zntc_lib.tsconfig_merge.ExplicitFlags = .{
        .experimental_decorators = getObjectBoolOptional(env, opts_obj, "experimentalDecorators"),
        .emit_decorator_metadata = getObjectBoolOptional(env, opts_obj, "emitDecoratorMetadata"),
        .use_define_for_class_fields = getObjectBoolOptional(env, opts_obj, "useDefineForClassFields"),
        .verbatim_module_syntax = getObjectBoolOptional(env, opts_obj, "verbatimModuleSyntax"),
        .jsx_runtime = if (jsx_str) |s| JsxRuntime.fromString(s) orelse
            return throwError(env, "invalid 'jsx' option (expected automatic / automatic-dev / classic / preserve)") else null,
        .jsx_import_source = ownStr(env, opts_obj, "jsxImportSource", &owned_strings),
        .jsx_factory = ownStr(env, opts_obj, "jsxFactory", &owned_strings),
        .jsx_fragment = ownStr(env, opts_obj, "jsxFragment", &owned_strings),
    };

    // JS plugin dispatcher — `napiBuildSync` 의 동일 패턴. `_pluginDispatcherSync`
    // 미지정 시 plugin 없는 build. AppBuildOptions.plugins 로 전달돼 buildApp 의
    // Bundler.init 이 받는다 (#2538 4-4 PR-1).
    var sync_plugin: ?*NapiSyncPlugin = null;
    defer if (sync_plugin) |sp| sp.deinit();
    var sync_plugin_storage: [1]Plugin = undefined;
    var plugins_slice: []const Plugin = &.{};
    if (getNamedProperty(env, opts_obj, "_pluginDispatcherSync")) |dispatcher_fn| {
        const sp = native_alloc.create(NapiSyncPlugin) catch return throwError(env, "OutOfMemory");
        sp.* = .{
            .name = native_alloc.dupe(u8, "js-plugin") catch {
                native_alloc.destroy(sp);
                return throwError(env, "OutOfMemory");
            },
            .env = env,
            .callback_ref = undefined,
            .has_ast_function_hooks = getObjectBool(env, dispatcher_fn, "hasAstFunctionHooks", false),
        };
        if (c.napi_create_reference(env, dispatcher_fn, 1, &sp.callback_ref) != c.napi_ok) {
            native_alloc.free(sp.name);
            native_alloc.destroy(sp);
            return throwError(env, "failed to create plugin reference");
        }
        sync_plugin = sp;
        sync_plugin_storage[0] = sp.toPlugin();
        plugins_slice = sync_plugin_storage[0..1];
    }

    const io = if (sync_plugin != null) common.callerThreadIo() else common.io();
    // The CLI prepares the stylesheets listed here and builds again.
    const js_unprepared = getNamedProperty(env, opts_obj, "_unpreparedStyles");
    var unprepared: zntc_lib.app.build.UnpreparedStyles = .{ .allocator = native_alloc, .plain_css = getObjectBool(env, opts_obj, "_usesPostcss", false) };
    defer unprepared.deinit();
    var failure: std.Io.Writer.Allocating = .init(native_alloc);
    defer failure.deinit();
    failure.writer.writeAll("Build failed\n") catch return throwError(env, "OutOfMemory");
    const output_count = zntc_lib.app.build.buildApp(native_alloc, io, .{
        .failure = &failure.writer,
        .unprepared = if (js_unprepared != null) &unprepared else null,
        .root = root,
        .outdir = outdir,
        .entry_html = entry_html,
        .clean = getObjectBool(env, opts_obj, "clean", false),
        .allow_overwrite = getObjectBool(env, opts_obj, "allowOverwrite", false),
        .config_inputs = config_inputs orelse &.{},
        .public_dir = public_dir,
        .base = base,
        .mode = mode,
        .env_dir = env_dir,
        .env_prefixes = host.prefixes,
        .shell = host.shellPort(),
        .env_values = if (host.values) |*map| map else null,
        .define = define_entries,
        .alias = alias_entries,
        .source_copy = options_mod.getSourceCopy(env, opts_obj, &owned_strings, &owned_arrays) catch return throwError(env, "OutOfMemory"),
        .minify = getObjectBool(env, opts_obj, "minify", false),
        .sourcemap = getObjectBool(env, opts_obj, "sourcemap", false),
        .splitting = getObjectBool(env, opts_obj, "splitting", true),
        .styled_components = getObjectBool(env, opts_obj, "styledComponents", false),
        .styled_components_ssr = getObjectBool(env, opts_obj, "styledComponentsSsr", true),
        .styled_components_minify = getObjectBool(env, opts_obj, "styledComponentsMinify", false),
        .styled_components_file_name = getObjectBool(env, opts_obj, "styledComponentsFileName", true),
        .styled_components_pure = getObjectBool(env, opts_obj, "styledComponentsPure", false),
        .styled_components_namespace = ownStr(env, opts_obj, "styledComponentsNamespace", &owned_strings) orelse "",
        .styled_components_meaningless_file_names = sc_meaningless orelse &.{"index"},
        .styled_components_top_level_import_paths = sc_top_level orelse &.{},
        .styled_components_css_prop = getObjectBool(env, opts_obj, "styledComponentsCssProp", false),
        .emotion = getObjectBool(env, opts_obj, "emotion", false),
        .emotion_auto_label = getAutoLabelMode(env, opts_obj, native_alloc),
        .emotion_source_map = getObjectBool(env, opts_obj, "emotionSourceMap", false),
        .emotion_label_format = ownStr(env, opts_obj, "emotionLabelFormat", &owned_strings) orelse "",
        .emotion_extra_css_sources = emotion_extra_css orelse &.{},
        .emotion_extra_styled_sources = emotion_extra_styled orelse &.{},
        .tsconfig_path = ownStr(env, opts_obj, "tsconfigPath", &owned_strings),
        .tsconfig_raw = ownStr(env, opts_obj, "tsconfigRaw", &owned_strings),
        .explicit = explicit,
        .plugins = plugins_slice,
    }) catch |err| {
        if (err != error.BundleFailed) return throwError(env, bundler_mod.report.failure(err));
        // The last line break is not part of the message.
        const message = failure.writer.buffered();
        message[message.len - 1] = 0;
        return throwError(env, message[0 .. message.len - 1 :0].ptr);
    };

    if (js_unprepared) |paths| for (unprepared.paths.items, 0..) |path, i| {
        if (!recordPath(env, paths, i, path)) return throwError(env, "failed to record stylesheet path");
    };

    var js_result: c.napi_value = undefined;
    if (c.napi_create_object(env, &js_result) != c.napi_ok) return throwError(env, "failed to create result");

    var js_outputs: c.napi_value = undefined;
    _ = c.napi_create_array(env, &js_outputs);
    _ = c.napi_set_named_property(env, js_result, "outputFiles", js_outputs);
    var js_errors: c.napi_value = undefined;
    _ = c.napi_create_array(env, &js_errors);
    _ = c.napi_set_named_property(env, js_result, "errors", js_errors);
    var js_warnings: c.napi_value = undefined;
    _ = c.napi_create_array(env, &js_warnings);
    _ = c.napi_set_named_property(env, js_result, "warnings", js_warnings);
    var js_count: c.napi_value = undefined;
    _ = c.napi_create_uint32(env, @intCast(output_count), &js_count);
    _ = c.napi_set_named_property(env, js_result, "outputCount", js_count);
    return js_result;
}

fn recordPath(env: c.napi_env, paths: c.napi_value, i: usize, path: []const u8) bool {
    var item: c.napi_value = undefined;
    return c.napi_create_string_utf8(env, path.ptr, path.len, &item) == c.napi_ok and
        c.napi_set_element(env, paths, @intCast(i), item) == c.napi_ok;
}

pub fn napiPrepareAppDevSync(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argc: usize = 1;
    var argv: [1]c.napi_value = undefined;
    if (c.napi_get_cb_info(env, info, &argc, &argv, null, null) != c.napi_ok) {
        return throwError(env, "failed to get arguments");
    }
    if (argc < 1) return throwError(env, "prepareAppDevSync requires an options object");

    var owned_strings: std.ArrayList([]const u8) = .empty;
    defer {
        for (owned_strings.items) |s| native_alloc.free(s);
        owned_strings.deinit(native_alloc);
    }

    var owned_arrays: std.ArrayList([]const []const u8) = .empty;
    defer {
        for (owned_arrays.items) |arr| native_alloc.free(arr);
        owned_arrays.deinit(native_alloc);
    }

    const opts_obj = argv[0];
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

    const root = ownStr(env, opts_obj, "root", &owned_strings) orelse ".";
    const outdir = ownStr(env, opts_obj, "outdir", &owned_strings) orelse ".zntc-dev";
    const entry_html = ownStr(env, opts_obj, "entryHtml", &owned_strings) orelse "index.html";
    const public_dir_value = ownStr(env, opts_obj, "publicDir", &owned_strings);
    const public_dir: ?[]const u8 = if (getObjectBool(env, opts_obj, "disablePublicDir", false)) null else (public_dir_value orelse "public");
    const base = ownStr(env, opts_obj, "base", &owned_strings) orelse "/";
    const mode = ownStr(env, opts_obj, "mode", &owned_strings) orelse "development";
    const env_dir = ownStr(env, opts_obj, "envDir", &owned_strings);

    const config_inputs = getObjectStringArray(env, opts_obj, "_configInputs", native_alloc);
    defer if (config_inputs) |paths| {
        for (paths) |name| native_alloc.free(name);
        native_alloc.free(paths);
    };
    var env_arena = std.heap.ArenaAllocator.init(native_alloc);
    defer env_arena.deinit();
    const host = env_adapter.Host.init(env, opts_obj, env_arena.allocator()) catch |err| return throwError(env, @errorName(err));

    var result = zntc_lib.app.build.prepareDev(native_alloc, common.io(), .{
        .emit_defines = false,
        .styles_only = getObjectBool(env, opts_obj, "_stylesOnly", false),
        .copy_public = getObjectBool(env, opts_obj, "_copyPublic", true),
        .source_copy = options_mod.getSourceCopy(env, opts_obj, &owned_strings, &owned_arrays) catch return throwError(env, "OutOfMemory"),
        .root = root,
        .outdir = outdir,
        .entry_html = entry_html,
        .clean = getObjectBool(env, opts_obj, "clean", false),
        .allow_overwrite = getObjectBool(env, opts_obj, "allowOverwrite", false),
        .config_inputs = config_inputs orelse &.{},
        .public_dir = public_dir,
        .base = base,
        .mode = mode,
        .env_dir = env_dir,
        .env_prefixes = host.prefixes,
        .shell = host.shellPort(),
        .env_values = if (host.values) |*map| map else null,
    }) catch |err| {
        return throwError(env, @errorName(err));
    };
    defer result.deinit(native_alloc);

    var js_result: c.napi_value = undefined;
    if (c.napi_create_object(env, &js_result) != c.napi_ok) return throwError(env, "failed to create result");
    // Only the web controller asks which sheets are already published.
    // Keep the public result shape unchanged for direct API callers.
    if (getNamedProperty(env, opts_obj, "_linkedStylesheets")) |paths| {
        for (result.stylesheets, 0..) |sheet, i| {
            if (!recordPath(env, paths, i, sheet.output)) return throwError(env, "failed to record stylesheet path");
        }
    }
    // Sources of everything published next to the HTML, for its watcher.
    if (getNamedProperty(env, opts_obj, "_pageInputs")) |paths| {
        for (result.stylesheets, 0..) |sheet, i| {
            if (!recordPath(env, paths, i, sheet.source)) return throwError(env, "failed to record page input");
        }
        for (result.assets, result.stylesheets.len..) |path, i| {
            if (!recordPath(env, paths, i, path)) return throwError(env, "failed to record page input");
        }
    }
    if (getNamedProperty(env, opts_obj, "_publicFiles")) |paths| {
        for (result.public_files, 0..) |name, i| {
            if (!recordPath(env, paths, i, name)) return throwError(env, "failed to record public file");
        }
    }
    var js_entry: c.napi_value = undefined;
    _ = c.napi_create_string_utf8(env, result.entry_paths[0].ptr, result.entry_paths[0].len, &js_entry);
    _ = c.napi_set_named_property(env, js_result, "entryPath", js_entry);
    var js_entries: c.napi_value = undefined;
    if (c.napi_create_array_with_length(env, result.entry_paths.len, &js_entries) != c.napi_ok) return throwError(env, "failed to create entries");
    for (result.entry_paths, 0..) |path, i| {
        if (!recordPath(env, js_entries, i, path)) return throwError(env, "failed to record entry");
    }
    _ = c.napi_set_named_property(env, js_result, "entryPaths", js_entries);
    var js_count: c.napi_value = undefined;
    _ = c.napi_create_uint32(env, @intCast(result.output_count), &js_count);
    _ = c.napi_set_named_property(env, js_result, "outputCount", js_count);
    return js_result;
}
