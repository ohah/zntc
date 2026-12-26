//! NAPI result object builders.

const zntc_lib = @import("zntc_lib");
const common = @import("common.zig");
const options_mod = @import("options.zig");

const c = common.c;
const bundler_mod = zntc_lib.bundler;
const LogFilterOptions = options_mod.LogFilterOptions;

/// OutputFile 의 byte contents 를 V8 Buffer 로 wrap 한다. `napi_create_buffer_copy` 는
/// 한 번 복사하되 string copy 와 달리 UTF-8 검증을 거치지 않아 native 의 어떤 byte
/// sequence (NUL 포함 binary asset) 도 안전. `text` 는 JS 측 lazy getter 가
/// `TextDecoder` 로 디코드한다 (esbuild OutputFile shape 와 동등). 진정한 zero-copy
/// (external_buffer + finalizer) 는 BundleResult arena lifetime audit 후 별도 epic.
pub fn setContentsBuffer(env: c.napi_env, js_file: c.napi_value, bytes: []const u8) void {
    copyContents(env, js_file, bytes) catch return;
}

fn copyContents(env: c.napi_env, js_file: c.napi_value, bytes: []const u8) !void {
    var js_contents: c.napi_value = undefined;
    var data_ptr: ?*anyopaque = null;
    if (c.napi_create_buffer_copy(env, bytes.len, bytes.ptr, &data_ptr, &js_contents) != c.napi_ok) return error.BufferCopy;
    if (c.napi_set_named_property(env, js_file, "contents", js_contents) != c.napi_ok) return error.SetContents;
}

const JsOutput = struct {
    env: c.napi_env,
    files: c.napi_value,
    index: u32 = 0,

    fn strings(self: *JsOutput, object: c.napi_value, key: [*:0]const u8, values: []const []const u8) !void {
        var array: c.napi_value = undefined;
        if (c.napi_create_array_with_length(self.env, values.len, &array) != c.napi_ok) return error.CreateArray;
        for (values, 0..) |value, i| {
            var item: c.napi_value = undefined;
            if (c.napi_create_string_utf8(self.env, value.ptr, value.len, &item) != c.napi_ok) return error.CreateString;
            if (c.napi_set_element(self.env, array, @intCast(i), item) != c.napi_ok) return error.SetElement;
        }
        if (c.napi_set_named_property(self.env, object, key, array) != c.napi_ok) return error.SetProperty;
    }

    pub fn write(self: *JsOutput, file: bundler_mod.publication.Artifact) !void {
        var object: c.napi_value = undefined;
        if (c.napi_create_object(self.env, &object) != c.napi_ok) return error.CreateObject;
        var path: c.napi_value = undefined;
        if (c.napi_create_string_utf8(self.env, file.path.ptr, file.path.len, &path) != c.napi_ok) return error.CreateString;
        if (c.napi_set_named_property(self.env, object, "path", path) != c.napi_ok) return error.SetProperty;
        try copyContents(self.env, object, file.contents);
        if (file.chunk) |chunk| {
            try self.strings(object, "moduleIds", chunk.module_ids);
            try self.strings(object, "exports", chunk.exports);
            try self.strings(object, "imports", chunk.imports);
        }
        if (c.napi_set_element(self.env, self.files, self.index, object) != c.napi_ok) return error.SetElement;
        self.index += 1;
    }
};

/// `errors`, `warnings` and `metafile`: what a build says about itself.
pub fn setReports(env: c.napi_env, js_result: c.napi_value, result: *const bundler_mod.BundleResult, log_opts: LogFilterOptions) void {
    var js_errors: c.napi_value = undefined;
    _ = c.napi_create_array(env, &js_errors);
    var js_warnings: c.napi_value = undefined;
    _ = c.napi_create_array(env, &js_warnings);

    const log_filter = log_opts.filter;
    const log_limit = log_opts.limit;

    var err_idx: u32 = 0;
    var warn_idx: u32 = 0;
    for (result.getDiagnostics()) |d| {
        const is_err = d.severity == .@"error";
        if (is_err and !log_filter.allow_errors) continue;
        if (!is_err and !log_filter.allow_warnings) continue;
        if (log_limit > 0) {
            if (is_err and err_idx >= log_limit) continue;
            if (!is_err and warn_idx >= log_limit) continue;
        }

        var js_diag: c.napi_value = undefined;
        _ = c.napi_create_object(env, &js_diag);

        var js_msg: c.napi_value = undefined;
        _ = c.napi_create_string_utf8(env, d.message.ptr, d.message.len, &js_msg);
        _ = c.napi_set_named_property(env, js_diag, "text", js_msg);

        const code_name = @tagName(d.code);
        var js_code: c.napi_value = undefined;
        _ = c.napi_create_string_utf8(env, code_name.ptr, code_name.len, &js_code);
        _ = c.napi_set_named_property(env, js_diag, "code", js_code);

        if (d.file_path.len > 0) {
            var js_loc: c.napi_value = undefined;
            _ = c.napi_create_object(env, &js_loc);
            var js_file_path: c.napi_value = undefined;
            _ = c.napi_create_string_utf8(env, d.file_path.ptr, d.file_path.len, &js_file_path);
            _ = c.napi_set_named_property(env, js_loc, "file", js_file_path);
            if (d.span) |span| {
                common.setUint32Prop(env, js_loc, "offset", span.start);
                common.setUint32Prop(env, js_loc, "length", span.end - span.start);
            }
            if (d.line) |line| common.setUint32Prop(env, js_loc, "line", line);
            if (d.column) |column| common.setUint32Prop(env, js_loc, "column", column);
            _ = c.napi_set_named_property(env, js_diag, "location", js_loc);
        }

        if (d.suggestion) |suggestion| {
            var js_suggestion: c.napi_value = undefined;
            _ = c.napi_create_string_utf8(env, suggestion.ptr, suggestion.len, &js_suggestion);
            _ = c.napi_set_named_property(env, js_diag, "specifier", js_suggestion);
        }

        if (is_err) {
            _ = c.napi_set_element(env, js_errors, err_idx, js_diag);
            err_idx += 1;
        } else {
            _ = c.napi_set_element(env, js_warnings, warn_idx, js_diag);
            warn_idx += 1;
        }
    }
    _ = c.napi_set_named_property(env, js_result, "errors", js_errors);
    _ = c.napi_set_named_property(env, js_result, "warnings", js_warnings);

    if (result.metafile_json) |mf| {
        var js_mf: c.napi_value = undefined;
        _ = c.napi_create_string_utf8(env, mf.ptr, mf.len, &js_mf);
        _ = c.napi_set_named_property(env, js_result, "metafile", js_mf);
    }
}

pub fn buildResultToJS(env: c.napi_env, result: *const bundler_mod.BundleResult, log_opts: LogFilterOptions) c.napi_value {
    var js_result: c.napi_value = undefined;
    if (c.napi_create_object(env, &js_result) != c.napi_ok) return null;

    // Logging controls diagnostic visibility, never publication authority.
    var js_has_errors: c.napi_value = undefined;
    _ = c.napi_get_boolean(env, result.hasErrors(), &js_has_errors);
    _ = c.napi_set_named_property(env, js_result, "hasErrors", js_has_errors);

    var blocked: c.napi_value = undefined;
    if (c.napi_get_boolean(env, bundler_mod.publication.hasBlockingError(result), &blocked) != c.napi_ok) return null;
    if (c.napi_set_named_property(env, js_result, "hasBlockingErrors", blocked) != c.napi_ok) return null;

    var js_outputs: c.napi_value = undefined;
    if (c.napi_create_array(env, &js_outputs) != c.napi_ok) return null;
    var sink = JsOutput{ .env = env, .files = js_outputs };
    _ = bundler_mod.publication.publish(common.nativeAlloc(), result, .{}, &sink) catch return null;
    if (c.napi_set_named_property(env, js_result, "outputFiles", js_outputs) != c.napi_ok) return null;

    setReports(env, js_result, result, log_opts);

    if (result.module_dev_codes) |codes| {
        // NOTE(durability): one-shot build() 는 compiled_cache 를 주입하지 않으므로 emit 의
        // dev_code hit-skip 분기(ModuleDevCode.changed=false, 빈 code placeholder)가 발생하지
        // 않는다 — 여기 codes 는 항상 전부 changed=true(실제 code). 향후 build() 에
        // compiled_cache 를 연결하면 changed=false 빈 placeholder 가 섞이므로, 그 PR 에서
        // `if (!mc.changed) continue` 필터 + array 길이 보정을 추가해야 한다(현재는 dead path).
        // watch.zig / incremental.zig 의 HMR 소비처는 이미 changed 를 필터한다.
        var js_codes: c.napi_value = undefined;
        _ = c.napi_create_array_with_length(env, codes.len, &js_codes);
        for (codes, 0..) |mc, i| {
            var js_mc: c.napi_value = undefined;
            _ = c.napi_create_object(env, &js_mc);

            var js_id: c.napi_value = undefined;
            _ = c.napi_create_string_utf8(env, mc.id.ptr, mc.id.len, &js_id);
            _ = c.napi_set_named_property(env, js_mc, "id", js_id);

            var js_code: c.napi_value = undefined;
            _ = c.napi_create_string_utf8(env, mc.code.ptr, mc.code.len, &js_code);
            _ = c.napi_set_named_property(env, js_mc, "code", js_code);

            _ = c.napi_set_element(env, js_codes, @intCast(i), js_mc);
        }
        _ = c.napi_set_named_property(env, js_result, "moduleCodes", js_codes);
    }

    sink.strings(js_result, "cssModules", result.css_module_paths) catch return null;
    if (result.module_paths != null) sink.strings(js_result, "modulePaths", result.readPaths()) catch return null;
    if (result.protected_inputs.len != 0) sink.strings(js_result, "protectedInputs", result.protected_inputs) catch return null;

    // D105 PR-A: lazySeeds — lazy 빌드의 미파싱 seed 를 `{ pathHash, path }` 로 노출.
    // 빌더는 common.buildLazySeedsJs 공용(watch() 이벤트와 Wyhash 공식 단일 소스).
    if (result.lazy_seed_paths) |seeds| {
        const js_seeds = common.buildLazySeedsJs(env, seeds);
        _ = c.napi_set_named_property(env, js_result, "lazySeeds", js_seeds);
    }

    // mjs `rn-asset-copy` 가 release asset 복사를 위해 이 배열을 직접 소비.
    if (result.rn_asset_metadata) |metas| {
        var js_metas: c.napi_value = undefined;
        _ = c.napi_create_array_with_length(env, metas.len, &js_metas);
        for (metas, 0..) |m, i| {
            var js_m: c.napi_value = undefined;
            _ = c.napi_create_object(env, &js_m);

            common.setStringProp(env, js_m, "httpServerLocation", m.http_server_location);
            common.setStringProp(env, js_m, "fileSystemLocation", m.file_system_location);
            common.setStringProp(env, js_m, "name", m.name);
            common.setStringProp(env, js_m, "type", m.type_name);

            var js_scales: c.napi_value = undefined;
            _ = c.napi_create_array_with_length(env, m.scales.len, &js_scales);
            for (m.scales, 0..) |s, k| {
                var js_s: c.napi_value = undefined;
                _ = c.napi_create_double(env, s, &js_s);
                _ = c.napi_set_element(env, js_scales, @intCast(k), js_s);
            }
            _ = c.napi_set_named_property(env, js_m, "scales", js_scales);

            _ = c.napi_set_element(env, js_metas, @intCast(i), js_m);
        }
        _ = c.napi_set_named_property(env, js_result, "rnAssetMetadata", js_metas);
    }

    return js_result;
}
