const std = @import("std");
const types = @import("../types.zig");
const ModuleType = types.ModuleType;
const module_mod = @import("module.zig");
const Module = module_mod.Module;
const Span = @import("../../../lexer/token.zig").Span;
const plugin_mod = @import("../../ports/plugin.zig");
const runtime_helper_modules = @import("../../../runtime_helper_modules.zig");
const graph_assets = @import("assets.zig");
const graph_diagnostics = @import("diagnostics.zig");
const graph_parse_helpers = @import("parse_helpers.zig");
const assetSourceFromBytes = graph_assets.sourceFromBytes;
const moduleTypeForLoader = graph_parse_helpers.moduleTypeForLoader;

pub const LoadHookResult = enum {
    skipped,
    applied,
    /// The hook gave the contents of a file that goes to the output as it is.
    applied_file,
    done,
};

pub const TransformHookResult = enum {
    skipped,
    applied,
    done,
};

/// `plugins_with_helpers` lazy init: prepend ZNTC builtin plugins such as runtime
/// helper modules and RN codegen before user plugins.
pub fn ensureBuiltinPlugins(self: anytype) void {
    if (self.plugins_with_helpers != null) return;
    self.has_user_resolve_id_plugins = false;
    self.has_user_load_plugins = false;
    self.has_transform_plugins = self.codegen_transform;
    var user_transform = false;
    for (self.plugins) |p| {
        if (p.resolveId != null) self.has_user_resolve_id_plugins = true;
        if (p.load != null) self.has_user_load_plugins = true;
        if (p.transform != null) {
            self.has_transform_plugins = true;
            user_transform = true;
        }
    }
    // PR-3: preserve_safe_plugins(빌드 신호)면 user plugin 을 보존-안전으로 본다. codegen
    // (native·결정적)은 has_transform_plugins 엔 포함되지만 unsafe transform 엔 불포함(user_transform
    // 만 기준) — codegen-only RN 이 오분류되지 않게 한다.
    //
    // 주의(NAPI 현실): JS plugin 은 plugin_bridge 가 단일 dispatcher("js-plugin") 1개로 합쳐
    // resolveId/load/transform 을 **전부 non-null** 로 채워 전달한다(per-plugin 분해 불가). 따라서
    // 실제 RN/NAPI 빌드에선 JS plugin 이 하나라도 있으면 세 has_user_*/user_transform 이 항상 true
    // → 안전성은 오직 preserve_safe_plugins 한 신호로 결정된다. 아래 hook 별 분리(user_transform 등)는
    // 순수 Zig plugin 배열(유닛 테스트)에서만 fine-grained 하게 동작한다. 그러므로 preserve_safe_plugins
    // 를 켜는 호출자(RN preset)는 "임의 사용자 코드 주입 경로가 없을 때만" 켜야 한다(preset.ts 게이트 참조).
    self.has_unsafe_resolve_id_plugins = self.has_user_resolve_id_plugins and !self.preserve_safe_plugins;
    self.has_unsafe_load_plugins = self.has_user_load_plugins and !self.preserve_safe_plugins;
    self.has_unsafe_transform_plugins = user_transform and !self.preserve_safe_plugins;

    const u = self.transform_options_base.unsupported;
    self.helper_plugin_opts = .{
        .minify = self.transform_options_base.minify_whitespace,
        .es5 = u.async_await or u.arrow,
        // React Native-like configurable exports are not graph-level yet.
        .configurable_exports = false,
        .several_files = self.code_splitting or self.preserve_modules,
    };
    const helper = self.resolve_cache.builtins.helpers(&self.helper_plugin_opts);

    var builtin_count: usize = 1;
    if (self.codegen_transform) builtin_count += 1;

    const merged = self.allocator.alloc(plugin_mod.Plugin, self.plugins.len + builtin_count) catch return;
    var i: usize = 0;
    merged[i] = helper;
    i += 1;
    if (self.codegen_transform) {
        merged[i] = self.resolve_cache.builtins.codegen();
        i += 1;
    }
    @memcpy(merged[i..], self.plugins);
    self.plugins_with_helpers = merged;
}

pub fn pluginRunnerWithBuiltins(self: anytype) ?plugin_mod.PluginRunner {
    const list = self.plugins_with_helpers orelse self.plugins;
    if (list.len == 0) return null;
    return plugin_mod.PluginRunner.init(list);
}

/// esbuild/Rollup 관례: NUL byte prefix 또는 query (`?` 포함) 가 있는 ID 는
/// plugin 이 직접 처리할 가상 모듈. user plugin 등록 없이도 hook 을 거치게 해
/// runtime_helper_modules 외 plugin (예: vue/svelte SFC) 의 가상 ID 도 인식한다.
/// NAPI bridge (plugin_bridge.zig) 가 resolveId 결과 wrap 시점에 같은 술어를
/// 사용하므로 single source of truth 로 두기 위해 `pub` 으로 export.
pub fn isPluginVirtualId(id: []const u8) bool {
    if (id.len == 0) return false;
    if (id[0] == '\x00') return true;
    return std.mem.indexOfScalar(u8, id, '?') != null;
}

pub fn shouldRunResolveId(self: anytype, specifier: []const u8) bool {
    return self.has_user_resolve_id_plugins or runtime_helper_modules.isVirtualId(specifier) or isPluginVirtualId(specifier);
}

pub fn shouldRunLoad(self: anytype, path: []const u8) bool {
    return self.has_user_load_plugins or runtime_helper_modules.isVirtualId(path) or isPluginVirtualId(path);
}

/// A load hook reads the file it is given, so it gets the one with the contents.
fn runLoad(runner: plugin_mod.PluginRunner, module: *const Module, allocator: std.mem.Allocator, context: *plugin_mod.HookContext) plugin_mod.PluginError!?plugin_mod.PluginRunner.LoadOutcome {
    const query = module.path[module.filePath().len..];
    const file = if (module.prepared_path) |path| try std.mem.concat(allocator, u8, &.{ path, query }) else module.path;
    return runner.runLoadWithOrigin(file, allocator, context);
}

pub fn runLoadForModule(self: anytype, module: *Module, runner: ?plugin_mod.PluginRunner) LoadHookResult {
    module.runtime_helper_source = null;
    module.runtime_helper_constructor = null;
    module.runtime_helper_cache_source = null;
    module.source_from_plugin = false;
    const plugin_runner = runner orelse return .skipped;
    if (!shouldRunLoad(self, module.path)) return .skipped;

    // load 결과를 실제 모듈 소스로 채택하기 전까지는 임시 arena가 소유한다.
    const tmp_arena = module_mod.createParseArena(self.allocator) orelse {
        module.state = .ready;
        return .done;
    };
    // this.resolve (PR4): load hook 에 ResolveCache 전달 (순수 path resolution, race 없음).
    // this.emitFile (PR5): load hook 에 EmitStore 전달.
    var hook_ctx: plugin_mod.HookContext = .{ .resolve_cache = @ptrCast(self.resolve_cache), .emit_store = self.emit_store };
    const load_result = runLoad(plugin_runner, module, tmp_arena.allocator(), &hook_ctx) catch |err| switch (err) {
        error.PluginFailed, error.LoweringFailed => {
            graph_diagnostics.addPluginFailureDiag(self, hook_ctx.failure, module.path, Span.EMPTY, .resolve);
            module_mod.destroyParseArena(self.allocator, tmp_arena);
            module.state = .ready;
            return .done;
        },
        error.OutOfMemory => {
            module_mod.destroyParseArena(self.allocator, tmp_arena);
            module.state = .ready;
            return .done;
        },
    };

    if (load_result) |outcome| {
        const plugin_result = outcome.result;
        module.source_from_plugin = true;
        if (hook_ctx.source_maps == null or hook_ctx.source_maps.?.len == 0) {
            module.runtime_helper_source = runtime_helper_modules.acceptWinningLoad(outcome, &self.helper_plugin_opts);
            module.runtime_helper_constructor = runtime_helper_modules.acceptWinningModuleConstructor(outcome, &self.helper_plugin_opts);
        }
        module.parse_arena = tmp_arena;
        const arena_alloc = tmp_arena.allocator();
        const load_source_maps = hook_ctx.source_maps orelse &.{};
        if (load_source_maps.len > 0) {
            if (!graph_diagnostics.validatePluginSourceMaps(self, load_source_maps, module.path, Span.EMPTY, .transform, "load")) {
                module_mod.destroyParseArena(self.allocator, tmp_arena);
                module.parse_arena = null;
                module.state = .ready;
                return .done;
            }
            module.plugin_source_maps = load_source_maps;
        }

        if (plugin_result.resolve_dir) |dir| {
            const owned = self.allocator.dupe(u8, dir) catch {
                module_mod.destroyParseArena(self.allocator, tmp_arena);
                module.parse_arena = null;
                module.state = .ready;
                return .done;
            };
            if (module.resolve_dir) |previous| self.allocator.free(previous);
            module.resolve_dir = owned;
        }

        // plugin 이 부여한 meta (JSON 문자열) 를 모듈에 귀속 (#1880 PR2).
        // plugin_result.meta 는 pluginLoad 가 parse_arena(tmp_arena) 로 dupe 했으므로 그대로 borrow.
        if (plugin_result.meta) |m| module.plugin_meta = m;
        // syntheticNamedExports (#3664 P2) — linker 가 missing named import 를 이 export 의 member 로
        // fallback. parse_arena 소유(meta 동일 패턴).
        if (plugin_result.synthetic_named_exports) |s| module.synthetic_named_exports = s;

        if (plugin_result.loader) |loader_override| {
            module.loader = loader_override;
            module.module_type = plugin_result.module_type orelse
                moduleTypeForLoader(ModuleType.fromExtension(std.fs.path.extension(module.path)), loader_override);
            if (assetSourceFromBytes(arena_alloc, loader_override, plugin_result.contents, module.path)) |expr| {
                module.source = expr;
                module.module_type = .js;
                module.exports_kind = .commonjs;
                module.wrap_kind = .cjs;
                module.side_effects = false;
                module.state = .ready;
                return .done;
            }
            // 여기서 값 표현식으로 낮출 수 없는 loader는 각자의 파이프라인으로 계속 진행한다.
            module.source = plugin_result.contents;
            if (loader_override == .file or loader_override == .copy) {
                module.loader_explicit = true;
                return .applied_file;
            }
        } else {
            // plugin contract: load 가 loader 명시 안 하면 contents 는 JS 로 가정.
            // 기본은 `.javascript` + `.js` 로 강제 (esbuild / rolldown 동일 — #3024 회귀
            // 해소). 다만 plugin 가상 ID (NUL prefix 또는 query 포함) 의 경우 addModule
            // 의 `loaderExtensionFor` 가 이미 SFC sub-import 의 `lang.X` query 로
            // `.css/.ts` 등을 결정해뒀고, 그게 plugin 이 반환한 실제 컨텐츠 확장자다 — 그
            // 때만 module 의 loader/module_type 을 유지한다 (#3022). `isPluginVirtualId`
            // 는 같은 파일의 single source of truth.
            const is_virtual_id = isPluginVirtualId(module.path);
            const has_explicit_non_js_loader = module.loader != .javascript and module.loader != .none;
            const is_typescript_module_type = module.module_type == .ts or module.module_type == .tsx;
            // A plugin gives JS for an import with an attribute as well.
            const keep_module_typing = is_virtual_id and types.PathAttribute.fromPath(module.path) == null and
                (has_explicit_non_js_loader or
                    (module.loader == .javascript and is_typescript_module_type));
            if (!keep_module_typing) {
                module.loader = .javascript;
                module.module_type = .js;
            }
            module.source = plugin_result.contents;
        }
        return .applied;
    }

    module_mod.destroyParseArena(self.allocator, tmp_arena);
    return .skipped;
}

pub fn runTransformForModule(
    self: anytype,
    module: *Module,
    arena_alloc: std.mem.Allocator,
    runner: ?plugin_mod.PluginRunner,
) TransformHookResult {
    const plugin_runner = runner orelse return .skipped;
    if (!self.has_transform_plugins) return .skipped;

    // this.getModuleInfo (PR3 self-only): graph 대신 현재 모듈 포인터만 전달.
    // graph 조회를 하지 않으므로 discovery 병렬 단계의 race 가 없다. self 모듈의 path/source/
    // plugin_meta 는 worker 가 load 단계에서 이미 확정해 안전하게 읽을 수 있다.
    var hook_ctx: plugin_mod.HookContext = .{ .current_module = @ptrCast(module), .resolve_cache = @ptrCast(self.resolve_cache), .emit_store = self.emit_store };
    const transform_result = plugin_runner.runTransform(module.source, module.path, arena_alloc, &hook_ctx) catch |err| switch (err) {
        error.PluginFailed, error.LoweringFailed => {
            graph_diagnostics.addPluginFailureDiag(self, hook_ctx.failure, module.path, Span.EMPTY, .transform);
            module.state = .ready;
            return .done;
        },
        error.OutOfMemory => {
            module.state = .ready;
            return .done;
        },
    };
    // transform hook 의 { meta } 를 module.plugin_meta 에 deep merge (#1880 #3664 P1).
    // Rollup transform 은 code 없이 meta 만 반환할 수 있으므로 transform_result 유무와 무관하게
    // 처리한다. 결과/입력 meta 모두 parse_arena(arena_alloc) 소유 = module 수명과 동일(load meta
    // 동일 패턴). worker 가 결과로 반환 → main 이 module 에 저장하는 경로라 graph race 없음.
    if (hook_ctx.meta) |tm| {
        module.plugin_meta = plugin_mod.mergeMetaJson(arena_alloc, module.plugin_meta, tm) catch module.plugin_meta;
    }
    if (transform_result) |result| {
        if (hook_ctx.source_maps) |maps| {
            if (!graph_diagnostics.validatePluginSourceMaps(self, maps, module.path, Span.EMPTY, .transform, "transform")) {
                module.state = .ready;
                return .done;
            }
            if (module.plugin_source_maps.len > 0) {
                module.plugin_source_maps = std.mem.concat(arena_alloc, []const u8, &.{
                    module.plugin_source_maps,
                    maps,
                }) catch {
                    module.state = .ready;
                    return .done;
                };
            } else {
                module.plugin_source_maps = maps;
            }
        }
        module.source = result;
        // Even an equal-byte or in-place user transform is a new source
        // producer, not the winning builtin constructor.
        module.runtime_helper_source = null;
        module.runtime_helper_constructor = null;
        module.runtime_helper_cache_source = null;
        return .applied;
    }
    return .skipped;
}
