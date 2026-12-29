const std = @import("std");
const Bundler = @import("../composition.zig").Bundler;
const IncrementalBundler = @import("../composition.zig").incremental.IncrementalBundler;
const BundleResult = @import("../composition.zig").BundleResult;
const CompiledOutputCache = @import("../domain/cache/compiled_cache.zig").CompiledOutputCache;
const plugin_mod = @import("../ports/plugin.zig");
const module_store = @import("../domain/graph/module_store.zig");
const test_helpers = @import("test_helpers.zig");
const writeFile = test_helpers.writeFile;
const absPath = test_helpers.absPath;
const rebuildPage = test_helpers.rebuildPage;

fn corruptTrackedFunctionSymbol(ctx: ?*anyopaque, api: *plugin_mod.AstTransformCtx, func: plugin_mod.FunctionInfo) plugin_mod.PluginError!void {
    const calls: *usize = @ptrCast(@alignCast(ctx orelse return error.PluginFailed));
    calls.* += 1;
    if (func.node_tag != .function_declaration) return;

    const ast = api.transformer.ast;
    const function = ast.getNode(func.node_idx);
    const binding = ast.readExtraNode(function.data.extra, @import("../../parser/ast.zig").FunctionExtra.name);
    if (binding.isNone() or ast.getNode(binding).tag != .binding_identifier) return error.PluginFailed;
    const raw: usize = @intCast(@backingInt(binding));
    if (raw >= api.transformer.symbol_ids.items.len) return error.PluginFailed;
    const id = api.transformer.symbol_ids.items[raw] orelse return error.PluginFailed;
    // A function container need not own a SID. Corrupt its actual declaration
    // binding in the current producer graph, rather than clearing an already
    // empty container slot or a secondary transformer projection.
    if (api.transformer.semantic_editor) |*editor| {
        if (raw >= editor.symbol_ids.items.len or editor.symbol_ids.items[raw] != id) return error.PluginFailed;
        editor.symbol_ids.items[raw] = null;
    }
    api.transformer.symbol_ids.items[raw] = null;
}

fn failFirstLegacyTransform(
    ctx: ?*anyopaque,
    _: []const u8,
    _: []const u8,
    _: std.mem.Allocator,
    _: *plugin_mod.HookContext,
) plugin_mod.PluginError!?[]const u8 {
    const calls: *usize = @ptrCast(@alignCast(ctx orelse return error.PluginFailed));
    calls.* += 1;
    if (calls.* == 1) return error.PluginFailed;
    return null;
}

/// RebuildSuccess.changed_modules ownership 을 받아 안전하게 해제.
/// id/code/map 이 allocator.dupe 복사본이므로 freeAll 필수.
fn freeChanged(modules: []const BundleResult.ModuleDevCode) void {
    BundleResult.ModuleDevCode.freeAll(modules, std.testing.allocator);
}

test "IncrementalBundler: first build is full rebuild" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "console.log('hello');");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    defer ib.deinit();

    // 첫 빌드: 전체 재빌드
    const result = try rebuildPage(&ib, std.testing.io, null);
    switch (result) {
        .success => |r| {
            try std.testing.expect(r.graph_changed); // 첫 빌드는 항상 graph_changed
            try std.testing.expect(r.paths.len > 0);
        },
        .build_error => return error.TestUnexpectedResult,
        .fatal => return error.TestUnexpectedResult,
    }
}

test "IncrementalBundler: second build without changes has no changed modules" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "console.log('hello');");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    defer ib.deinit();

    // 첫 빌드
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            .build_error => |e| std.testing.allocator.free(e),
            .fatal => {},
        }
    }

    // 두 번째 빌드: 변경 없음 → changed_modules 비어있어야 함
    const result = try rebuildPage(&ib, std.testing.io, null);
    switch (result) {
        .success => |r| {
            defer freeChanged(r.changed_modules);
            try std.testing.expectEqual(false, r.graph_changed);
            try std.testing.expectEqual(@as(usize, 0), r.changed_modules.len);
        },
        .build_error => return error.TestUnexpectedResult,
        .fatal => return error.TestUnexpectedResult,
    }
}

test "IncrementalBundler: detects code change in modified file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    });
    defer ib.deinit();

    // 첫 빌드
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            .build_error => |e| std.testing.allocator.free(e),
            .fatal => {},
        }
    }

    // util.ts 수정
    try writeFile(tmp.dir, "util.ts", "export const x = 42;");

    // 증분 빌드: util.ts 변경 감지
    const result = try rebuildPage(&ib, std.testing.io, null);
    switch (result) {
        .success => |r| {
            defer freeChanged(r.changed_modules);
            try std.testing.expect(r.changed_modules.len > 0);
        },
        .build_error => return error.TestUnexpectedResult,
        .fatal => return error.TestUnexpectedResult,
    }
}

test "IncrementalBundler: changed module code keeps bundle require rewrites" {
    // Expo/RN dev server 회귀 재현:
    // clean bundle에서는 import/asset require가 require_xxx()로 치환되지만,
    // 증분 HMR payload에서 원본 specifier require가 다시 emit되면 런타임 resolver가
    // `@/...` 또는 asset specifier를 처리하지 못하고 무한 reload/fallback으로 이어진다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "dep.ts", "export const label = 'dep';");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "icon.png", .data = &.{ 0x89, 0x50, 0x4E, 0x47 } });
    try writeFile(tmp.dir, "index.ts",
        \\import { label } from './dep';
        \\const icon = require('./icon.png');
        \\console.log(label, icon, 1);
    );

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
        .loader_overrides = &.{.{ .ext = ".png", .loader = .dataurl }},
    });
    defer ib.deinit();

    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            .build_error => |e| {
                std.testing.allocator.free(e);
                return error.TestUnexpectedResult;
            },
            .fatal => return error.TestUnexpectedResult,
        }
    }

    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\import { label } from './dep';
        \\const icon = require('./icon.png');
        \\console.log(label, icon, 2);
    );

    const result = try rebuildPage(&ib, std.testing.io, null);
    switch (result) {
        .success => |r| {
            defer freeChanged(r.changed_modules);
            try std.testing.expect(r.changed_modules.len > 0);

            var saw_index = false;
            for (r.changed_modules) |m| {
                if (std.mem.indexOf(u8, m.id, "index.ts") == null) continue;
                saw_index = true;
                try std.testing.expect(std.mem.indexOf(u8, m.code, "require('./icon.png')") == null);
                try std.testing.expect(std.mem.indexOf(u8, m.code, "require(\"./icon.png\")") == null);
                try std.testing.expect(std.mem.indexOf(u8, m.code, "require('./dep')") == null);
                try std.testing.expect(std.mem.indexOf(u8, m.code, "require(\"./dep\")") == null);
                // dev 모드 HMR module code 는 bundle-local `require_icon` 가 보이지 않으므로
                // CJS require rewrite 도 registry 에서 찾고, 번호가 가리키는 ID 를 함께 보낸다.
                try std.testing.expect(std.mem.indexOf(u8, m.code, "require_icon()") == null);
                try std.testing.expect(std.mem.indexOf(u8, m.code, "(__zntc_fn(") != null);
                try std.testing.expect(std.mem.indexOf(u8, m.code, "icon.png\"") != null);
            }
            try std.testing.expect(saw_index);
        },
        .build_error => return error.TestUnexpectedResult,
        .fatal => return error.TestUnexpectedResult,
    }
}

test "IncrementalBundler: changed HMR module rewrites mixed alias imports" {
    // 테스트앱 재현: 증분 HMR payload에서 alias import가 raw `require("~/...")`
    // 로 돌아오면 RN eval 스코프에서 global require가 없어 실패한다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "src/core/settings/index.ts",
        \\export * from './optionStore';
    );
    try writeFile(tmp.dir, "src/core/settings/optionStore.ts",
        \\export const defaultOptions = { mode: 'dev' };
    );
    try writeFile(tmp.dir, "src/widgets/loading/index.js",
        \\import LoadingRing from './LoadingRing';
        \\export { LoadingRing };
    );
    try writeFile(tmp.dir, "src/widgets/loading/LoadingRing.js",
        \\export default function LoadingRing() {
        \\  return null;
        \\}
    );
    try writeFile(tmp.dir, "src/App.tsx",
        \\import { defaultOptions as appDefaults } from '~/core/settings';
        \\import { LoadingRing } from '~/widgets/loading';
        \\export default function App() {
        \\  return [appDefaults.mode, LoadingRing, 1];
        \\}
    );

    const entry = try absPath(&tmp, "src/App.tsx");
    defer std.testing.allocator.free(entry);
    const root = try absPath(&tmp, ".");
    defer std.testing.allocator.free(root);
    const src_prefix = try std.fmt.allocPrint(std.testing.allocator, "{s}/src/", .{root});
    defer std.testing.allocator.free(src_prefix);

    const ts_path_targets = [_]@import("../../config.zig").TsConfig.PathEntry.Target{
        .{ .prefix = src_prefix, .suffix = "" },
    };
    const ts_paths = [_]@import("../../config.zig").TsConfig.PathEntry{
        .{
            .key_prefix = "~/",
            .key_suffix = "",
            .has_wildcard = true,
            .targets = &ts_path_targets,
        },
    };

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
        .dev_mode = true,
        .collect_module_codes = true,
        .ts_paths = &ts_paths,
    });
    defer ib.deinit();

    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            .build_error => |e| {
                std.testing.allocator.free(e);
                return error.TestUnexpectedResult;
            },
            .fatal => return error.TestUnexpectedResult,
        }
    }

    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "src/App.tsx",
        \\import { defaultOptions as appDefaults } from '~/core/settings';
        \\import { LoadingRing } from '~/widgets/loading';
        \\export default function App() {
        \\  return [appDefaults.mode, LoadingRing, 2];
        \\}
    );

    const result = try rebuildPage(&ib, std.testing.io, null);
    switch (result) {
        .success => |r| {
            defer freeChanged(r.changed_modules);
            try std.testing.expect(r.changed_modules.len > 0);

            var saw_app = false;
            for (r.changed_modules) |m| {
                if (std.mem.indexOf(u8, m.id, "src/App.tsx") == null) continue;
                saw_app = true;
                try std.testing.expect(std.mem.indexOf(u8, m.code, "require(\"~/") == null);
                try std.testing.expect(std.mem.indexOf(u8, m.code, "require('~/") == null);
                try std.testing.expect(std.mem.indexOf(u8, m.code, "__zntc_fn(") != null);
            }
            try std.testing.expect(saw_app);
        },
        .build_error => return error.TestUnexpectedResult,
        .fatal => return error.TestUnexpectedResult,
    }
}

test "Bundler watch path: changed HMR module rewrites mixed alias imports" {
    // 테스트앱 재현: NAPI watch 경로는 첫 빌드부터 module_store/compiled_cache를
    // 유지하고, 리빌드 때 changed_files와 skip_bundle_output을 함께 사용한다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "src/core/settings/index.ts",
        \\export * from './optionStore';
    );
    try writeFile(tmp.dir, "src/core/settings/optionStore.ts",
        \\export const defaultOptions = { mode: 'dev' };
    );
    try writeFile(tmp.dir, "src/widgets/loading/index.js",
        \\import LoadingRing from './LoadingRing';
        \\export { LoadingRing };
    );
    try writeFile(tmp.dir, "src/widgets/loading/LoadingRing.js",
        \\export default function LoadingRing() {
        \\  return null;
        \\}
    );
    try writeFile(tmp.dir, "src/widgets/header/index.js",
        \\export { HeaderSlot } from './HeaderSlot';
    );
    try writeFile(tmp.dir, "src/widgets/header/HeaderSlot.js",
        \\export function HeaderSlot() {
        \\  return null;
        \\}
    );
    try writeFile(tmp.dir, "src/App.tsx",
        \\import { defaultOptions as appDefaults } from '~/core/settings';
        \\import { LoadingRing } from '~/widgets/loading';
        \\import { HeaderSlot } from '~/widgets/header';
        \\export default function App() {
        \\  return [appDefaults.mode, LoadingRing, HeaderSlot, 1];
        \\}
    );

    const entry = try absPath(&tmp, "src/App.tsx");
    defer std.testing.allocator.free(entry);
    const root = try absPath(&tmp, ".");
    defer std.testing.allocator.free(root);
    const src_prefix = try std.fmt.allocPrint(std.testing.allocator, "{s}/src/", .{root});
    defer std.testing.allocator.free(src_prefix);

    const ts_path_targets = [_]@import("../../config.zig").TsConfig.PathEntry.Target{
        .{ .prefix = src_prefix, .suffix = "" },
    };
    const ts_paths = [_]@import("../../config.zig").TsConfig.PathEntry{
        .{
            .key_prefix = "~/",
            .key_suffix = "",
            .has_wildcard = true,
            .targets = &ts_path_targets,
        },
    };

    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var compiled_cache = CompiledOutputCache.init(std.testing.allocator);
    defer compiled_cache.deinit();

    const initial_opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .platform = .react_native,
        .dev_mode = true,
        .collect_module_codes = true,
        .module_store = &store,
        .compiled_cache = &compiled_cache,
        .ts_paths = &ts_paths,
        .sourcemap = .{ .enable = true, .lazy = true },
    });
    var resolve_cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, initial_opts);
    defer resolve_cache.deinit();

    var initial = Bundler.init(std.testing.allocator, initial_opts);
    var initial_result = try initial.bundle(std.testing.io);
    defer initial_result.deinit(std.testing.allocator);
    defer initial.deinit();
    try std.testing.expect(!initial_result.hasErrors());

    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "src/App.tsx",
        \\import { defaultOptions as appDefaults } from '~/core/settings';
        \\import { LoadingRing } from '~/widgets/loading';
        \\import { HeaderSlot } from '~/widgets/header';
        \\export default function App() {
        \\  return [appDefaults.mode, LoadingRing, HeaderSlot, 2];
        \\}
    );

    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var rebuild_opts = initial_opts;
    rebuild_opts.changed_files = &touched;
    rebuild_opts.skip_bundle_output = true;

    var rebuild = Bundler.initWithResolveCache(std.testing.allocator, rebuild_opts, &resolve_cache);
    var rebuild_result = try rebuild.bundle(std.testing.io);
    defer rebuild_result.deinit(std.testing.allocator);
    defer rebuild.deinit();
    try std.testing.expect(!rebuild_result.hasErrors());

    const codes = rebuild_result.module_dev_codes orelse return error.TestUnexpectedResult;
    var saw_app = false;
    for (codes) |m| {
        if (std.mem.indexOf(u8, m.id, "src/App.tsx") == null) continue;
        saw_app = true;
        try std.testing.expect(std.mem.indexOf(u8, m.code, "require(\"~/") == null);
        try std.testing.expect(std.mem.indexOf(u8, m.code, "require('~/") == null);
        try std.testing.expect(std.mem.indexOf(u8, m.code, "__zntc_fn(") != null);
    }
    try std.testing.expect(saw_app);
}

test "IncrementalBundler: detects graph change (new import)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "console.log('hello');");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    defer ib.deinit();

    // 첫 빌드 (1개 모듈)
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            .build_error => |e| std.testing.allocator.free(e),
            .fatal => {},
        }
    }

    // 새 모듈 추가 + import 추가
    try writeFile(tmp.dir, "extra.ts", "export const y = 2;");
    try writeFile(tmp.dir, "index.ts", "import { y } from './extra';\nconsole.log(y);");

    // 증분 빌드: 모듈 수 변경 → graph_changed
    const result = try rebuildPage(&ib, std.testing.io, null);
    switch (result) {
        .success => |r| {
            defer freeChanged(r.changed_modules);
            try std.testing.expect(r.graph_changed);
        },
        .build_error => return error.TestUnexpectedResult,
        .fatal => return error.TestUnexpectedResult,
    }
}

test "IncrementalBundler: detects graph change when import removed (module deleted)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "extra.ts", "export const y = 2;");
    try writeFile(tmp.dir, "index.ts", "import { y } from './extra';\nconsole.log(y);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    defer ib.deinit();

    // 첫 빌드 (2개 모듈: index.ts + extra.ts)
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            .build_error => |e| std.testing.allocator.free(e),
            .fatal => {},
        }
    }

    // import 제거 → extra.ts가 그래프에서 빠짐
    try writeFile(tmp.dir, "index.ts", "console.log('no import');");

    // 증분 빌드: 모듈 수 변경 → graph_changed
    const result = try rebuildPage(&ib, std.testing.io, null);
    switch (result) {
        .success => |r| {
            defer freeChanged(r.changed_modules);
            try std.testing.expect(r.graph_changed);
        },
        .build_error => return error.TestUnexpectedResult,
        .fatal => return error.TestUnexpectedResult,
    }
}

test "IncrementalBundler: second file change should NOT trigger graph_changed (#951)" {
    // 이슈 #951 재현: 첫 HMR → 두번째 full reload → 이후 정상
    // 그래프 구조(import 관계)가 변하지 않는데 두 번째 변경에서 graph_changed=true가 됨
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 3단계 import chain: index → App → util
    try writeFile(tmp.dir, "util.ts", "export const helper = () => 'v1';");
    try writeFile(tmp.dir, "App.ts", "import { helper } from './util';\nexport const msg = helper();");
    try writeFile(tmp.dir, "index.ts", "import { msg } from './App';\nconsole.log(msg);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    });
    defer ib.deinit();

    // 1) 첫 빌드 (graph_changed=true 예상, 첫 빌드이므로)
    var first_path_count: usize = 0;
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| {
                try std.testing.expect(s.graph_changed);
                first_path_count = s.paths.len;
                freeChanged(s.changed_modules);
            },
            .build_error => |e| {
                std.testing.allocator.free(e);
                return error.TestUnexpectedResult;
            },
            .fatal => return error.TestUnexpectedResult,
        }
    }

    // mtime 차이를 보장하기 위해 약간 대기
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};

    // 2) 첫 번째 파일 변경 → 증분 빌드 (graph_changed=false 예상)
    try writeFile(tmp.dir, "App.ts", "import { helper } from './util';\nexport const msg = helper() + ' v2';");
    var second_path_count: usize = 0;
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| {
                defer freeChanged(s.changed_modules);
                second_path_count = s.paths.len;
                try std.testing.expectEqual(first_path_count, second_path_count);
                try std.testing.expectEqual(false, s.graph_changed);
            },
            .build_error => |e| {
                std.testing.allocator.free(e);
                return error.TestUnexpectedResult;
            },
            .fatal => return error.TestUnexpectedResult,
        }
    }

    // mtime 차이를 보장하기 위해 약간 대기
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};

    // 3) 두 번째 파일 변경 → 증분 빌드 (graph_changed=false 이어야 함!)
    //    이슈 #951: 이 시점에서 graph_changed=true가 되어 full-reload가 발생함
    try writeFile(tmp.dir, "App.ts", "import { helper } from './util';\nexport const msg = helper() + ' v3';");
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| {
                defer freeChanged(s.changed_modules);
                // 핵심 검증: 두 번째 변경에서도 graph_changed=false여야 함
                try std.testing.expectEqual(second_path_count, s.paths.len);
                try std.testing.expectEqual(false, s.graph_changed);
                try std.testing.expect(s.changed_modules.len > 0);
            },
            .build_error => |e| {
                std.testing.allocator.free(e);
                return error.TestUnexpectedResult;
            },
            .fatal => return error.TestUnexpectedResult,
        }
    }

    // 4) 세 번째 파일 변경도 graph_changed=false여야 함 (안정성 확인)
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "util.ts", "export const helper = () => 'v4';");
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| {
                defer freeChanged(s.changed_modules);
                try std.testing.expectEqual(false, s.graph_changed);
            },
            .build_error => |e| {
                std.testing.allocator.free(e);
                return error.TestUnexpectedResult;
            },
            .fatal => return error.TestUnexpectedResult,
        }
    }
}

test "IncrementalBundler: build error returns error message" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "console.log('ok');");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    defer ib.deinit();

    // 첫 빌드
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            .build_error => |e| std.testing.allocator.free(e),
            .fatal => {},
        }
    }

    // 구문 에러 삽입
    try writeFile(tmp.dir, "index.ts", "console.log(;);");

    // 재빌드 → 에러 또는 성공 (파서가 에러 복구할 수 있음)
    const result = try rebuildPage(&ib, std.testing.io, null);
    // 파서 에러 복구 수준에 따라 build_error 또는 success
    switch (result) {
        .success => |r| {
            freeChanged(r.changed_modules);
        },
        .build_error => |err_msg| {
            defer std.testing.allocator.free(err_msg);
            try std.testing.expect(std.mem.indexOf(u8, err_msg, "error") != null);
        },
        .fatal => {},
    }
}

test "IncrementalBundler: retained graph refresh failure forces a fresh same-input build" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.js", "function retained() { return 1; }\nconsole.log(retained());");

    const entry = try absPath(&tmp, "index.js");
    defer std.testing.allocator.free(entry);

    var hook_calls: usize = 0;
    const plugins = [_]plugin_mod.Plugin{.{
        .name = "corrupt-tracked-function-identity",
        .context = &hook_calls,
        .onFunction = corruptTrackedFunctionSymbol,
        .ast_graph_contract = .tracked_function_edits,
    }};
    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
        .plugins = &plugins,
    });
    ib.enable_persistence = true;
    defer ib.deinit();

    // The faulty hook is rejected before candidate publication. The installed
    // parser AST and empty transform cache must survive the failure, and the
    // next same-input rebuild must execute the hook again.
    {
        const first = try rebuildPage(&ib, std.testing.io, null);
        switch (first) {
            .build_error => |message| {
                defer std.testing.allocator.free(message);
                try std.testing.expect(std.mem.indexOf(u8, message, "Post-transform semantic graph refresh failed") != null);
            },
            .success => |success| {
                freeChanged(success.changed_modules);
                return error.ExpectedRetainedGraphRefreshFailure;
            },
            .fatal => return error.UnexpectedFatalBuild,
        }
    }

    try std.testing.expect(ib.needs_full_rebuild);
    try std.testing.expect(hook_calls > 0);
    const first_attempt_hook_calls = hook_calls;
    const failed_graph = &(ib.persistent_graph orelse return error.MissingPersistentGraph);
    const failed_module = failed_graph.findModuleByPath(entry) orelse return error.MissingFailedModule;
    try std.testing.expectEqual(@import("../domain/graph/module.zig").Module.State.ready, failed_module.state);
    try std.testing.expect(failed_module.transform_cache == null);
    try std.testing.expect(failed_module.ast.?.transformed_root == null);

    // This is the same source and no file notification is supplied. The real
    // IncrementalBundler error recovery must choose a cold graph preparation
    // and execute the faulty hook again. The failed candidate never replaces
    // the installed parser AST or publishes its transform cache.
    {
        const second = try rebuildPage(&ib, std.testing.io, null);
        switch (second) {
            .build_error => |message| {
                defer std.testing.allocator.free(message);
                try std.testing.expect(std.mem.indexOf(u8, message, "Post-transform semantic graph refresh failed") != null);
            },
            .success => |success| {
                freeChanged(success.changed_modules);
                return error.StaleRetainedGraphWasReused;
            },
            .fatal => return error.UnexpectedFatalBuild,
        }
    }

    try std.testing.expect(ib.needs_full_rebuild);
    try std.testing.expect(hook_calls > first_attempt_hook_calls);
    const rebuilt_graph = &(ib.persistent_graph orelse return error.MissingPersistentGraph);
    const rebuilt_module = rebuilt_graph.findModuleByPath(entry) orelse return error.MissingRebuiltModule;
    try std.testing.expectEqual(@import("../domain/graph/module.zig").Module.State.ready, rebuilt_module.state);
    try std.testing.expect(rebuilt_module.transform_cache == null);
    try std.testing.expect(rebuilt_module.ast.?.transformed_root == null);
}

test "persistent Bundler: retained graph refresh error cannot become same-input preserved success" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.js", "function retained() { return 1; }\nconsole.log(retained());");

    const entry = try absPath(&tmp, "index.js");
    defer std.testing.allocator.free(entry);

    var hook_calls: usize = 0;
    const plugins = [_]plugin_mod.Plugin{.{
        .name = "corrupt-tracked-function-identity",
        .context = &hook_calls,
        .onFunction = corruptTrackedFunctionSymbol,
        .ast_graph_contract = .tracked_function_edits,
    }};
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    const base_options: @import("../composition.zig").BundleOptions = .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
        .plugins = &plugins,
        .module_store = &store,
        .preserve_topology = true,
    };
    var resolve_cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, base_options);
    defer resolve_cache.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &resolve_cache);
    defer graph.deinit();

    // The first real persistent-graph build rejects the faulty tracked hook
    // before publishing the candidate AST or transform cache.
    {
        var bundler = Bundler.initWithGraph(std.testing.allocator, base_options, &resolve_cache, &graph);
        defer bundler.deinit();
        var result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.hasErrors());
        var saw_refresh_error = false;
        for (result.getDiagnostics()) |diag| {
            if (std.mem.indexOf(u8, diag.message, "Post-transform semantic graph refresh failed") != null)
                saw_refresh_error = true;
        }
        try std.testing.expect(saw_refresh_error);
    }

    try std.testing.expect(graph.preserved_graph_invalidated);
    const failed_module = graph.findModuleByPath(entry) orelse return error.MissingFailedModule;
    try std.testing.expectEqual(@import("../domain/graph/module.zig").Module.State.ready, failed_module.state);
    try std.testing.expect(failed_module.transform_cache == null);
    try std.testing.expect(failed_module.ast.?.transformed_root == null);
    try std.testing.expect(hook_calls > 0);
    const first_attempt_hook_calls = hook_calls;

    // Match the NAPI watch caller: same source, preserve_topology still enabled,
    // but this retry has no changed-file entries. The graph must be prepared and
    // parsed from source before the no-change fast path can clear the diagnostic.
    var unchanged_files: std.StringHashMapUnmanaged(void) = .empty;
    var retry_options = base_options;
    retry_options.changed_files = &unchanged_files;
    {
        var bundler = Bundler.initWithGraph(std.testing.allocator, retry_options, &resolve_cache, &graph);
        defer bundler.deinit();
        var result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.hasErrors());
        var saw_refresh_error = false;
        for (result.getDiagnostics()) |diag| {
            if (std.mem.indexOf(u8, diag.message, "Post-transform semantic graph refresh failed") != null)
                saw_refresh_error = true;
        }
        try std.testing.expect(saw_refresh_error);
    }

    try std.testing.expectEqual(@as(usize, 1), graph.topology_fallback_count);
    try std.testing.expect(hook_calls > first_attempt_hook_calls);
    try std.testing.expect(graph.preserved_graph_invalidated);
    const retried_module = graph.findModuleByPath(entry) orelse return error.MissingRetriedModule;
    try std.testing.expectEqual(@import("../domain/graph/module.zig").Module.State.ready, retried_module.state);
    try std.testing.expect(retried_module.transform_cache == null);
    try std.testing.expect(retried_module.ast.?.transformed_root == null);
}

test "persistent Bundler: legacy transform error retries from source on unchanged input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.js", "function legacy() { return 4; }\nconsole.log(legacy());");

    const entry = try absPath(&tmp, "index.js");
    defer std.testing.allocator.free(entry);

    var hook_calls: usize = 0;
    const plugins = [_]plugin_mod.Plugin{.{
        .name = "legacy-fail-once-transform",
        .context = &hook_calls,
        .transform = failFirstLegacyTransform,
    }};
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    const base_options: @import("../composition.zig").BundleOptions = .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
        .plugins = &plugins,
        .module_store = &store,
        .preserve_topology = true,
    };
    var resolve_cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, base_options);
    defer resolve_cache.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &resolve_cache);
    defer graph.deinit();

    // A Rollup-style string transform hook may fail before parsing, leaving a
    // ready module and an error diagnostic in the persistent graph.
    {
        var bundler = Bundler.initWithGraph(std.testing.allocator, base_options, &resolve_cache, &graph);
        defer bundler.deinit();
        var result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.hasErrors());
    }
    try std.testing.expect(graph.preserved_graph_invalidated);
    try std.testing.expectEqual(@as(usize, 1), hook_calls);

    // No changed-file notification is present. The next build must discard the
    // errored state, rerun the legacy hook, and publish the now-valid source.
    var unchanged_files: std.StringHashMapUnmanaged(void) = .empty;
    var retry_options = base_options;
    retry_options.changed_files = &unchanged_files;
    {
        var bundler = Bundler.initWithGraph(std.testing.allocator, retry_options, &resolve_cache, &graph);
        defer bundler.deinit();
        var result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
    }

    try std.testing.expectEqual(@as(usize, 1), graph.topology_fallback_count);
    try std.testing.expectEqual(@as(usize, 2), hook_calls);
    try std.testing.expect(!graph.preserved_graph_invalidated);
    const rebuilt_module = graph.findModuleByPath(entry) orelse return error.MissingRebuiltModule;
    try std.testing.expectEqual(@import("../domain/graph/module.zig").Module.State.ready, rebuilt_module.state);
}

test "IncrementalBundler: cache-hit 충돌 모듈의 rename 이 fresh 빌드와 byte-identical (RFC #3940 L.5c)" {
    // RFC #3940 L.5c 로 Symbol.canonical_name field 가 제거되어 rename 은 build-scope
    // Linker.rename_table 에만 산다. 삭제된 canonical_name UAF 테스트의 대체 — 충돌 rename 된
    // 모듈이 다음 build 에서 cache-hit(semantic 재사용) 될 때, 새 build 의 rename_table 이
    // 정확히 재계산돼 from-scratch 빌드와 동일한 번들을 stale/garbage 없이 내는지 검증한다.
    // (구 버그: 이전 build 의 freed canonical_strings 포인터가 store 모듈에 dangling →
    // cache-hit 시 garbage emit.)
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 같은 이름 'count' 가 두 모듈에서 export → 충돌 → 한쪽이 count$1 로 rename.
    try writeFile(tmp.dir, "a.ts", "export const count = 1;");
    try writeFile(tmp.dir, "b.ts", "export const count = 2;");
    try writeFile(tmp.dir, "index.ts",
        \\import { count as A } from './a';
        \\import { count as B } from './b';
        \\console.log(A, B);
        \\
    );

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    // store 를 mtime 까지 워밍 (B3: 첫 build 부터 cache put).
    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    defer ib.deinit();
    for (0..2) |_| {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }

    // index.ts 만 수정 → 충돌 모듈 a.ts/b.ts 는 cache-hit. (mtime 변별 위해 sleep.)
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\import { count as A } from './a';
        \\import { count as B } from './b';
        \\console.log(A, B, 1);
        \\
    );

    // (1) store 공유 빌드: index.ts reparse, a.ts/b.ts cache-hit.
    var cached = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .module_store = &ib.persistent_store,
    });
    defer cached.deinit();
    var cached_result = try cached.bundle(std.testing.io);
    defer cached_result.deinit(std.testing.allocator);

    // cache-hit 확인: index.ts 만 reparse, 충돌 모듈 a.ts/b.ts 는 미-reparse.
    try std.testing.expect(cached_result.reparsed_paths != null);
    var saw_index = false;
    for (cached_result.reparsed_paths.?) |p| {
        if (std.mem.endsWith(u8, p, "a.ts")) return error.ConflictModuleReparsed;
        if (std.mem.endsWith(u8, p, "b.ts")) return error.ConflictModuleReparsed;
        if (std.mem.endsWith(u8, p, "index.ts")) saw_index = true;
    }
    try std.testing.expect(saw_index);

    // (2) from-scratch 빌드 (store 없음, 수정된 index.ts 읽음).
    var fresh = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    defer fresh.deinit();
    var fresh_result = try fresh.bundle(std.testing.io);
    defer fresh_result.deinit(std.testing.allocator);

    // 충돌 rename 이 실제로 발생(non-vacuous) + 출력이 valid UTF-8 (stale/garbage 0).
    try std.testing.expect(std.mem.indexOf(u8, fresh_result.output, "count$1") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cached_result.output));

    // 핵심: cache-hit 출력이 from-scratch 출력과 byte-identical — cache-hit 충돌 모듈의
    // rename 이 새 build 의 rename_table 로 정확히 재계산됨(stale pointer 없음).
    try std.testing.expectEqualStrings(fresh_result.output, cached_result.output);
}

test "#4819 namespace and enum final names survive module-store cache reuse" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import { enumValue, nestedName, namespaceValue } from './feature';
        \\import { Color as otherColor, _classDecorators as otherNamespace, marker } from './collision';
        \\console.log(enumValue, nestedName(), namespaceValue, otherColor, otherNamespace, marker);
    );
    try writeFile(tmp.dir, "feature.ts",
        \\export enum Color { Red = 1, Green = Red + 1 }
        \\export const enumValue = Color.Green;
        \\export namespace classDecorators { export const first = 2; }
        \\export namespace classDecorators { export const second = 3; }
        \\export const namespaceValue = classDecorators.first + classDecorators.second;
        \\export function nestedName() { const Color$1 = 5; return Color$1; }
    );
    try writeFile(tmp.dir, "collision.ts",
        \\export const Color = 99;
        \\export const _classDecorators = 98;
        \\export const marker = 1;
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();

    var cold = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .iife,
        .module_store = &store,
    });
    defer cold.deinit();
    const cold_result = try cold.bundle(std.testing.io);
    defer cold_result.deinit(std.testing.allocator);
    try std.testing.expect(!cold_result.hasErrors());

    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "entry.ts",
        \\import { enumValue, nestedName, namespaceValue } from './feature';
        \\import { Color as otherColor, _classDecorators as otherNamespace, marker } from './collision';
        \\console.log(enumValue, nestedName(), namespaceValue, otherColor, otherNamespace, marker + 0);
    );

    var cached = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .iife,
        .module_store = &store,
    });
    defer cached.deinit();
    const cached_result = try cached.bundle(std.testing.io);
    defer cached_result.deinit(std.testing.allocator);
    try std.testing.expect(!cached_result.hasErrors());
    try std.testing.expect(cached_result.reparsed_paths != null);
    var saw_entry = false;
    for (cached_result.reparsed_paths.?) |path| {
        if (std.mem.endsWith(u8, path, "feature.ts")) return error.FeatureModuleReparsed;
        if (std.mem.endsWith(u8, path, "collision.ts")) return error.CollisionModuleReparsed;
        if (std.mem.endsWith(u8, path, "entry.ts")) saw_entry = true;
    }
    try std.testing.expect(saw_entry);

    var fresh = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .iife,
    });
    defer fresh.deinit();
    const fresh_result = try fresh.bundle(std.testing.io);
    defer fresh_result.deinit(std.testing.allocator);
    try std.testing.expect(!fresh_result.hasErrors());

    try std.testing.expect(std.mem.indexOf(u8, cached_result.output, "Color$2[Color$2[\"Red\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, cached_result.output, "_classDecorators$1") != null);
    try std.testing.expectEqualStrings(fresh_result.output, cached_result.output);
}

// ============================================================
// RFC #1672 Phase B3 — first-build cache reuse
// ============================================================

test "IncrementalBundler: compiled_cache populates on FIRST build (B3)" {
    // B3: parseModule 이 Module.mtime 을 주입하게 되어 첫 build 부터 cache put.
    // 이전 (B2 단독): 첫 build 는 mtime=0 이라 cache 비활성.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    defer ib.deinit();

    // 첫 빌드 — 이제 mtime 이 주입되어 cache put 이 작동해야 함.
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }
    // 2개 모듈 (util + index) 모두 cache 에 저장됐어야.
    try std.testing.expect(ib.compiled_cache.entries.count() >= 2);
}

test "IncrementalBundler: first rebuild hits cache from first build (B3)" {
    // B3 효과 검증: util.ts 는 변경 안 함 → index.ts 수정 후 첫 rebuild 에서 cache hit.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    });
    defer ib.deinit();

    // 첫 빌드 (cache populate).
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }
    _ = ib.compiled_cache.takeStats(); // 카운터 리셋 — 첫 빌드의 miss 는 제외하고 rebuild 만 관측.

    // index.ts 만 수정, util.ts 는 그대로.
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x + 1);");

    const r = try rebuildPage(&ib, std.testing.io, null);
    switch (r) {
        .success => |s| freeChanged(s.changed_modules),
        else => return error.TestUnexpectedResult,
    }
    // util.ts 가 변경 안 됐으므로 cache hit 되어야 함.
    try std.testing.expect(ib.compiled_cache.hits >= 1);
}

test "BundleResult.reparsed_paths: cache-hit 모듈은 제외, cache-miss 만 포함" {
    // HMR `phantom updates` 필터의 source-of-truth. napi_entry 가 이 리스트로
    // cache-hit 모듈을 HMR payload 에서 제외하므로, 리스트가 정확해야 한다.
    //
    // 시나리오:
    //   build 1: 전체 파싱, reparsed_paths = null (non-incremental — module_store 미전달).
    //   build 2: util.ts 만 cache-miss (수정), index.ts 는 cache-hit.
    //            → reparsed_paths = [util.ts] 만 포함, index.ts 제외.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const util_path = try absPath(&tmp, "util.ts");
    defer std.testing.allocator.free(util_path);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    });
    defer ib.deinit();

    // build 1: 전체 파싱.
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }

    // build 2 (incremental store seed): 파일은 변경 없지만 store 가 채워지는 시점.
    // IncrementalBundler 는 첫 빌드에서는 store 미전달, 두 번째부터 전달.
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }

    // build 3: util.ts 만 수정 → cache-miss. index.ts cache-hit.
    try writeFile(tmp.dir, "util.ts", "export const x = 999;");

    // BundleResult 를 직접 생성해 reparsed_paths 검사. IncrementalBundler 는
    // 내부적으로 Bundler.bundle(std.testing.io) 을 호출하지만 결과를 노출하지 않으므로,
    // 같은 store 를 공유한 별도 Bundler 로 검증.
    var bundler = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .module_store = &ib.persistent_store,
    });
    defer bundler.deinit();

    var result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.reparsed_paths != null);
    const paths = result.reparsed_paths.?;
    // util.ts 는 포함, index.ts 는 제외.
    var saw_util = false;
    var saw_index = false;
    for (paths) |p| {
        if (std.mem.endsWith(u8, p, "util.ts")) saw_util = true;
        if (std.mem.endsWith(u8, p, "index.ts")) saw_index = true;
    }
    try std.testing.expect(saw_util);
    try std.testing.expect(!saw_index);
}

test "IncrementalBundler: changed_modules content stays valid after rebuild" {
    // 번개 HMR 경로에서 발견된 use-after-free 재현.
    // 기존에는 result.deinit 이 module_codes 의 id/code 를 freeAll 하는데,
    // actually_changed 가 동일 slice 를 포인터 복사로 가지고 있어 반환 후 dangling.
    // 수정: actually_changed 에 넣을 때 dupe 하여 caller 에게 ownership 이전.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    });
    defer ib.deinit();

    // 첫 빌드
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }

    // 여러 번 파일 수정 + rebuild + changed_modules 의 content 실제 읽기로 corruption 노출.
    const payloads = [_][]const u8{
        "export const x = 2;",
        "export const x = 3;",
        "export const x = 4;",
    };
    for (payloads) |payload| {
        try writeFile(tmp.dir, "util.ts", payload);
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| {
                defer freeChanged(s.changed_modules);
                for (s.changed_modules) |c| {
                    try std.testing.expect(c.id.len > 0);
                    try std.testing.expect(c.code.len > 0);
                    try std.testing.expect(std.mem.indexOf(u8, c.code, "function") != null);
                }
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

// ============================================================
// RFC #1672 Phase B2 — compiled output cache
// ============================================================

test "IncrementalBundler: compiled_cache populates on rebuild path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "export const hello = 'world';");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    defer ib.deinit();

    // 첫 빌드 — mtime 이 Module 에 주입되지 않는 경로 (first-build). cache 비활성.
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }

    // 두 번째 빌드 — rebuild 경로에서 mtime 주입 → cache miss + put.
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(ib.compiled_cache.entries.count() >= 1);

    // 세 번째 빌드 — 동일 mtime/옵션 → cache hit 경로. 엔트리 개수 유지.
    const count_after_2 = ib.compiled_cache.entries.count();
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqual(count_after_2, ib.compiled_cache.entries.count());
}

test "IncrementalBundler: compiled_cache invalidates on file change" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    });
    defer ib.deinit();

    // 첫 빌드 (first-build: cache skip) + 두 번째 빌드 (rebuild: cache put).
    for (0..2) |_| {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }
    const entries_before = ib.compiled_cache.entries.count();
    try std.testing.expect(entries_before >= 1);

    // util.ts 수정 → mtime 변경 → cache miss → 새 emit + put (기존 엔트리 교체).
    try writeFile(tmp.dir, "util.ts", "export const x = 42;");

    const result = try rebuildPage(&ib, std.testing.io, null);
    switch (result) {
        .success => |r| {
            defer freeChanged(r.changed_modules);
            try std.testing.expect(r.changed_modules.len > 0);
        },
        .build_error => return error.TestUnexpectedResult,
        .fatal => return error.TestUnexpectedResult,
    }
    // 모듈 수 변동 없으므로 엔트리 개수는 유지 (put 이 기존 entry 교체).
    try std.testing.expectEqual(entries_before, ib.compiled_cache.entries.count());
}

// ============================================================
// #3751 — watch mode arena monotonic growth 방지
// ============================================================

test "IncrementalBundler: ResolveCache resets after rebuild_reset_interval rebuilds (#3751)" {
    // 옵션 A: N rebuild 마다 resolve_cache deinit + 재생성.
    // path_pool arena 가 monotonic 으로 자라는 것을 막아 watch mode RSS bound.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "console.log('hi');");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    defer ib.deinit();

    // 테스트 가속 — 기본 100 대신 3 rebuild 마다 reset.
    ib.rebuild_reset_interval = 3;

    // 첫 빌드 (resolve_cache 생성).
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }
    // path_pool 의 *내용* fingerprint — entry path 를 intern 해 ptr 보관.
    // ib.resolve_cache.? 자체 주소는 optional 의 in-place storage 라 reset 후에도
    // 같은 주소를 갖는다 (review Angle A/D finding). 따라서 cache content 의 stable
    // 식별자 — intern 한 slice 가 가리키는 arena 안 주소 — 로 reset 여부를 검증.
    const interned_before = try ib.resolve_cache.?.path_pool.intern("/__test_fingerprint_3751");

    // 2-3 번째 rebuild: 같은 cache 재사용 → 같은 path intern 은 같은 slice 반환.
    var i: usize = 0;
    while (i < 2) : (i += 1) {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
        const interned_again = try ib.resolve_cache.?.path_pool.intern("/__test_fingerprint_3751");
        try std.testing.expectEqual(interned_before.ptr, interned_again.ptr);
    }

    // 4번째 rebuild = interval 도달 → reset 이 일어나야 함. resolve_cache 재생성으로
    // 내부 path_pool / cache_shards / dir_cache 모두 fresh. 다음 build 가 cold 지만
    // arena 무한 증가 차단.
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }
    // rebuild_count 가 reset 후 1 로 복귀했어야 함.
    try std.testing.expect(ib.rebuild_count < ib.rebuild_reset_interval);
    // 새 arena 에서 같은 path 를 intern → 이전 slice 와 *다른* ptr 이어야 함 (reset 입증).
    const interned_after_reset = try ib.resolve_cache.?.path_pool.intern("/__test_fingerprint_3751");
    try std.testing.expect(interned_before.ptr != interned_after_reset.ptr);
}

test "IncrementalBundler: reset() Control API 도 resolve_cache 같이 비움 (#3751)" {
    // Angle B + E finding: 사용자 수동 reset 이 path_pool 을 안 건드리면 RSS 회복 안 됨.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "console.log('hi');");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    defer ib.deinit();

    // 첫 빌드.
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(ib.resolve_cache != null);
    try std.testing.expect(ib.rebuild_count > 0);

    // 수동 reset — resolve_cache 와 rebuild_count 모두 정리되어야 함.
    ib.reset();
    try std.testing.expect(ib.resolve_cache == null);
    try std.testing.expectEqual(@as(usize, 0), ib.rebuild_count);
}

// ============================================================
// Sub-PR-B.2: enable_persistence opt-in path 정확성 가드
// RFC #3933 — default off (영향 0), opt-in 시 persistent_graph 보존 + 매 빌드
// reset/invalidate 호출로 정확성 유지. Sub-PR-B.3 가 selective invalidate.
// ============================================================

test "IncrementalBundler enable_persistence: 첫 빌드 + rebuild 정확성, persistent_graph 보존" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    });
    ib.enable_persistence = true;
    defer ib.deinit();

    // 첫 빌드 — persistent_graph init
    try std.testing.expect(ib.persistent_graph == null);
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(ib.persistent_graph != null);
    const mod_count_after_first = ib.persistent_graph.?.modules.count();
    try std.testing.expect(mod_count_after_first >= 2);

    // 두 번째 rebuild — graph 가 보존되지만 reset/invalidate 로 fresh state.
    // index.ts 수정 → 정확한 build 결과 검증.
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x + 1);");
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }
    // persistent_graph 는 같은 instance — modules slot 보존 (count 동일)
    try std.testing.expect(ib.persistent_graph != null);
    try std.testing.expectEqual(mod_count_after_first, ib.persistent_graph.?.modules.count());
}

test "IncrementalBundler enable_persistence=false: default off, persistent_graph null 유지" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    // enable_persistence default false
    defer ib.deinit();

    try std.testing.expectEqual(false, ib.enable_persistence);

    const r = try rebuildPage(&ib, std.testing.io, null);
    switch (r) {
        .success => |s| freeChanged(s.changed_modules),
        else => return error.TestUnexpectedResult,
    }
    // default off 면 persistent_graph 미사용
    try std.testing.expect(ib.persistent_graph == null);
}

// ============================================================
// perf/hmr-graph-topology-reuse Phase A — byte-identical 정확성 (corruption 방어 핵심)
//
// 보존(persistent_graph 재사용) 경로로 rebuild 한 *full 번들 출력* 이 같은 입력을 fresh full
// 로 빌드한 출력과 **바이트 동일** 한지 검증한다. 이것이 silent corruption 방어의 핵심.
// Bundler 를 직접 구동해(IncrementalBundler 는 rebuild 시 skip_bundle_output 이라 full output
// 미생성) external_graph + module_store 보존 경로의 full output 을 fresh 와 대조한다.
// ============================================================

const ModuleGraph_t = @import("../domain/graph/graph.zig").ModuleGraph;

/// 보존 경로 한 빌드 헬퍼: 같은 graph/store/resolve_cache 를 재사용해 full output 빌드.
/// changed 가 non-null 이면 그 set 을 changed_files 로 전달(web doBuild 와 동형). dev_mode
/// full output(skip_bundle_output=false)으로 비교 가능한 result.output 을 만든다.
fn preservedBuild(
    graph: *ModuleGraph_t,
    store: *module_store.PersistentModuleStore,
    rc: *@import("../domain/dependency/resolve_cache.zig").ResolveCache,
    entry: []const u8,
    is_first: bool,
    changed: ?*const std.StringHashMapUnmanaged(void),
) !BundleResult {
    var opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    if (!is_first) {
        opts.module_store = store;
        opts.changed_files = changed;
    }
    var b = Bundler.initWithGraph(std.testing.allocator, opts, rc, graph);
    defer b.deinit();
    return try b.bundle(std.testing.io);
}

test "Phase A byte-identical: 보존 rebuild 출력 == fresh full (body-only edit)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    // 보존 graph + store + resolve_cache 세팅 (web doBuild 와 동형).
    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    // build 1 (first): 보존 graph init 채움.
    {
        var r1 = try preservedBuild(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    // build 2 (warm seed, 변경 없음 — store/graph 워밍).
    {
        var r2 = try preservedBuild(&graph, &store, &rc, entry, false, null);
        defer r2.deinit(std.testing.allocator);
        try std.testing.expect(!r2.hasErrors());
    }

    // index.ts body-only edit (import 위상 불변).
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x + 1);");

    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    // build 3 (보존 경로 rebuild) — full output.
    var preserved = try preservedBuild(&graph, &store, &rc, entry, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    // fresh full (store/graph 없음, 수정된 파일 읽음).
    var fresh = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer fresh.deinit();
    var fresh_result = try fresh.bundle(std.testing.io);
    defer fresh_result.deinit(std.testing.allocator);
    try std.testing.expect(!fresh_result.hasErrors());

    // 핵심: 보존 rebuild 출력 == fresh full 출력 (byte-identical).
    try std.testing.expect(preserved.output.len > 0);
    try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
}

test "Phase A byte-identical: A→B→A 반복 후에도 fresh full 과 동일" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x, 'A');");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuild(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }

    const variants = [_][]const u8{
        "import { x } from './util';\nconsole.log(x, 'B');",
        "import { x } from './util';\nconsole.log(x, 'A');",
        "import { x } from './util';\nconsole.log(x, 'B');",
        "import { x } from './util';\nconsole.log(x, 'A');",
    };
    for (variants) |src| {
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        try writeFile(tmp.dir, "index.ts", src);
        var touched: std.StringHashMapUnmanaged(void) = .empty;
        defer touched.deinit(std.testing.allocator);
        try touched.put(std.testing.allocator, entry, {});

        var preserved = try preservedBuild(&graph, &store, &rc, entry, false, &touched);
        defer preserved.deinit(std.testing.allocator);
        try std.testing.expect(!preserved.hasErrors());

        var fresh = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
        defer fresh.deinit();
        var fresh_result = try fresh.bundle(std.testing.io);
        defer fresh_result.deinit(std.testing.allocator);
        try std.testing.expect(!fresh_result.hasErrors());

        try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
    }
}

test "Phase A byte-identical: 모듈 추가(import 신규) 후에도 보존 graph 가 fresh 와 동일" {
    // 위상 변화(모듈 추가): 보존 graph 가 prepareForPreservedRebuild 로 매 빌드 fresh
    // discovery 라 추가/삭제도 정확. orphan slot 누수 없이 byte-identical 이어야 한다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "extra.ts", "export const y = 2;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuild(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const mod_count_before = graph.modules.count();

    // 새 import 추가 → extra.ts 가 그래프에 등장(모듈 추가, 위상 변화).
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\import { x } from './util';
        \\import { y } from './extra';
        \\console.log(x, y);
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuild(&graph, &store, &rc, entry, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer fresh.deinit();
    var fresh_result = try fresh.bundle(std.testing.io);
    defer fresh_result.deinit(std.testing.allocator);
    try std.testing.expect(!fresh_result.hasErrors());

    // 모듈 추가가 반영(보존 graph 가 fresh discovery)되고, 출력이 byte-identical.
    try std.testing.expect(graph.modules.count() > mod_count_before);
    try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
}

test "Phase A byte-identical: 모듈 제거(import 삭제) 후에도 보존 graph 가 fresh 와 동일 (orphan 누수 0)" {
    // 위상 변화(모듈 제거): 제거된 모듈이 보존 graph 의 orphan slot 으로 남아 emit 에 새는
    // corruption 을 차단하는지 검증. prepareForPreservedRebuild 의 modules 전량 clear 가
    // 핵심 — fresh 와 byte-identical 이면 제거 모듈이 새지 않음을 증명.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "extra.ts", "export const y = 2;");
    try writeFile(tmp.dir, "index.ts",
        \\import { x } from './util';
        \\import { y } from './extra';
        \\console.log(x, y);
    );

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuild(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }

    // extra.ts import 제거 → extra.ts 가 그래프에서 빠져야 함(위상 변화: 제거).
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuild(&graph, &store, &rc, entry, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer fresh.deinit();
    var fresh_result = try fresh.bundle(std.testing.io);
    defer fresh_result.deinit(std.testing.allocator);
    try std.testing.expect(!fresh_result.hasErrors());

    // 핵심: 제거된 extra.ts 의 export(`const y = 2`) 가 보존 출력에 *없어야* 한다 + byte-identical.
    try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
}

test "Phase A F1: prepareForPreservedRebuild 가 pkg_info_cache 를 비운다 (dangling key 차단, deterministic)" {
    // F1 의 **결정적** 회귀 가드. byte-identical 통합 테스트는 path_arena retain_capacity
    // 가 stale 키 영역을 동일 패키지 경로로 덮어써 값이 우연히 일치할 수 있어(silent)
    // divergence 가 비결정적이다. 여기선 불변식을 직접 검증한다:
    //   pkg_info_cache 키 = module_path(path_arena 소유)의 substring(dupe 없음).
    //   prepareForPreservedRebuild 가 path_arena 를 recycle 하기 *전에* 이 캐시를 비우지
    //   않으면 모든 키가 dangling → 이후 lookupPkgInfo(get) 가 회수된 arena 를 읽는다.
    // 따라서 "prepareForPreservedRebuild 후 pkg_info_cache.count()==0" 이 fix 의 핵심 계약.
    // fix 없으면(=clear 누락) count 가 그대로라 이 테스트가 실패한다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "node_modules/pure-pkg/package.json",
        \\{"name":"pure-pkg","sideEffects":false}
    );
    try writeFile(tmp.dir, "node_modules/pure-pkg/index.js",
        \\export const used = 1;
    );
    try writeFile(tmp.dir, "index.ts",
        \\import { used } from 'pure-pkg';
        \\console.log(used);
    );

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    // 패키지 의존 모듈을 discovery → applySideEffectsFromPackageJson 가 lookupPkgInfo 로
    // pkg_info_cache 를 채운다 (키 = pure-pkg 디렉토리 경로 = path_arena 소유 substring).
    try graph.build(std.testing.io, &.{entry});
    try std.testing.expect(graph.pkg_info_cache.count() > 0); // 전제: 캐시가 실제로 찬다.

    // 핵심: 보존 rebuild 준비가 path_arena 를 recycle 하므로 그 전에 캐시를 비워야 한다.
    graph.prepareForPreservedRebuild();

    // F1 fix 검증 — 비우지 않으면(=clear 누락) 키가 dangling 인 채 entry 가 남는다.
    try std.testing.expectEqual(@as(usize, 0), graph.pkg_info_cache.count());
}

test "Phase A byte-identical: node_modules sideEffects=false 패키지 의존 시 보존 rebuild == fresh (F1 pkg_info_cache dangling key)" {
    // F1 통합 가드(보완). 기존 Phase A 테스트는 전부 상대경로(./util)뿐이라 pkg_info_cache 가
    // 빈 채로 유지돼 F1 을 비켜간다. 여기선 node_modules 패키지(package.json
    // "sideEffects":false)를 import 해 pkg_info_cache 가 채워지게 한다.
    //
    // pkg_info_cache 키는 module_path(= path_arena 소유)의 substring(dupe 없음). 보존
    // rebuild 의 prepareForPreservedRebuild 가 path_arena 를 recycle 하면 그 키가 dangling
    // → fix 전엔 다음 빌드 lookupPkgInfo(get) 가 stale side_effects 를 반환할 수 있어
    // tree-shaking/ESM 판정이 fresh 와 어긋난다(silent corruption). fix(=reset 전 cache
    // 무효화) 후엔 fresh 와 byte-identical.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // sideEffects:false 패키지: used + unused export 를 둬서 side-effects 판정이 stale 이면
    // tree-shaking 결과(미사용 export/모듈 제거)가 fresh 와 갈리도록.
    try writeFile(tmp.dir, "node_modules/pure-pkg/package.json",
        \\{"name":"pure-pkg","sideEffects":false}
    );
    try writeFile(tmp.dir, "node_modules/pure-pkg/index.js",
        \\export const used = 1;
        \\export const unused = 2;
    );
    try writeFile(tmp.dir, "index.ts",
        \\import { used } from 'pure-pkg';
        \\console.log(used);
    );

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    // build 1 (first): 보존 graph + pkg_info_cache 채움.
    {
        var r1 = try preservedBuild(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    // build 2 (warm seed). 이 빌드 직전 prepareForPreservedRebuild 가 path_arena 를 recycle
    // → fix 전이면 pkg_info_cache 키가 dangling 된 상태로 재진입.
    {
        var r2 = try preservedBuild(&graph, &store, &rc, entry, false, null);
        defer r2.deinit(std.testing.allocator);
        try std.testing.expect(!r2.hasErrors());
    }

    // index.ts body-only edit (패키지 import 위상 불변 — pure-pkg 는 cache-hit/재resolve).
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\import { used } from 'pure-pkg';
        \\console.log(used + 1);
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    // build 3 (보존 경로 rebuild): pkg_info_cache 가 fix 로 무효화돼 fresh re-parse →
    // 올바른 sideEffects=false 판정 재획득.
    var preserved = try preservedBuild(&graph, &store, &rc, entry, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    // fresh full (graph/store 없음 — pkg.json 매번 fresh parse).
    var fresh = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer fresh.deinit();
    var fresh_result = try fresh.bundle(std.testing.io);
    defer fresh_result.deinit(std.testing.allocator);
    try std.testing.expect(!fresh_result.hasErrors());

    // 핵심: 보존 rebuild 출력 == fresh full (side_effects 판정이 stale 되지 않음).
    try std.testing.expect(preserved.output.len > 0);
    try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
}

test "Phase A: 보존 graph 반복 rebuild leak 0 (GPA) — IncrementalBundler enable_persistence" {
    // testing.allocator(GPA) 가 deinit 시 leak 검출. 보존 graph 를 여러 번 rebuild 해도
    // path_arena retain_capacity + 모듈 전량 deinit 이 정확해 leak 0 이어야 한다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    });
    ib.enable_persistence = true;
    defer ib.deinit();

    // 첫 빌드 + 여러 body-only rebuild.
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }
    const payloads = [_][]const u8{
        "import { x } from './util';\nconsole.log(x, 1);",
        "import { x } from './util';\nconsole.log(x, 2);",
        "import { x } from './util';\nconsole.log(x, 3);",
        "import { x } from './util';\nconsole.log(x, 4);",
    };
    for (payloads) |src| {
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(20), .awake) catch {};
        try writeFile(tmp.dir, "index.ts", src);
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }
    // 보존 graph 가 살아있고 leak 없이 deinit 가능(아래 defer ib.deinit + GPA 검출).
    try std.testing.expect(ib.persistent_graph != null);
}

test "Phase A: enable_persistence + resolve_cache reset(interval) 교차 안전 (#3751 정합)" {
    // 보존 graph 의 resolve_cache 포인터는 &self.resolve_cache.? (stable address). interval
    // reset 으로 resolve_cache 가 deinit+재생성돼도 그 빌드 직전 prepareForPreservedRebuild 가
    // 모듈을 전량 비워 stale interned ref 가 남지 않는다. UAF/double-free/leak 없이 진행.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    });
    ib.enable_persistence = true;
    ib.rebuild_reset_interval = 2; // 빠른 reset 유도.
    defer ib.deinit();

    var i: usize = 0;
    while (i < 6) : (i += 1) {
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(20), .awake) catch {};
        const src = try std.fmt.allocPrint(std.testing.allocator, "import {{ x }} from './util';\nconsole.log(x, {d});", .{i});
        defer std.testing.allocator.free(src);
        try writeFile(tmp.dir, "index.ts", src);
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| freeChanged(s.changed_modules),
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(ib.persistent_graph != null);
}

// ============================================================
// perf/hmr-graph-topology-reuse Phase B — edge-reuse short-circuit byte-identical
//
// 보존(preserve_topology=true) 경로로 rebuild 한 full 번들 출력이 fresh full 과 **바이트 동일**
// 한지 검증한다. Phase A 와 달리 graph 를 전량 clear 하지 않고 변경 모듈만 선택 재파싱(edge-reuse)
// → exec_index/edge/resolved_deps 보존이 byte-identical 을 깨지 않는지가 핵심.
// topology_preserved_hits / topology_fallback_count 로 "실제 보존 경로를 탔는지(전량 fallback 이
// 아닌지)" 도 단언한다.
// ============================================================

/// 보존 경로(preserve_topology=true) 한 빌드 헬퍼. preservedBuild 와 동형이되 preserve_topology
/// 를 켜 buildIncrementalPreserved(edge-reuse) 로 진입시킨다.
fn preservedBuildTopo(
    graph: *ModuleGraph_t,
    store: *module_store.PersistentModuleStore,
    rc: *@import("../domain/dependency/resolve_cache.zig").ResolveCache,
    entry: []const u8,
    is_first: bool,
    changed: ?*const std.StringHashMapUnmanaged(void),
) !BundleResult {
    var opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = true,
    });
    if (!is_first) {
        opts.module_store = store;
        opts.changed_files = changed;
        opts.preserve_topology = true;
    }
    var b = Bundler.initWithGraph(std.testing.allocator, opts, rc, graph);
    defer b.deinit();
    return try b.bundle(std.testing.io);
}

fn freshFull(entry: []const u8) !BundleResult {
    var fresh = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer fresh.deinit();
    return try fresh.bundle(std.testing.io);
}

test "Phase B byte-identical: edge-reuse short-circuit 출력 == fresh full (다중 dep + re-export + 동적 import)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 그래프: index → barrel(re-export) → {a, b}; index → c(동적 import); 변경은 index body-only.
    try writeFile(tmp.dir, "a.ts", "export const a = 1;");
    try writeFile(tmp.dir, "b.ts", "export const b = 2;");
    try writeFile(tmp.dir, "barrel.ts", "export { a } from './a';\nexport { b } from './b';");
    try writeFile(tmp.dir, "c.ts", "export const c = 3;");
    try writeFile(tmp.dir, "index.ts",
        \\import { a, b } from './barrel';
        \\console.log(a, b);
        \\export async function load() { return import('./c'); }
    );

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopo(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const mod_count_after_first = graph.modules.count();
    const hits_before = graph.topology_preserved_hits;
    const fb_before = graph.topology_fallback_count;

    // index.ts body-only edit (import/동적 import 위상 불변).
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\import { a, b } from './barrel';
        \\console.log(a, b, 'edited');
        \\export async function load() { return import('./c'); }
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildTopo(&graph, &store, &rc, entry, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh_result = try freshFull(entry);
    defer fresh_result.deinit(std.testing.allocator);
    try std.testing.expect(!fresh_result.hasErrors());

    // 핵심 1: 보존(edge-reuse) 경로를 실제로 탔다(전량 fallback 아님) — preserved hit++ , fallback 불변.
    try std.testing.expectEqual(hits_before + 1, graph.topology_preserved_hits);
    try std.testing.expectEqual(fb_before, graph.topology_fallback_count);
    // 핵심 2: 모듈 슬롯 보존(count 동일) + byte-identical.
    try std.testing.expectEqual(mod_count_after_first, graph.modules.count());
    try std.testing.expect(preserved.output.len > 0);
    try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
}

test "Phase B byte-identical: A→B→A 반복 body-only edit 후에도 fresh full 과 동일(보존 경로)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "other.ts", "export const y = 9;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nimport { y } from './other';\nconsole.log(x, y, 'A');");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopo(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }

    const variants = [_][]const u8{
        "import { x } from './util';\nimport { y } from './other';\nconsole.log(x, y, 'B');",
        "import { x } from './util';\nimport { y } from './other';\nconsole.log(x, y, 'A');",
        "import { x } from './util';\nimport { y } from './other';\nconsole.log(x, y, 'B');",
    };
    var hits: usize = 0;
    for (variants) |src| {
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        try writeFile(tmp.dir, "index.ts", src);
        var touched: std.StringHashMapUnmanaged(void) = .empty;
        defer touched.deinit(std.testing.allocator);
        try touched.put(std.testing.allocator, entry, {});

        const hits_before = graph.topology_preserved_hits;
        var preserved = try preservedBuildTopo(&graph, &store, &rc, entry, false, &touched);
        defer preserved.deinit(std.testing.allocator);
        try std.testing.expect(!preserved.hasErrors());
        if (graph.topology_preserved_hits > hits_before) hits += 1;

        var fresh_result = try freshFull(entry);
        defer fresh_result.deinit(std.testing.allocator);
        try std.testing.expect(!fresh_result.hasErrors());
        try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
    }
    // 세 rebuild 모두 보존 경로(edge-reuse) hit.
    try std.testing.expectEqual(@as(usize, 3), hits);
}

test "Phase B: 모듈 추가(import 신규) → 위상 변화 → full fallback + byte-identical" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "extra.ts", "export const y = 2;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopo(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const fb_before = graph.topology_fallback_count;

    // 신규 import → extra.ts 모듈 추가(위상 변화) → fallback.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\import { x } from './util';
        \\import { y } from './extra';
        \\console.log(x, y);
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildTopo(&graph, &store, &rc, entry, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh_result = try freshFull(entry);
    defer fresh_result.deinit(std.testing.allocator);
    try std.testing.expect(!fresh_result.hasErrors());

    // fallback 발생(위상 변화) + 모듈 추가 반영 + byte-identical.
    try std.testing.expectEqual(fb_before + 1, graph.topology_fallback_count);
    try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
}

test "Phase B: 모듈 제거(import 삭제) → fallback + orphan prune(제거 export 누수 0) + byte-identical" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "extra.ts", "export const REMOVED_MARKER_y = 222;");
    try writeFile(tmp.dir, "index.ts",
        \\import { x } from './util';
        \\import { REMOVED_MARKER_y } from './extra';
        \\console.log(x, REMOVED_MARKER_y);
    );

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopo(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const fb_before = graph.topology_fallback_count;

    // extra.ts import 제거(위상 변화: 모듈 제거) → fallback + orphan prune.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildTopo(&graph, &store, &rc, entry, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh_result = try freshFull(entry);
    defer fresh_result.deinit(std.testing.allocator);
    try std.testing.expect(!fresh_result.hasErrors());

    // fallback + byte-identical + 제거된 모듈의 export 가 출력에 없어야 한다(orphan 누수 0).
    try std.testing.expectEqual(fb_before + 1, graph.topology_fallback_count);
    try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
    try std.testing.expect(std.mem.indexOf(u8, preserved.output, "REMOVED_MARKER_y") == null);
}

// resolve-target-diff 가드는 build_flow.zig 의 결정적 단위 테스트
// ("topology: 같은 specifier 가 다른 파일로 resolve → resolve-diff(full)") 에서 격리 검증한다.
// 통합 레벨에서 같은 시나리오를 만들려면 *persistent resolve_cache* 의 sibling-file 무효화까지
// 얽혀(plan §30 transitive resolve 잔존 위험) 비결정적이라 단위 테스트로 고정한다.

test "Phase B: 동적 import 추가(위상 변화) → fallback + byte-identical" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "lazy.ts", "export const z = 7;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopo(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const fb_before = graph.topology_fallback_count;

    // 동적 import 추가 → import record 추가(위상 변화) → fallback.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\import { x } from './util';
        \\console.log(x);
        \\export async function load() { return import('./lazy'); }
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildTopo(&graph, &store, &rc, entry, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh_result = try freshFull(entry);
    defer fresh_result.deinit(std.testing.allocator);
    try std.testing.expect(!fresh_result.hasErrors());

    try std.testing.expectEqual(fb_before + 1, graph.topology_fallback_count);
    try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
}

test "Phase B: dep(비변경 모듈) 만 수정해도 보존 경로 + byte-identical (importers 보존)" {
    // 변경 모듈이 entry 가 아니라 leaf dep 인 경우. importers 보존이 정확해야 byte-identical.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const util_path = try absPath(&tmp, "util.ts");
    defer std.testing.allocator.free(util_path);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopo(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const hits_before = graph.topology_preserved_hits;
    const fb_before = graph.topology_fallback_count;

    // util.ts body-only edit (leaf dep) — index.ts 는 그대로.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "util.ts", "export const x = 42;");
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, util_path, {});

    var preserved = try preservedBuildTopo(&graph, &store, &rc, entry, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh_result = try freshFull(entry);
    defer fresh_result.deinit(std.testing.allocator);
    try std.testing.expect(!fresh_result.hasErrors());

    try std.testing.expectEqual(hits_before + 1, graph.topology_preserved_hits);
    try std.testing.expectEqual(fb_before, graph.topology_fallback_count);
    try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
    // 변경값 반영 확인.
    try std.testing.expect(std.mem.indexOf(u8, preserved.output, "42") != null);
}

test "Phase B: 보존 경로 반복 rebuild GPA leak 0 (transferModulesToStore 비활성 — parse_arena 단독 owner)" {
    // 보존 모드에선 store 로 양도하지 않고 graph 가 parse_arena 를 단독 소유. 여러 번 rebuild
    // 후 graph.deinit + store.deinit 가 double-free/leak 없이 끝나야 한다(GPA 검출).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "export const a = 1;");
    try writeFile(tmp.dir, "b.ts", "export const b = 2;");
    try writeFile(tmp.dir, "index.ts", "import { a } from './a';\nimport { b } from './b';\nconsole.log(a, b);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopo(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    // store 는 보존 모드에서 비어있어야 한다(transferModulesToStore 비활성).
    try std.testing.expectEqual(@as(usize, 0), store.modules.count());

    var i: usize = 0;
    while (i < 5) : (i += 1) {
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(20), .awake) catch {};
        const src = try std.fmt.allocPrint(std.testing.allocator, "import {{ a }} from './a';\nimport {{ b }} from './b';\nconsole.log(a, b, {d});", .{i});
        defer std.testing.allocator.free(src);
        try writeFile(tmp.dir, "index.ts", src);
        var touched: std.StringHashMapUnmanaged(void) = .empty;
        defer touched.deinit(std.testing.allocator);
        try touched.put(std.testing.allocator, entry, {});

        var preserved = try preservedBuildTopo(&graph, &store, &rc, entry, false, &touched);
        defer preserved.deinit(std.testing.allocator);
        try std.testing.expect(!preserved.hasErrors());
    }
    // 보존 경로를 여러 번 탔고(전량 fallback 아님), store 는 끝까지 비어있다.
    try std.testing.expect(graph.topology_preserved_hits >= 1);
    try std.testing.expectEqual(@as(usize, 0), store.modules.count());
}

test "Phase B: 공유 dep 의 여러 importer — dep body edit 시 importers 순서 보존(byte-identical)" {
    // shared.ts 를 a/b/c 셋이 import → shared.importers 에 [a,b,c] 순. shared body edit 시
    // 보존 경로가 a/b/c 의 edge 를 건드리지 않아 importers 순서가 fresh 와 동일해야 한다
    // (unlink/relink 했다면 shared 가 importers 끝으로 밀려 출력이 달라질 위험을 격리 검증).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "shared.ts", "export const s = 100;");
    try writeFile(tmp.dir, "a.ts", "import { s } from './shared';\nexport const a = s + 1;");
    try writeFile(tmp.dir, "b.ts", "import { s } from './shared';\nexport const b = s + 2;");
    try writeFile(tmp.dir, "c.ts", "import { s } from './shared';\nexport const c = s + 3;");
    try writeFile(tmp.dir, "index.ts",
        \\import { a } from './a';
        \\import { b } from './b';
        \\import { c } from './c';
        \\console.log(a, b, c);
    );

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const shared_path = try absPath(&tmp, "shared.ts");
    defer std.testing.allocator.free(shared_path);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopo(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const hits_before = graph.topology_preserved_hits;
    const fb_before = graph.topology_fallback_count;

    // shared.ts body-only edit (위상 불변 — 셋이 여전히 import).
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "shared.ts", "export const s = 999;");
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, shared_path, {});

    var preserved = try preservedBuildTopo(&graph, &store, &rc, entry, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh_result = try freshFull(entry);
    defer fresh_result.deinit(std.testing.allocator);
    try std.testing.expect(!fresh_result.hasErrors());

    // 보존 경로 hit(전량 fallback 아님) + importers 순서 보존 → byte-identical + 변경값 반영.
    try std.testing.expectEqual(hits_before + 1, graph.topology_preserved_hits);
    try std.testing.expectEqual(fb_before, graph.topology_fallback_count);
    try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
    try std.testing.expect(std.mem.indexOf(u8, preserved.output, "999") != null);
}

test "Phase B: fallback 도 store cache-hit 으로 증분(전량 reparse 아님) + byte-identical" {
    // 모듈 추가(위상 변화) → fallback. fast-fallback(graph→store 핸드오프)으로 변경 안 된
    // 모듈은 store cache-hit 이라 reparse 가 적어야 한다. 정확성(byte-identical)은 필수.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "x.ts", "export const x = 1;");
    try writeFile(tmp.dir, "y.ts", "export const y = 2;");
    try writeFile(tmp.dir, "extra.ts", "export const EXTRA_ADDED_MARKER = 31337;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './x';\nimport { y } from './y';\nconsole.log(x, y);");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopo(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const fb_before = graph.topology_fallback_count;

    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\import { x } from './x';
        \\import { y } from './y';
        \\import { EXTRA_ADDED_MARKER } from './extra';
        \\console.log(x, y, EXTRA_ADDED_MARKER);
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildTopo(&graph, &store, &rc, entry, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh_result = try freshFull(entry);
    defer fresh_result.deinit(std.testing.allocator);
    try std.testing.expect(!fresh_result.hasErrors());

    // fallback 발생 + byte-identical + 추가 모듈 반영(31337 값이 출력에 등장).
    try std.testing.expectEqual(fb_before + 1, graph.topology_fallback_count);
    try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
    try std.testing.expect(std.mem.indexOf(u8, preserved.output, "31337") != null);
}

// ── /code-review max 회귀 가드 (Phase B HIGH 2건) ────────────────────────────

test "Phase B byte-identical: dep 의 top-level await 제거 → importer TLA demote (set-only stale 방지)" {
    // B-F1: propagateTopLevelAwait 는 importer 에 set-only 전파(demote 없음)다. 보존 경로는
    // unchanged importer 를 reparse 하지 않으므로, dep 가 await 를 제거하면 importer 의 stale
    // uses_top_level_await=true 가 남아 emit 이 fresh(sync)와 달리 async wrapper 를 박는다.
    // self_uses_top_level_await base reset 이 이를 demote 하는지 byte-identical 로 가드.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "dep.ts", "export const x = await Promise.resolve(1);");
    try writeFile(tmp.dir, "index.ts",
        \\import { x } from './dep';
        \\console.log(x);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopo(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const hits_before = graph.topology_preserved_hits;

    // dep.ts body-only edit: top-level await 제거 (import 위상 불변 → 보존 경로).
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "dep.ts", "export const x = 1;");
    const dep_abs = try absPath(&tmp, "dep.ts");
    defer std.testing.allocator.free(dep_abs);
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, dep_abs, {});

    var preserved = try preservedBuildTopo(&graph, &store, &rc, entry, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh_result = try freshFull(entry);
    defer fresh_result.deinit(std.testing.allocator);
    try std.testing.expect(!fresh_result.hasErrors());

    // 보존 경로를 탔고(전량 fallback 아님), importer TLA 가 fresh 처럼 demote 되어 byte-identical.
    try std.testing.expectEqual(hits_before + 1, graph.topology_preserved_hits);
    try std.testing.expectEqualStrings(fresh_result.output, preserved.output);
}

test "Phase B: 보존 경로가 requested_exports 를 reset — parse_arena dangling slice 누적/UAF 방지" {
    // A-F1: requested_exports[dep].names 는 importer 의 parse_arena slice 를 dupe 없이 borrow
    // 한다. 변경 모듈(index) reparse 가 그 arena 를 free 하는데 reset 안 하면 names 가 dangling
    // 되어 재resolve 의 contains(std.mem.eql)가 UAF read + (freed page mismatch 시) 매 rebuild
    // append 누적한다. resetPerBuildStateForPreserved 의 전량 deinit 으로 names.len 이 항상 1
    // (index 가 요청하는 'a' 하나)로 유지됨을 가드.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "dep.ts", "export const a = 1;\nexport const b = 2;");
    try writeFile(tmp.dir, "index.ts",
        \\import { a } from './dep';
        \\console.log(a);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const dep_abs = try absPath(&tmp, "dep.ts");
    defer std.testing.allocator.free(dep_abs);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopo(&graph, &store, &rc, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const dep_idx = graph.path_to_module.get(dep_abs) orelse return error.DepNotFound;
    const dep_key: u32 = @backingInt(dep_idx);

    var round: usize = 0;
    while (round < 3) : (round += 1) {
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        // index body-only edit (named import 'a' 유지) → 보존 경로 재진입.
        var buf: [128]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf,
            \\import {{ a }} from './dep';
            \\console.log(a, {d});
        , .{round});
        try writeFile(tmp.dir, "index.ts", src);
        var touched: std.StringHashMapUnmanaged(void) = .empty;
        defer touched.deinit(std.testing.allocator);
        try touched.put(std.testing.allocator, entry, {});
        var r = try preservedBuildTopo(&graph, &store, &rc, entry, false, &touched);
        defer r.deinit(std.testing.allocator);
        try std.testing.expect(!r.hasErrors());

        // reset 이 매 빌드 names 를 비우고 변경 모듈 재resolve 가 'a' 하나만 재등록 → len 1 유지.
        // (reset 누락 시 dangling slice 가 0xaa fill 로 eql=false 되어 append 누적 → len 증가.)
        if (graph.requested_exports.get(dep_key)) |req| {
            try std.testing.expectEqual(@as(usize, 1), req.names().len);
            try std.testing.expectEqualStrings("a", req.names()[0]);
        }
    }
}

// ── PR-1 RN asset metadata 위상 보존 (게이트 H 완화) ──────────────────────────

const RnAssetMetadata_t = @import("../domain/graph/assets.zig").RnAssetMetadata;

fn preservedBuildTopoRN(
    graph: *ModuleGraph_t,
    store: *module_store.PersistentModuleStore,
    rc: *@import("../domain/dependency/resolve_cache.zig").ResolveCache,
    entry: []const u8,
    project_root: []const u8,
    is_first: bool,
    changed: ?*const std.StringHashMapUnmanaged(void),
) !BundleResult {
    _ = project_root;
    var opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .platform = .react_native,
        .asset_registry = "./AssetRegistry.js",
        .loader_overrides = &.{.{ .ext = ".png", .loader = .file }},
    });
    if (!is_first) {
        opts.module_store = store;
        opts.changed_files = changed;
        opts.preserve_topology = true;
    }
    var b = Bundler.initWithGraph(std.testing.allocator, opts, rc, graph);
    defer b.deinit();
    return try b.bundle(std.testing.io);
}

fn freshFullRN(entry: []const u8, project_root: []const u8) !BundleResult {
    _ = project_root;
    var fresh = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .platform = .react_native,
        .asset_registry = "./AssetRegistry.js",
        .loader_overrides = &.{.{ .ext = ".png", .loader = .file }},
    });
    defer fresh.deinit();
    return try fresh.bundle(std.testing.io);
}

fn expectRnMetaEqual(a: ?[]const RnAssetMetadata_t, b: ?[]const RnAssetMetadata_t) !void {
    const xa: []const RnAssetMetadata_t = a orelse &.{};
    const xb: []const RnAssetMetadata_t = b orelse &.{};
    try std.testing.expectEqual(xa.len, xb.len);
    for (xa, xb) |ma, mb| {
        try std.testing.expectEqualStrings(ma.http_server_location, mb.http_server_location);
        try std.testing.expectEqualStrings(ma.file_system_location, mb.file_system_location);
        try std.testing.expectEqualStrings(ma.name, mb.name);
        try std.testing.expectEqualStrings(ma.type_name, mb.type_name);
        try std.testing.expectEqualSlices(f64, ma.scales, mb.scales);
    }
}

test "PR-1 RN: asset 보존 — body-only edit 후 output + rn_asset_metadata == fresh full (게이트 H 완화)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 최소 PNG signature — extractDimensions 는 IHDR 없어 0×0 이지만 metadata(name/type/scales)는 생성.
    try writeFile(tmp.dir, "registry.js",
        \\exports.registerAsset = function registerAsset(asset) { return asset; };
    );
    try writeFile(tmp.dir, "AssetRegistry.js",
        \\export { registerAsset } from './registry.js';
    );
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "logo.png", .data = &.{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A } });
    try writeFile(tmp.dir, "index.ts",
        \\const logo = require('./logo.png');
        \\console.log(logo);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const root = std.fs.path.dirname(entry).?;

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .platform = .react_native, .asset_registry = "./AssetRegistry.js", .loader_overrides = &.{.{ .ext = ".png", .loader = .file }} });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopoRN(&graph, &store, &rc, entry, root, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
        // asset metadata 가 실제로 수집됐는지(게이트 전제 충족).
        try std.testing.expect(r1.rn_asset_metadata != null and r1.rn_asset_metadata.?.len == 1);
    }
    const hits_before = graph.topology_preserved_hits;
    const fb_before = graph.topology_fallback_count;

    // index.ts body-only edit (asset import 위상 불변 → 보존 경로).
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\const logo = require('./logo.png');
        \\console.log(logo, 'edited');
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildTopoRN(&graph, &store, &rc, entry, root, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh = try freshFullRN(entry, root);
    defer fresh.deinit(std.testing.allocator);
    try std.testing.expect(!fresh.hasErrors());

    // 게이트 H 완화: asset metadata 가 있어도 보존 경로 진입(hit++), 전량 fallback 아님.
    try std.testing.expectEqual(hits_before + 1, graph.topology_preserved_hits);
    try std.testing.expectEqual(fb_before, graph.topology_fallback_count);
    // 엄격 byte-identical: 번들 바이트 + rn_asset_metadata 배열(순서/필드/scales).
    try std.testing.expectEqualStrings(fresh.output, preserved.output);
    try expectRnMetaEqual(preserved.rn_asset_metadata, fresh.rn_asset_metadata);
}

test "PR-1 RN: asset import 제거 → 위상 변화 → fallback + rn_asset_metadata == fresh full" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "registry.js",
        \\exports.registerAsset = function registerAsset(asset) { return asset; };
    );
    try writeFile(tmp.dir, "AssetRegistry.js",
        \\export { registerAsset } from './registry.js';
    );
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "logo.png", .data = &.{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A } });
    try writeFile(tmp.dir, "index.ts",
        \\const logo = require('./logo.png');
        \\console.log(logo);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const root = std.fs.path.dirname(entry).?;

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .platform = .react_native, .asset_registry = "./AssetRegistry.js", .loader_overrides = &.{.{ .ext = ".png", .loader = .file }} });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopoRN(&graph, &store, &rc, entry, root, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const fb_before = graph.topology_fallback_count;

    // asset import 제거 → import_records 변화 → topologyMatches=false → fallback.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\console.log('no asset');
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildTopoRN(&graph, &store, &rc, entry, root, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh = try freshFullRN(entry, root);
    defer fresh.deinit(std.testing.allocator);
    try std.testing.expect(!fresh.hasErrors());

    try std.testing.expectEqual(fb_before + 1, graph.topology_fallback_count);
    try std.testing.expectEqualStrings(fresh.output, preserved.output);
    // logo 제거 → metadata 0 양쪽.
    try expectRnMetaEqual(preserved.rn_asset_metadata, fresh.rn_asset_metadata);
}

test "PR-1 RN: A→B→A 반복 body-only edit → 매 회 output+metadata == fresh full + leak 0" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "registry.js",
        \\exports.registerAsset = function registerAsset(asset) { return asset; };
    );
    try writeFile(tmp.dir, "AssetRegistry.js",
        \\export { registerAsset } from './registry.js';
    );
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "logo.png", .data = &.{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A } });
    try writeFile(tmp.dir, "index.ts",
        \\const logo = require('./logo.png');
        \\console.log(logo, 0);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const root = std.fs.path.dirname(entry).?;

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .platform = .react_native, .asset_registry = "./AssetRegistry.js", .loader_overrides = &.{.{ .ext = ".png", .loader = .file }} });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopoRN(&graph, &store, &rc, entry, root, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    var round: usize = 1;
    while (round <= 4) : (round += 1) {
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        var buf: [128]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf,
            \\const logo = require('./logo.png');
            \\console.log(logo, {d});
        , .{round});
        try writeFile(tmp.dir, "index.ts", src);
        var touched: std.StringHashMapUnmanaged(void) = .empty;
        defer touched.deinit(std.testing.allocator);
        try touched.put(std.testing.allocator, entry, {});

        var preserved = try preservedBuildTopoRN(&graph, &store, &rc, entry, root, false, &touched);
        defer preserved.deinit(std.testing.allocator);
        try std.testing.expect(!preserved.hasErrors());

        var fresh = try freshFullRN(entry, root);
        defer fresh.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(fresh.output, preserved.output);
        try expectRnMetaEqual(preserved.rn_asset_metadata, fresh.rn_asset_metadata);
    }
}

test "PR-1 RN: asset(.png) 파일 자체 변경 → 보존 reparse + == fresh full (fallback 없이)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "registry.js",
        \\exports.registerAsset = function registerAsset(asset) { return asset; };
    );
    try writeFile(tmp.dir, "AssetRegistry.js",
        \\export { registerAsset } from './registry.js';
    );
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "logo.png", .data = &.{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A } });
    try writeFile(tmp.dir, "index.ts",
        \\const logo = require('./logo.png');
        \\console.log(logo);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const root = std.fs.path.dirname(entry).?;

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .platform = .react_native, .asset_registry = "./AssetRegistry.js", .loader_overrides = &.{.{ .ext = ".png", .loader = .file }} });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopoRN(&graph, &store, &rc, entry, root, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const hits_before = graph.topology_preserved_hits;
    const fb_before = graph.topology_fallback_count;

    // logo.png 자체 교체(다른 bytes) + changed_files=logo.png → asset 모듈 직접 변경.
    // 이제 보존 reparse 가 asset_data.original_loader(원본 .file)를 복원해 parseAssetModule 을
    // 재실행하므로, fallback 없이 그 asset 모듈만 재파싱(새 hash/metadata)하고 위상을 보존한다.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "logo.png", .data = &.{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02 } });
    const logo_abs = try absPath(&tmp, "logo.png");
    defer std.testing.allocator.free(logo_abs);
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, logo_abs, {});

    var preserved = try preservedBuildTopoRN(&graph, &store, &rc, entry, root, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh = try freshFullRN(entry, root);
    defer fresh.deinit(std.testing.allocator);
    try std.testing.expect(!fresh.hasErrors());

    // asset 파일 자체 변경도 fallback 없이 보존 경로(reparse)로 처리 — hit++, fallback 불변.
    try std.testing.expectEqual(hits_before + 1, graph.topology_preserved_hits);
    try std.testing.expectEqual(fb_before, graph.topology_fallback_count);
    // 새 bytes 의 hash/metadata 가 fresh full 과 byte-identical.
    try std.testing.expectEqualStrings(fresh.output, preserved.output);
    try expectRnMetaEqual(preserved.rn_asset_metadata, fresh.rn_asset_metadata);
}

test "PR-1 RN: 다중 asset — body-only edit 후 rn_asset_metadata 배열 순서 == fresh full" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "registry.js",
        \\exports.registerAsset = function registerAsset(asset) { return asset; };
    );
    try writeFile(tmp.dir, "AssetRegistry.js",
        \\export { registerAsset } from './registry.js';
    );
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "logo.png", .data = &.{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A } });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "icon.png", .data = &.{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A } });
    try writeFile(tmp.dir, "index.ts",
        \\const logo = require('./logo.png');
        \\const icon = require('./icon.png');
        \\console.log(logo, icon);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const root = std.fs.path.dirname(entry).?;

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .platform = .react_native, .asset_registry = "./AssetRegistry.js", .loader_overrides = &.{.{ .ext = ".png", .loader = .file }} });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildTopoRN(&graph, &store, &rc, entry, root, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
        // 두 asset 모두 수집(순서 검증 대상).
        try std.testing.expect(r1.rn_asset_metadata != null and r1.rn_asset_metadata.?.len == 2);
    }
    const hits_before = graph.topology_preserved_hits;

    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\const logo = require('./logo.png');
        \\const icon = require('./icon.png');
        \\console.log(logo, icon, 'edited');
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildTopoRN(&graph, &store, &rc, entry, root, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh = try freshFullRN(entry, root);
    defer fresh.deinit(std.testing.allocator);
    try std.testing.expect(!fresh.hasErrors());

    // 보존 경로 진입 + 배열 순서(renumber 결정적)가 fresh 와 동일.
    try std.testing.expectEqual(hits_before + 1, graph.topology_preserved_hits);
    try std.testing.expectEqualStrings(fresh.output, preserved.output);
    try expectRnMetaEqual(preserved.rn_asset_metadata, fresh.rn_asset_metadata);
}

// ── PR-2 runtime_polyfill_roots + run_before_main 위상 보존 ─────────────────

const rp_t = @import("../domain/graph/polyfill_plan.zig");

fn preservedBuildPoly(
    graph: *ModuleGraph_t,
    store: *module_store.PersistentModuleStore,
    rc: *@import("../domain/dependency/resolve_cache.zig").ResolveCache,
    entry: []const u8,
    plan: ?rp_t.Plan,
    rbm: []const []const u8,
    is_first: bool,
    changed: ?*const std.StringHashMapUnmanaged(void),
) !BundleResult {
    var opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .runtime_polyfills = plan,
        .run_before_main = rbm,
    });
    if (!is_first) {
        opts.module_store = store;
        opts.changed_files = changed;
        opts.preserve_topology = true;
    }
    var b = Bundler.initWithGraph(std.testing.allocator, opts, rc, graph);
    defer b.deinit();
    return try b.bundle(std.testing.io);
}

/// Calls modules as the builds of `graph` do.
fn freshFullPoly(graph: *ModuleGraph_t, entry: []const u8, plan: ?rp_t.Plan, rbm: []const []const u8) !BundleResult {
    var fresh = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .module_numbers = &graph.own_module_numbers,
        .runtime_polyfills = plan,
        .run_before_main = rbm,
    });
    defer fresh.deinit();
    return try fresh.bundle(std.testing.io);
}

test "PR-2: usage polyfill body-only(feature 불변) → 보존 + prelude == fresh full" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "pf_pas.js", "globalThis.__pf_pas = 1;");
    try writeFile(tmp.dir, "index.ts",
        \\const r = Promise.allSettled([]);
        \\console.log(r);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const stub = try absPath(&tmp, "pf_pas.js");
    defer std.testing.allocator.free(stub);

    const candidates = [_]rp_t.Candidate{
        .{ .feature = "promise_all_settled", .module = "core-js/es.promise.all-settled", .path = stub },
    };
    const plan = rp_t.Plan{ .mode = .usage, .candidates = &candidates };

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .runtime_polyfills = plan });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildPoly(&graph, &store, &rc, entry, plan, &.{}, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
        // Promise.allSettled → candidate 매칭 → stub 이 roots 에 선택됐는지(전제).
        try std.testing.expect(graph.runtime_polyfill_roots.items.len == 1);
    }
    const hits_before = graph.topology_preserved_hits;
    const fb_before = graph.topology_fallback_count;

    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\const r = Promise.allSettled([]);
        \\console.log(r, 'edited');
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildPoly(&graph, &store, &rc, entry, plan, &.{}, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh = try freshFullPoly(&graph, entry, plan, &.{});
    defer fresh.deinit(std.testing.allocator);
    try std.testing.expect(!fresh.hasErrors());

    // feature 불변 → 보존(hit++/fb 불변) + polyfill prelude byte-identical.
    try std.testing.expectEqual(hits_before + 1, graph.topology_preserved_hits);
    try std.testing.expectEqual(fb_before, graph.topology_fallback_count);
    try std.testing.expectEqualStrings(fresh.output, preserved.output);
}

test "PR-2: usage polyfill feature 추가(새 core-js API) → fallback + byte-identical" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "pf_pas.js", "globalThis.__pf_pas = 1;");
    try writeFile(tmp.dir, "pf_oho.js", "globalThis.__pf_oho = 1;");
    try writeFile(tmp.dir, "index.ts",
        \\const r = Promise.allSettled([]);
        \\console.log(r);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const stub_pas = try absPath(&tmp, "pf_pas.js");
    defer std.testing.allocator.free(stub_pas);
    const stub_oho = try absPath(&tmp, "pf_oho.js");
    defer std.testing.allocator.free(stub_oho);

    const candidates = [_]rp_t.Candidate{
        .{ .feature = "promise_all_settled", .module = "core-js/es.promise.all-settled", .path = stub_pas },
        .{ .feature = "object_has_own", .module = "core-js/es.object.has-own", .path = stub_oho },
    };
    const plan = rp_t.Plan{ .mode = .usage, .candidates = &candidates };

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .runtime_polyfills = plan });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildPoly(&graph, &store, &rc, entry, plan, &.{}, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
        try std.testing.expect(graph.runtime_polyfill_roots.items.len == 1); // pas 만
    }
    const fb_before = graph.topology_fallback_count;

    // Object.hasOwn 추가 → 변경 모듈 feature set 변화 → feature-diff fallback.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\const r = Promise.allSettled([]);
        \\const o = Object.hasOwn({}, "a");
        \\console.log(r, o);
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildPoly(&graph, &store, &rc, entry, plan, &.{}, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh = try freshFullPoly(&graph, entry, plan, &.{});
    defer fresh.deinit(std.testing.allocator);
    try std.testing.expect(!fresh.hasErrors());

    try std.testing.expectEqual(fb_before + 1, graph.topology_fallback_count);
    try std.testing.expectEqualStrings(fresh.output, preserved.output);
}

test "PR-2: entry mode polyfill → feature 변해도 항상 보존 + byte-identical" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "pf.js", "globalThis.__pf = 1;");
    try writeFile(tmp.dir, "index.ts",
        \\console.log(1);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const stub = try absPath(&tmp, "pf.js");
    defer std.testing.allocator.free(stub);

    const entry_mods = [_]rp_t.ResolvedModule{.{ .module = "core-js/stub", .path = stub }};
    const plan = rp_t.Plan{ .mode = .entry, .entry_modules = &entry_mods };

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .runtime_polyfills = plan });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildPoly(&graph, &store, &rc, entry, plan, &.{}, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
        try std.testing.expect(graph.runtime_polyfill_roots.items.len == 1);
    }
    const hits_before = graph.topology_preserved_hits;
    const fb_before = graph.topology_fallback_count;

    // entry mode 는 고정 plan → feature 가 변해도(여기선 추가) feature-diff skip → 보존.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\const r = Promise.allSettled([]);
        \\console.log(r);
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildPoly(&graph, &store, &rc, entry, plan, &.{}, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh = try freshFullPoly(&graph, entry, plan, &.{});
    defer fresh.deinit(std.testing.allocator);
    try std.testing.expect(!fresh.hasErrors());

    try std.testing.expectEqual(hits_before + 1, graph.topology_preserved_hits);
    try std.testing.expectEqual(fb_before, graph.topology_fallback_count);
    try std.testing.expectEqualStrings(fresh.output, preserved.output);
}

test "PR-2: run_before_main 고정 → body-only edit 보존 + prelude(rbm) == fresh full" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "rbm.js", "globalThis.__rbm = 1;");
    try writeFile(tmp.dir, "index.ts",
        \\console.log(1);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const rbm = try absPath(&tmp, "rbm.js");
    defer std.testing.allocator.free(rbm);
    const rbm_list = [_][]const u8{rbm};

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .run_before_main = &rbm_list });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildPoly(&graph, &store, &rc, entry, null, &rbm_list, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const hits_before = graph.topology_preserved_hits;
    const fb_before = graph.topology_fallback_count;

    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\console.log(1, 'edited');
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildPoly(&graph, &store, &rc, entry, null, &rbm_list, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh = try freshFullPoly(&graph, entry, null, &rbm_list);
    defer fresh.deinit(std.testing.allocator);
    try std.testing.expect(!fresh.hasErrors());

    // run_before_main(고정)이 보존돼 prelude 순서/내용이 fresh 와 동일.
    try std.testing.expectEqual(hits_before + 1, graph.topology_preserved_hits);
    try std.testing.expectEqual(fb_before, graph.topology_fallback_count);
    try std.testing.expectEqualStrings(fresh.output, preserved.output);
}

test "PR-2: polyfill 스텁 자체 변경 → 보존 reparse(is_context_dep 복원) + == fresh full" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "pf_pas.js", "globalThis.__pf_pas = 1;");
    try writeFile(tmp.dir, "index.ts",
        \\const r = Promise.allSettled([]);
        \\console.log(r);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const stub = try absPath(&tmp, "pf_pas.js");
    defer std.testing.allocator.free(stub);

    const candidates = [_]rp_t.Candidate{
        .{ .feature = "promise_all_settled", .module = "core-js/es.promise.all-settled", .path = stub },
    };
    const plan = rp_t.Plan{ .mode = .usage, .candidates = &candidates };

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .runtime_polyfills = plan });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildPoly(&graph, &store, &rc, entry, plan, &.{}, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
        try std.testing.expect(graph.runtime_polyfill_roots.items.len == 1);
    }
    const hits_before = graph.topology_preserved_hits;
    const fb_before = graph.topology_fallback_count;

    // polyfill 스텁(is_context_dep) 자체 변경 → reparse 가 is_context_dep 를 복원해 fallback 없이 보존.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "pf_pas.js", "globalThis.__pf_pas = 2;");
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, stub, {});

    var preserved = try preservedBuildPoly(&graph, &store, &rc, entry, plan, &.{}, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh = try freshFullPoly(&graph, entry, plan, &.{});
    defer fresh.deinit(std.testing.allocator);
    try std.testing.expect(!fresh.hasErrors());

    // 스텁 변경도 fallback 없이 보존(hit++/fb 불변) + 새 스텁 코드가 prelude 에 byte-identical.
    try std.testing.expectEqual(hits_before + 1, graph.topology_preserved_hits);
    try std.testing.expectEqual(fb_before, graph.topology_fallback_count);
    try std.testing.expectEqualStrings(fresh.output, preserved.output);
}

// ── PR-3: plugin 게이트 결정적 plugin 한정 완화 ──────────────────────────────

const plugin_mod_t = @import("../ports/plugin.zig");

/// 결정적 identity transform — code 를 그대로(dupe) 반환. preserve_safe 보존 테스트용.
fn pr3NoopTransform(ctx: ?*anyopaque, code: []const u8, id: []const u8, allocator: std.mem.Allocator, hook_ctx: *plugin_mod_t.HookContext) plugin_mod_t.PluginError!?[]const u8 {
    _ = ctx;
    _ = id;
    _ = hook_ctx;
    return try allocator.dupe(u8, code);
}

fn preservedBuildPlugin(
    graph: *ModuleGraph_t,
    store: *module_store.PersistentModuleStore,
    rc: *@import("../domain/dependency/resolve_cache.zig").ResolveCache,
    entry: []const u8,
    plugins: []const plugin_mod_t.Plugin,
    preserve_safe: bool,
    is_first: bool,
    changed: ?*const std.StringHashMapUnmanaged(void),
) !BundleResult {
    var opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .plugins = plugins,
        .preserve_safe_plugins = preserve_safe,
    });
    if (!is_first) {
        opts.module_store = store;
        opts.changed_files = changed;
        opts.preserve_topology = true;
    }
    var b = Bundler.initWithGraph(std.testing.allocator, opts, rc, graph);
    defer b.deinit();
    return try b.bundle(std.testing.io);
}

fn freshFullPlugin(entry: []const u8, plugins: []const plugin_mod_t.Plugin, preserve_safe: bool) !BundleResult {
    var fresh = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .plugins = plugins,
        .preserve_safe_plugins = preserve_safe,
    });
    defer fresh.deinit();
    return try fresh.bundle(std.testing.io);
}

test "PR-3: preserve_safe transform plugin body-only edit → 보존 + byte-identical" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts",
        \\export const x = 1;
        \\console.log(x);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const plugins = [_]plugin_mod_t.Plugin{.{ .name = "pr3-noop", .transform = pr3NoopTransform }};

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildPlugin(&graph, &store, &rc, entry, &plugins, true, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const hits_before = graph.topology_preserved_hits;
    const fb_before = graph.topology_fallback_count;

    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\export const x = 1;
        \\console.log(x, 'edited');
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildPlugin(&graph, &store, &rc, entry, &plugins, true, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    var fresh = try freshFullPlugin(entry, &plugins, true);
    defer fresh.deinit(std.testing.allocator);
    try std.testing.expect(!fresh.hasErrors());

    // preserve_safe → plugin 있어도 보존 진입(hit++/fb 불변) + identity transform 이라 byte-identical.
    try std.testing.expectEqual(hits_before + 1, graph.topology_preserved_hits);
    try std.testing.expectEqual(fb_before, graph.topology_fallback_count);
    try std.testing.expectEqualStrings(fresh.output, preserved.output);
}

test "PR-3: unsafe transform plugin(preserve_safe=false) → fallback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts",
        \\export const x = 1;
        \\console.log(x);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const plugins = [_]plugin_mod_t.Plugin{.{ .name = "pr3-noop", .transform = pr3NoopTransform }};

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var r1 = try preservedBuildPlugin(&graph, &store, &rc, entry, &plugins, false, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const fb_before = graph.topology_fallback_count;

    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts",
        \\export const x = 1;
        \\console.log(x, 'edited');
    );
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildPlugin(&graph, &store, &rc, entry, &plugins, false, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    // preserve_safe=false → unsafe transform plugin → canPreserveTopology fallback.
    // (fallback 경로의 byte 정확성은 기존 동작; 여기선 게이트의 fallback 전환만 단언 — 테스트
    //  환경 mtime 해상도와 무관하게 결정적.)
    try std.testing.expectEqual(fb_before + 1, graph.topology_fallback_count);
}

// ── PR-B: emit fast-path (compiled_cache + 보존-hit) byte-identical 가드 ──────

fn preservedBuildTopoCache(
    graph: *ModuleGraph_t,
    store: *module_store.PersistentModuleStore,
    rc: *@import("../domain/dependency/resolve_cache.zig").ResolveCache,
    cache: *CompiledOutputCache,
    entry: []const u8,
    is_first: bool,
    changed: ?*const std.StringHashMapUnmanaged(void),
) !BundleResult {
    var opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
        .compiled_cache = cache,
    });
    if (!is_first) {
        opts.module_store = store;
        opts.changed_files = changed;
        opts.preserve_topology = true;
    }
    var b = Bundler.initWithGraph(std.testing.allocator, opts, rc, graph);
    defer b.deinit();
    return try b.bundle(std.testing.io);
}

test "PR-B: emit fast-path(compiled_cache+보존) unchanged 모듈 peek → byte-identical" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "util.ts", "export const x = 1;");
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x);");
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();
    var cache = CompiledOutputCache.init(std.testing.allocator);
    defer cache.deinit();

    // 첫 빌드 — compiled_cache populate(util/index entry).
    {
        var r1 = try preservedBuildTopoCache(&graph, &store, &rc, &cache, entry, true, null);
        defer r1.deinit(std.testing.allocator);
        try std.testing.expect(!r1.hasErrors());
    }
    const hits_before = graph.topology_preserved_hits;
    const fb_before = graph.topology_fallback_count;
    _ = cache.takeStats(); // 첫 빌드 miss 카운터 리셋 — rebuild 의 fast-path hit 만 관측.

    // index body-only edit (util unchanged → fast-path peek 대상).
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "index.ts", "import { x } from './util';\nconsole.log(x, 'edited');");
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, entry, {});

    var preserved = try preservedBuildTopoCache(&graph, &store, &rc, &cache, entry, false, &touched);
    defer preserved.deinit(std.testing.allocator);
    try std.testing.expect(!preserved.hasErrors());

    // Like the build before: only one with module codes has the line that tells updates about import.meta.url.
    var other = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .collect_module_codes = true });
    defer other.deinit();
    var fresh = try other.bundle(std.testing.io);
    defer fresh.deinit(std.testing.allocator);

    // 보존 hit(fallback 아님) + unchanged util 이 fast-path peek 으로 cache hit + 출력 byte-identical.
    try std.testing.expectEqual(hits_before + 1, graph.topology_preserved_hits);
    try std.testing.expectEqual(fb_before, graph.topology_fallback_count);
    try std.testing.expect(cache.hits >= 1); // util fast-path peek
    try std.testing.expectEqualStrings(fresh.output, preserved.output);
}

// ── renumber identity: 위상 불변 graph 재renumber 멱등 (finalize/renumber skip 안전 근거) ──

test "renumber identity: 실제 reachable graph 재renumber 시 path→index 멱등 (BFS)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "d.ts", "export const d = 4;");
    try writeFile(tmp.dir, "b.ts", "import { d } from './d';\nexport const b = d;");
    try writeFile(tmp.dir, "c.ts", "export const c = 3;");
    try writeFile(tmp.dir, "index.ts",
        \\import { b } from './b';
        \\import { c } from './c';
        \\console.log(b, c);
    );
    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var rc = Bundler.initResolveCacheFromOptions(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var graph = ModuleGraph_t.init(std.testing.allocator, &rc);
    defer graph.deinit();

    {
        var b = Bundler.initWithGraph(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = true }, &rc, &graph);
        defer b.deinit();
        var r = try b.bundle(std.testing.io);
        defer r.deinit(std.testing.allocator);
        try std.testing.expect(!r.hasErrors());
    }

    // 빌드 후 graph 는 이미 renumber 됨(finalizeGraph). path → index snapshot.
    var snap: std.StringHashMapUnmanaged(u32) = .empty;
    defer snap.deinit(std.testing.allocator);
    {
        var it = graph.path_to_module.iterator();
        while (it.next()) |e| try snap.put(std.testing.allocator, e.key_ptr.*, e.value_ptr.toU32());
    }
    try std.testing.expect(snap.count() >= 4); // index/b/c/d (+ helper 가능)

    // 위상 불변(같은 graph) 재renumber → 모든 path 의 index 불변(멱등=identity).
    // 보존 경로가 finalize/renumber 를 매 rebuild 재실행해도 배치가 안 바뀜을 보장 → skip 안전 근거.
    const renumber_id = @import("../domain/graph/renumber.zig");
    try renumber_id.renumberModulesDeterministically(&graph, &.{entry});

    var it2 = graph.path_to_module.iterator();
    while (it2.next()) |e| {
        const before = snap.get(e.key_ptr.*) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(before, e.value_ptr.toU32());
    }
    // Module.index == position (renumber 후 일관).
    for (0..graph.modules.count()) |i| {
        try std.testing.expectEqual(@as(u32, @intCast(i)), graph.modules.at(i).index.toU32());
    }
}

// lNs 변경∪importer 한정 partial-skip(보존-hit) 회귀 가드: 다수 모듈이 namespace member-access
// 하는 fixture 를 reuse-hit rebuild 하면 carrier 기반 lNs 재계산 경로가 crash 없이 정상 동작하고
// 변경 모듈이 올바르게 재방출돼야 한다. (skip 자체의 byte-identical 은 AST 보존 by-construction
// + /code-review max 검증. 여기선 carrier recompute 경로가 깨지지 않음을 가드.)
test "lNs partial-skip: reuse-hit namespace member-access rebuild 정상" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "shared.ts", "export const a = 1;\nexport const b = 2;\nexport const c = 3;\nexport const d = 4;\n");
    const N = 12;
    inline for (0..N) |n| {
        const ns = std.fmt.comptimePrint("{d}", .{n});
        try writeFile(tmp.dir, "m" ++ ns ++ ".ts", "import * as NS from './shared';\nexport const x" ++ ns ++ " = NS.a + NS.b + 0;\n");
    }
    var idx: std.ArrayList(u8) = .empty;
    defer idx.deinit(std.testing.allocator);
    inline for (0..N) |n| {
        try idx.print(std.testing.allocator, "import {{ x{d} }} from './m{d}';\nconsole.log(x{d});\n", .{ n, n, n });
    }
    try writeFile(tmp.dir, "index.ts", idx.items);

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const m0 = try absPath(&tmp, "m0.ts");
    defer std.testing.allocator.free(m0);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    });
    ib.enable_persistence = true;
    defer ib.deinit();

    // cold
    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| BundleResult.ModuleDevCode.freeAll(s.changed_modules, std.testing.allocator),
            else => return error.TestUnexpectedResult,
        }
    }
    // warm reuse-hit: m0 body-only edit(member-access 변경 NS.c 추가, 이름집합 불변).
    var changed: std.StringHashMapUnmanaged(void) = .empty;
    defer changed.deinit(std.testing.allocator);
    try changed.put(std.testing.allocator, m0, {});
    try writeFile(tmp.dir, "m0.ts", "import * as NS from './shared';\nexport const x0 = NS.a + NS.b + NS.c + 1;\n");

    const r = try rebuildPage(&ib, std.testing.io, &changed);
    switch (r) {
        .success => |s| {
            defer BundleResult.ModuleDevCode.freeAll(s.changed_modules, std.testing.allocator);
            try std.testing.expectEqual(false, s.graph_changed); // 보존-hit
            try std.testing.expect(s.changed_modules.len > 0); // m0 재방출
        },
        else => return error.TestUnexpectedResult,
    }
}

// lImp(populateImportSymbols)/lReExp(populateReExportAliases) 변경∪importer partial-skip
// 회귀 가드(#4189): named import 가 re-export barrel 체인을 경유하는 fixture 를 reuse-hit
// rebuild 하면 carrier 기반 recompute 경로(헬퍼 carrierRecomputeSet)가 crash 없이 정상
// 동작하고 변경 모듈이 재방출돼야 한다. (skip 자체 byte-identical 은 AST-resident 보존 +
// reuse-hit 가드 G2 이름 안정 by-construction + /code-review max 검증.)
test "lImp/lReExp partial-skip: reuse-hit named-import via re-export barrel 정상" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "src.ts", "export const a = 1;\nexport const b = 2;\nexport const c = 3;\n");
    // barrel 이 src 를 named re-export (lReExp) — 소비자는 barrel 에서 named import (lImp).
    try writeFile(tmp.dir, "barrel.ts", "export { a, b, c } from './src';\n");
    const N = 12;
    inline for (0..N) |n| {
        const ns = std.fmt.comptimePrint("{d}", .{n});
        try writeFile(tmp.dir, "m" ++ ns ++ ".ts", "import { a, b } from './barrel';\nexport const x" ++ ns ++ " = a + b + 0;\n");
    }
    var idx: std.ArrayList(u8) = .empty;
    defer idx.deinit(std.testing.allocator);
    inline for (0..N) |n| {
        try idx.print(std.testing.allocator, "import {{ x{d} }} from './m{d}';\nconsole.log(x{d});\n", .{ n, n, n });
    }
    try writeFile(tmp.dir, "index.ts", idx.items);

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);
    const m0 = try absPath(&tmp, "m0.ts");
    defer std.testing.allocator.free(m0);

    var ib = IncrementalBundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    });
    ib.enable_persistence = true;
    defer ib.deinit();

    {
        const r = try rebuildPage(&ib, std.testing.io, null);
        switch (r) {
            .success => |s| BundleResult.ModuleDevCode.freeAll(s.changed_modules, std.testing.allocator),
            else => return error.TestUnexpectedResult,
        }
    }
    // warm reuse-hit: m0 body-only edit(named import c 추가 — barrel 경유 lImp/lReExp 재해석,
    // top-level 이름집합 x0 불변이라 G2 통과 → 보존-hit).
    var changed: std.StringHashMapUnmanaged(void) = .empty;
    defer changed.deinit(std.testing.allocator);
    try changed.put(std.testing.allocator, m0, {});
    try writeFile(tmp.dir, "m0.ts", "import { a, b, c } from './barrel';\nexport const x0 = a + b + c + 1;\n");

    const r = try rebuildPage(&ib, std.testing.io, &changed);
    switch (r) {
        .success => |s| {
            defer BundleResult.ModuleDevCode.freeAll(s.changed_modules, std.testing.allocator);
            try std.testing.expectEqual(false, s.graph_changed); // 보존-hit
            try std.testing.expect(s.changed_modules.len > 0); // m0 재방출
        },
        else => return error.TestUnexpectedResult,
    }
}

// #4535: consumer-유발 wrap_kind flip. a.js 가 lib.js 를 require 하기 시작하면 lib 이 CJS-wrap
// 으로 flip → lib 를 import 하는 index.js 의 interop emit 이 바뀌어야 하는데 index.js source 는
// 불변. computeInputHash 가 provider(lib)의 emit_fingerprint(wrap_kind 포함)를 접어 miss 유발.
// ⚠️ compiled_cache ON + dev_mode OFF 필수(dev 는 registry 간접화로 은폐).
test "reuse #4535: consumer-induced wrap_kind flip warm==cold" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "lib.js", "export function greet(){ return \"HI\"; }");
    try writeFile(tmp.dir, "a.js", "export function run(){ return \"A1\"; }");
    try writeFile(tmp.dir, "index.js",
        \\import { greet } from './lib.js';
        \\import { run } from './a.js';
        \\console.log(greet(), run());
        \\
    );
    const entry = try absPath(&tmp, "index.js");
    defer std.testing.allocator.free(entry);
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var cc = CompiledOutputCache.init(std.testing.allocator);
    defer cc.deinit();
    const base_opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = false,
        .module_store = &store,
        .compiled_cache = &cc,
    });
    for (0..2) |_| {
        var b = Bundler.init(std.testing.allocator, base_opts);
        var r = try b.bundle(std.testing.io);
        try std.testing.expect(!r.hasErrors());
        r.deinit(std.testing.allocator);
        b.deinit();
    }
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    // a.js 편집 → lib.js 를 require → lib.js 가 CJS-wrap 으로 flip. index.js 는 불변.
    try writeFile(tmp.dir, "a.js", "export function run(){ return require('./lib.js').greet() + \"A2\"; }");
    const a_abs = try absPath(&tmp, "a.js");
    defer std.testing.allocator.free(a_abs);
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, a_abs, {});
    var warm_opts = base_opts;
    warm_opts.changed_files = &touched;
    var warm = Bundler.init(std.testing.allocator, warm_opts);
    var warm_r = try warm.bundle(std.testing.io);
    defer warm_r.deinit(std.testing.allocator);
    defer warm.deinit();
    try std.testing.expect(!warm_r.hasErrors());
    var cold = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = false });
    var cold_r = try cold.bundle(std.testing.io);
    defer cold_r.deinit(std.testing.allocator);
    defer cold.deinit();
    try std.testing.expect(!cold_r.hasErrors());
    try std.testing.expectEqualStrings(cold_r.output, warm_r.output);
}

// #4544 warm==cold 하네스: 초기 파일들로 warm store 를 채운 뒤(2회 빌드) provider 파일 1개를
// 편집(changed_files)하고 warm 재빌드한 결과가 cold 빌드와 byte-identical 인지 확인한다.
// tree_shaker const-materialize 가 소비자 AST 에 provider const 를 bake→module_store 박제하면
// warm 이 소비자를 reparse 안 해 옛 값이 남는데(#4544), crude-b(m.const_baked evict)가 이를 막는다.
// materialize 는 dev OFF tree-shake 에서만 → dev_mode=false + compiled_cache ON. [[project_4544]]
const Frag4544 = struct { name: []const u8, content: []const u8 };
fn expect4544WarmEqCold(
    files: []const Frag4544,
    entry_name: []const u8,
    edit_name: []const u8,
    edit_content: []const u8,
) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (files) |f| try writeFile(tmp.dir, f.name, f.content);
    const entry = try absPath(&tmp, entry_name);
    defer alloc.free(entry);
    var store = module_store.PersistentModuleStore.init(alloc);
    defer store.deinit();
    var cc = CompiledOutputCache.init(alloc);
    defer cc.deinit();
    const base_opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = false,
        .module_store = &store,
        .compiled_cache = &cc,
    });
    for (0..2) |_| {
        var b = Bundler.init(alloc, base_opts);
        var r = try b.bundle(std.testing.io);
        try std.testing.expect(!r.hasErrors());
        r.deinit(alloc);
        b.deinit();
    }
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, edit_name, edit_content);
    const edit_abs = try absPath(&tmp, edit_name);
    defer alloc.free(edit_abs);
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(alloc);
    try touched.put(alloc, edit_abs, {});
    var warm_opts = base_opts;
    warm_opts.changed_files = &touched;
    var warm = Bundler.init(alloc, warm_opts);
    var warm_r = try warm.bundle(std.testing.io);
    defer warm_r.deinit(alloc);
    defer warm.deinit();
    try std.testing.expect(!warm_r.hasErrors());
    var cold = Bundler.init(alloc, .{ .entry_points = &.{entry}, .dev_mode = false });
    var cold_r = try cold.bundle(std.testing.io);
    defer cold_r.deinit(alloc);
    defer cold.deinit();
    try std.testing.expect(!cold_r.hasErrors());
    try std.testing.expectEqualStrings(cold_r.output, warm_r.output);
}

// value 위치(`console.log(bump(), z)`): provider z 가 1→2 로 바뀌면 소비자가 옛 `1` 을 박제하면 안 됨.
test "reuse #4544: provider const change re-inlines in consumer warm==cold" {
    try expect4544WarmEqCold(&.{
        .{ .name = "shared.js", .content = "export function bump(){ return 42; }" },
        .{ .name = "other.js", .content = "export const z = 1;" },
        .{ .name = "index.js", .content =
        \\import { bump } from './shared.js';
        \\import { z } from './other.js';
        \\console.log(bump(), z);
        \\
        },
    }, "index.js", "other.js", "export const z = 2;");
}

// code-review finding 1/2 가드: minify-sensitive(`N+1` — binary 피연산자) + dead-branch
// (`if(FLAG){import}`) 로 baked 되는 소비자. 이전 부분수정(non-sensitive 만 path-B 위임)은
// 이 둘을 못 막았다. crude-b 는 baked 모듈을 일괄 evict 하므로 위치·minify 무관하게 커버.
test "reuse #4544: sensitive + dead-branch consumer warm==cold" {
    try expect4544WarmEqCold(&.{
        .{ .name = "flags.js", .content = "export const N = 1;\nexport const FLAG = 0;\n" },
        .{ .name = "dead.js", .content = "export const d = 99;" },
        .{ .name = "index.js", .content =
        \\import { N, FLAG } from './flags.js';
        \\console.log(N + 1);
        \\if (FLAG) { import('./dead.js').then((m) => console.log(m.d)); }
        \\
        },
    }, "index.js", "flags.js", "export const N = 2;\nexport const FLAG = 1;\n");
}

// (#4557 B-precise) reparsed_paths(=cache-miss 모듈)로 reparse 여부를 직접 계측하는 헬퍼.
fn reparsedContains(paths: ?[]const []const u8, needle: []const u8) bool {
    const ps = paths orelse return false;
    for (ps) |p| {
        if (std.mem.endsWith(u8, p, needle)) return true;
    }
    return false;
}

// #4557 (B-precise) perf 핵심: provider **불변** warm 빌드면 baked 소비자가 store cache-hit(reparse 0).
// crude-b(#4544)는 baked 소비자를 매 warm 무조건 evict→reparse 했다(date-fns 38/304 회귀). B-precise 는
// const_providers 로 provider 가 실제 바뀔 때만 evict. index(baked, `console.log(P+1)`)가 provider.js 의
// P 를 bake — helper.js(무관)만 바꾼 warm2 는 index cache-hit, provider.js 를 바꾼 warm3 는 index evict/reparse.
test "reuse #4557: provider 불변 warm → baked 소비자 cache-hit (reparse 0), provider 변경 시에만 evict" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "provider.js", "export const P = 10;\n");
    try writeFile(tmp.dir, "helper.js", "export function fn(){ console.log('h'); }\n");
    try writeFile(tmp.dir, "index.js",
        \\import { P } from './provider.js';
        \\import { fn } from './helper.js';
        \\console.log(P + 1);
        \\fn();
        \\
    );
    const entry = try absPath(&tmp, "index.js");
    defer alloc.free(entry);
    const provider_abs = try absPath(&tmp, "provider.js");
    defer alloc.free(provider_abs);
    const helper_abs = try absPath(&tmp, "helper.js");
    defer alloc.free(helper_abs);

    var store = module_store.PersistentModuleStore.init(alloc);
    defer store.deinit();
    var cc = CompiledOutputCache.init(alloc);
    defer cc.deinit();
    const base_opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = false,
        .module_store = &store,
        .compiled_cache = &cc,
    });

    // build 1 (cold): store seed. B-precise 는 baked 소비자(index)를 evict 하지 않고 const_providers 와
    // 함께 저장한다(crude-b 는 여기서 evict 했음). change 1~4 배선을 store 내용으로 직접 검증.
    {
        var b = Bundler.init(alloc, base_opts);
        var r = try b.bundle(std.testing.io);
        try std.testing.expect(!r.hasErrors());
        r.deinit(alloc);
        b.deinit();
    }
    {
        var found_index = false;
        var it = store.modules.iterator();
        while (it.next()) |e| {
            if (std.mem.endsWith(u8, e.key_ptr.*, "index.js")) {
                found_index = true;
                // baked 소비자가 provider 경로와 함께 store 에 남아있어야 한다.
                try std.testing.expect(e.value_ptr.const_providers.len > 0);
                var saw_provider = false;
                for (e.value_ptr.const_providers) |pp| {
                    if (std.mem.endsWith(u8, pp, "provider.js")) saw_provider = true;
                }
                try std.testing.expect(saw_provider);
            }
        }
        try std.testing.expect(found_index);
    }

    // warm 2: provider 와 무관한 helper.js 만 변경. index(baked)는 cache-hit — reparse 안 됨.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "helper.js", "export function fn(){ console.log('h2'); }\n");
    var touched2: std.StringHashMapUnmanaged(void) = .empty;
    defer touched2.deinit(alloc);
    try touched2.put(alloc, helper_abs, {});
    var warm2_opts = base_opts;
    warm2_opts.changed_files = &touched2;
    {
        var b = Bundler.init(alloc, warm2_opts);
        var r = try b.bundle(std.testing.io);
        defer r.deinit(alloc);
        defer b.deinit();
        try std.testing.expect(!r.hasErrors());
        // 핵심(B-precise vs crude-b): provider 불변 → index reparse 안 됨. crude-b 면 여기서 index reparse.
        try std.testing.expect(!reparsedContains(r.reparsed_paths, "index.js"));
        // helper 는 자기 변경으로 reparse (계측이 non-vacuous 임을 보장).
        try std.testing.expect(reparsedContains(r.reparsed_paths, "helper.js"));
    }

    // warm 3: provider.js 의 const 값 변경 → index(baked)는 evict/reparse 되고 새 값 반영.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "provider.js", "export const P = 20;\n");
    var touched3: std.StringHashMapUnmanaged(void) = .empty;
    defer touched3.deinit(alloc);
    try touched3.put(alloc, provider_abs, {});
    var warm3_opts = base_opts;
    warm3_opts.changed_files = &touched3;
    var warm3 = Bundler.init(alloc, warm3_opts);
    var warm3_r = try warm3.bundle(std.testing.io);
    defer warm3_r.deinit(alloc);
    defer warm3.deinit();
    try std.testing.expect(!warm3_r.hasErrors());
    // 핵심: provider 변경 → baked 소비자 evict → reparse.
    try std.testing.expect(reparsedContains(warm3_r.reparsed_paths, "index.js"));
    // 정확성: 새 P(20) 재-materialize == cold.
    var cold = Bundler.init(alloc, .{ .entry_points = &.{entry}, .dev_mode = false });
    var cold_r = try cold.bundle(std.testing.io);
    defer cold_r.deinit(alloc);
    defer cold.deinit();
    try std.testing.expect(!cold_r.hasErrors());
    try std.testing.expectEqualStrings(cold_r.output, warm3_r.output);
}

// #4557 전이 체인: a(const)→b(baked, `B=A+10`)→c(baked, `C=B+100`). a.js 변경 warm 이 b 를 evict 하고,
// b 가 dirty 로 확장돼 c 까지 evict(fixpoint)해야 한다. 직접({a})만 봤다면 c 는 stale B 를 박제.
test "reuse #4557: 전이 provider 체인 a→b→c fixpoint evict + warm==cold" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.js", "export const A = 1;\n");
    try writeFile(tmp.dir, "b.js", "import { A } from './a.js';\nexport const B = A + 10;\n");
    try writeFile(tmp.dir, "c.js", "import { B } from './b.js';\nexport const C = B + 100;\n");
    try writeFile(tmp.dir, "index.js",
        \\import { C } from './c.js';
        \\console.log(C);
        \\
    );
    const entry = try absPath(&tmp, "index.js");
    defer alloc.free(entry);
    const a_abs = try absPath(&tmp, "a.js");
    defer alloc.free(a_abs);

    var store = module_store.PersistentModuleStore.init(alloc);
    defer store.deinit();
    var cc = CompiledOutputCache.init(alloc);
    defer cc.deinit();
    const base_opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = false,
        .module_store = &store,
        .compiled_cache = &cc,
    });
    {
        var b = Bundler.init(alloc, base_opts);
        var r = try b.bundle(std.testing.io);
        try std.testing.expect(!r.hasErrors());
        r.deinit(alloc);
        b.deinit();
    }
    // b, c 둘 다 baked (const_providers 기록) — 전이 체인 전제.
    {
        var saw_b = false;
        var saw_c = false;
        var it = store.modules.iterator();
        while (it.next()) |e| {
            if (std.mem.endsWith(u8, e.key_ptr.*, "b.js")) saw_b = e.value_ptr.const_providers.len > 0;
            if (std.mem.endsWith(u8, e.key_ptr.*, "c.js")) saw_c = e.value_ptr.const_providers.len > 0;
        }
        try std.testing.expect(saw_b);
        try std.testing.expect(saw_c);
    }

    // a.js 변경 → fixpoint: {a} → b evict(provider a) → {a,b} → c evict(provider b).
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "a.js", "export const A = 2;\n");
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(alloc);
    try touched.put(alloc, a_abs, {});
    var warm_opts = base_opts;
    warm_opts.changed_files = &touched;
    var warm = Bundler.init(alloc, warm_opts);
    var warm_r = try warm.bundle(std.testing.io);
    defer warm_r.deinit(alloc);
    defer warm.deinit();
    try std.testing.expect(!warm_r.hasErrors());
    // 전이 evict 검증: b(직접 provider a) + c(provider b, fixpoint) 모두 reparse.
    try std.testing.expect(reparsedContains(warm_r.reparsed_paths, "b.js"));
    try std.testing.expect(reparsedContains(warm_r.reparsed_paths, "c.js"));
    // 정확성: C = (2+10)+100 = 112 == cold (c 가 stale 11 을 박제하지 않음).
    var cold = Bundler.init(alloc, .{ .entry_points = &.{entry}, .dev_mode = false });
    var cold_r = try cold.bundle(std.testing.io);
    defer cold_r.deinit(alloc);
    defer cold.deinit();
    try std.testing.expect(!cold_r.hasErrors());
    try std.testing.expectEqualStrings(cold_r.output, warm_r.output);
}

// #4557 [1] 다단 re-export 체인 provider: index→barrel1→barrel2→origin 로 const V(100) bake. barrel2
// 가 재-export 대상을 origin(V=100)→origin2(W as V=200)로 바꾸면 index 의 baked 값이 100→200 이 돼야
// 한다. const_providers 가 **중간 barrel2** 를 포함(체인 전체 수집)해야 barrel2 편집 warm 에서 index 가
// evict/reparse 된다. {직접,canonical}만 기록하던 버그면 barrel2 누락 → index cache-hit stale(101).
test "reuse #4557 [1]: 다단 barrel 편집 → baked 소비자 evict/reparse + warm==cold" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "origin.js", "export const V = 100;\n");
    try writeFile(tmp.dir, "origin2.js", "export const W = 200;\n");
    try writeFile(tmp.dir, "barrel2.js", "export { V } from './origin.js';\n");
    try writeFile(tmp.dir, "barrel1.js", "export { V } from './barrel2.js';\n");
    try writeFile(tmp.dir, "index.js",
        \\import { V } from './barrel1.js';
        \\console.log(V + 1);
        \\
    );
    const entry = try absPath(&tmp, "index.js");
    defer alloc.free(entry);
    const barrel2_abs = try absPath(&tmp, "barrel2.js");
    defer alloc.free(barrel2_abs);

    var store = module_store.PersistentModuleStore.init(alloc);
    defer store.deinit();
    var cc = CompiledOutputCache.init(alloc);
    defer cc.deinit();
    const base_opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = false,
        .module_store = &store,
        .compiled_cache = &cc,
    });
    {
        var b = Bundler.init(alloc, base_opts);
        var r = try b.bundle(std.testing.io);
        try std.testing.expect(!r.hasErrors());
        r.deinit(alloc);
        b.deinit();
    }
    // index 의 const_providers 가 중간 barrel2 를 포함해야 한다(체인 전체 수집 — [1] 핵심).
    {
        var saw_barrel2 = false;
        var it = store.modules.iterator();
        while (it.next()) |e| {
            if (std.mem.endsWith(u8, e.key_ptr.*, "index.js")) {
                for (e.value_ptr.const_providers) |pp| {
                    if (std.mem.endsWith(u8, pp, "barrel2.js")) saw_barrel2 = true;
                }
            }
        }
        try std.testing.expect(saw_barrel2);
    }
    // barrel2 만 편집: 재-export 대상을 origin2(W as V=200)로. index 소스는 불변.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "barrel2.js", "export { W as V } from './origin2.js';\n");
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(alloc);
    try touched.put(alloc, barrel2_abs, {});
    var warm_opts = base_opts;
    warm_opts.changed_files = &touched;
    var warm = Bundler.init(alloc, warm_opts);
    var warm_r = try warm.bundle(std.testing.io);
    defer warm_r.deinit(alloc);
    defer warm.deinit();
    try std.testing.expect(!warm_r.hasErrors());
    // 중간 barrel2 편집이 index 를 evict/reparse 해야 한다(체인 전체 추적).
    try std.testing.expect(reparsedContains(warm_r.reparsed_paths, "index.js"));
    // 정확성: V 가 200 으로 재해석 → console.log(201) == cold (stale 101 아님).
    var cold = Bundler.init(alloc, .{ .entry_points = &.{entry}, .dev_mode = false });
    var cold_r = try cold.bundle(std.testing.io);
    defer cold_r.deinit(alloc);
    defer cold.deinit();
    try std.testing.expect(!cold_r.hasErrors());
    try std.testing.expectEqualStrings(cold_r.output, warm_r.output);
}

// #4557 [3] 정밀 추적 불가(star re-export) → crude-b 폴백: `export *` 경유 const 는 chain walk 가
// bail(export_map 에 named 엔트리 없음) → collector.incomplete → const_providers 빈 채. baked 지만
// transferModulesToStore 가 그 소비자를 캐시에서 제외(무조건 evict)해 store 에 안 남긴다 → 매 warm
// clean reparse. (버그: 빈 providers 를 그냥 캐시하면 evictConstConsumers 게이트(len>0)가 skip →
// 영영 cache-hit stale, crude-b 보다 나빠짐.)
test "reuse #4557 [3]: star re-export 경유 baked 소비자는 crude-b(캐시 제외) + warm==cold" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "origin.js", "export const W = 5;\n");
    try writeFile(tmp.dir, "barrel.js", "export * from './origin.js';\n");
    try writeFile(tmp.dir, "index.js",
        \\import { W } from './barrel.js';
        \\console.log(W + 1);
        \\
    );
    const entry = try absPath(&tmp, "index.js");
    defer alloc.free(entry);
    const origin_abs = try absPath(&tmp, "origin.js");
    defer alloc.free(origin_abs);

    var store = module_store.PersistentModuleStore.init(alloc);
    defer store.deinit();
    var cc = CompiledOutputCache.init(alloc);
    defer cc.deinit();
    const base_opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = false,
        .module_store = &store,
        .compiled_cache = &cc,
    });
    {
        var b = Bundler.init(alloc, base_opts);
        var r = try b.bundle(std.testing.io);
        try std.testing.expect(!r.hasErrors());
        r.deinit(alloc);
        b.deinit();
    }
    // crude-b 폴백: index 는 baked(incomplete providers)라 store 에 캐시되지 않아야 한다([3]).
    {
        var cached_index = false;
        var it = store.modules.iterator();
        while (it.next()) |e| {
            if (std.mem.endsWith(u8, e.key_ptr.*, "index.js")) cached_index = true;
        }
        try std.testing.expect(!cached_index);
    }
    // origin 편집(W=9) → index 는 (캐시 안 됐으니) reparse → console.log(10). warm==cold.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "origin.js", "export const W = 9;\n");
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(alloc);
    try touched.put(alloc, origin_abs, {});
    var warm_opts = base_opts;
    warm_opts.changed_files = &touched;
    var warm = Bundler.init(alloc, warm_opts);
    var warm_r = try warm.bundle(std.testing.io);
    defer warm_r.deinit(alloc);
    defer warm.deinit();
    try std.testing.expect(!warm_r.hasErrors());
    try std.testing.expect(reparsedContains(warm_r.reparsed_paths, "index.js"));
    var cold = Bundler.init(alloc, .{ .entry_points = &.{entry}, .dev_mode = false });
    var cold_r = try cold.bundle(std.testing.io);
    defer cold_r.deinit(alloc);
    defer cold.deinit();
    try std.testing.expect(!cold_r.hasErrors());
    try std.testing.expectEqualStrings(cold_r.output, warm_r.output);
}

// #4535 [0]: transitive re-export barrel. origin(q.js)이 심볼을 rename 하면 barrel(barrel.js)의
// emitFingerprint 가 origin canonical 을 chain-resolve 해 바뀌어야, barrel 통해 import 하는
// main.js 가 miss 된다(안 그러면 옛 심볼명 참조 → ReferenceError). compiled_cache ON + dev OFF.
test "reuse #4535: re-export barrel origin rename warm==cold" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "q.js", "function fmt(x){ return x + 1; }\nexport { fmt };");
    try writeFile(tmp.dir, "barrel.js", "export { fmt } from './q.js';");
    try writeFile(tmp.dir, "main.js",
        \\import { fmt } from './barrel.js';
        \\console.log(fmt(1));
        \\
    );
    const entry = try absPath(&tmp, "main.js");
    defer std.testing.allocator.free(entry);
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var cc = CompiledOutputCache.init(std.testing.allocator);
    defer cc.deinit();
    const base_opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = false,
        .module_store = &store,
        .compiled_cache = &cc,
    });
    for (0..2) |_| {
        var b = Bundler.init(std.testing.allocator, base_opts);
        var r = try b.bundle(std.testing.io);
        try std.testing.expect(!r.hasErrors());
        r.deinit(std.testing.allocator);
        b.deinit();
    }
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    // q.js 만 편집: 심볼 rename (fmt → fmtImpl as fmt). barrel/main 은 불변.
    try writeFile(tmp.dir, "q.js", "function fmtImpl(x){ return x + 2; }\nexport { fmtImpl as fmt };");
    const q_abs = try absPath(&tmp, "q.js");
    defer std.testing.allocator.free(q_abs);
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, q_abs, {});
    var warm_opts = base_opts;
    warm_opts.changed_files = &touched;
    var warm = Bundler.init(std.testing.allocator, warm_opts);
    var warm_r = try warm.bundle(std.testing.io);
    defer warm_r.deinit(std.testing.allocator);
    defer warm.deinit();
    try std.testing.expect(!warm_r.hasErrors());
    var cold = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = false });
    var cold_r = try cold.bundle(std.testing.io);
    defer cold_r.deinit(std.testing.allocator);
    defer cold.deinit();
    try std.testing.expect(!cold_r.hasErrors());
    try std.testing.expectEqualStrings(cold_r.output, warm_r.output);
}

// #4535 [2]: export 재정렬. provider(p.js) export 순서가 소비자(main.js)의 `import * as ns` inline
// namespace object 속성 순서(`{a,b}` vs `{b,a}`)를 바꾼다. emitFingerprint 가 order-dependent 라야
// 재정렬을 감지해 main.js 를 miss 시킨다. compiled_cache ON + dev OFF.
test "reuse #4535: export reorder warm==cold" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "p.js", "export function a(){ return 'A'; }\nexport function b(){ return 'B'; }");
    try writeFile(tmp.dir, "main.js",
        \\import * as ns from './p.js';
        \\console.log(Object.keys(ns).join(','));
        \\
    );
    const entry = try absPath(&tmp, "main.js");
    defer std.testing.allocator.free(entry);
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var cc = CompiledOutputCache.init(std.testing.allocator);
    defer cc.deinit();
    const base_opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = false,
        .module_store = &store,
        .compiled_cache = &cc,
    });
    for (0..2) |_| {
        var b = Bundler.init(std.testing.allocator, base_opts);
        var r = try b.bundle(std.testing.io);
        try std.testing.expect(!r.hasErrors());
        r.deinit(std.testing.allocator);
        b.deinit();
    }
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    // p.js 만 재정렬(같은 이름·본문, 순서만). main.js 는 불변.
    try writeFile(tmp.dir, "p.js", "export function b(){ return 'B'; }\nexport function a(){ return 'A'; }");
    const p_abs = try absPath(&tmp, "p.js");
    defer std.testing.allocator.free(p_abs);
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, p_abs, {});
    var warm_opts = base_opts;
    warm_opts.changed_files = &touched;
    var warm = Bundler.init(std.testing.allocator, warm_opts);
    var warm_r = try warm.bundle(std.testing.io);
    defer warm_r.deinit(std.testing.allocator);
    defer warm.deinit();
    try std.testing.expect(!warm_r.hasErrors());
    var cold = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = false });
    var cold_r = try cold.bundle(std.testing.io);
    defer cold_r.deinit(std.testing.allocator);
    defer cold.deinit();
    try std.testing.expect(!cold_r.hasErrors());
    try std.testing.expectEqualStrings(cold_r.output, warm_r.output);
}

// #4545 hole 2 warm==cold(byte-identity 가드): CJS provider(pd.cjs)를 default-import 하는
// interop 소비자(cons.mjs → `__toESM(require_pd(), 1).default`)가 있고, 무관 모듈(other.mjs)만
// body-only 편집해 warm rebuild 하면 interop-bearing 소비자가 compiled_cache 재사용되며 warm==cold.
// (⚠️ hole 2 의 first-importer interop 결정은 cross-chunk materialize=emitChunks(비-cache) 또는
//  entry finalExports=entry 가 곧 자기 first-importer 라, compiled_cache emit-byte 로는 재현 불가.
//  before/after 는 fp-unit `reuse #4545 hole 2`(linker_test.zig)가 담당 — 여긴 interop 소비자가
//  새 fp 입력으로 spurious 하게 달라지지 않는지 보장하는 회귀 가드.)
test "reuse #4545 hole 2: CJS default-interop 소비자 warm==cold (byte-identity)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // ⚠️ `exports.x` 로 `can_skip_cjs_default_interop` 를 끈다 — 순수 `module.exports =`
    // 형태는 `require_pd()` 로 축약돼 아래 interop 가드가 공허해진다.
    try writeFile(tmp.dir, "pd.cjs", "exports.named = 1;\nmodule.exports = function(){ return 7; };\n");
    try writeFile(tmp.dir, "cons.mjs", "import pd from './pd.cjs';\nexport const cv = pd();\n");
    try writeFile(tmp.dir, "other.mjs", "export const o = 1;\n");
    try writeFile(tmp.dir, "index.mjs",
        \\import { cv } from './cons.mjs';
        \\import { o } from './other.mjs';
        \\console.log(cv, o);
        \\
    );
    const entry = try absPath(&tmp, "index.mjs");
    defer alloc.free(entry);
    var store = module_store.PersistentModuleStore.init(alloc);
    defer store.deinit();
    var cc = CompiledOutputCache.init(alloc);
    defer cc.deinit();
    const base_opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = false,
        .module_store = &store,
        .compiled_cache = &cc,
    });
    for (0..2) |_| {
        var b = Bundler.init(alloc, base_opts);
        var r = try b.bundle(std.testing.io);
        try std.testing.expect(!r.hasErrors());
        r.deinit(alloc);
        b.deinit();
    }
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    // other.mjs 만 body-only 편집 → cons.mjs(interop-bearing)는 재사용. warm==cold.
    try writeFile(tmp.dir, "other.mjs", "export const o = 2;\n");
    const other_abs = try absPath(&tmp, "other.mjs");
    defer alloc.free(other_abs);
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(alloc);
    try touched.put(alloc, other_abs, {});
    var warm_opts = base_opts;
    warm_opts.changed_files = &touched;
    var warm = Bundler.init(alloc, warm_opts);
    var warm_r = try warm.bundle(std.testing.io);
    defer warm_r.deinit(alloc);
    defer warm.deinit();
    try std.testing.expect(!warm_r.hasErrors());
    // interop 형태가 실제로 emit 됐는지 확인(가드가 빈 케이스를 지키지 않도록).
    try std.testing.expect(std.mem.indexOf(u8, warm_r.output, "__toESM(require_pd(), 1)") != null);
    var cold = Bundler.init(alloc, .{ .entry_points = &.{entry}, .dev_mode = false });
    var cold_r = try cold.bundle(std.testing.io);
    defer cold_r.deinit(alloc);
    defer cold.deinit();
    try std.testing.expect(!cold_r.hasErrors());
    try std.testing.expectEqualStrings(cold_r.output, warm_r.output);
}

// #4545 hole 3 warm==cold: `import * as ns` 소비자(c.ts, ns 를 값으로 사용 → shared ns var `t_ns`)가
// 있고, warm 에서 동명-base 모듈(sub/t.ts)을 추가하면 t 의 shared ns var 이름이 전-모듈 collision
// rank 로 `t_ns`→`t_ns_2` 로 바뀐다. c.ts 는 불변이라 이 이름 변화를 fp 로 못 잡으면 stale(옛 `t_ns`
// 참조 → 새 preamble `t_ns_2` 와 불일치). sharedNsVarNameHash 가 t.local fp→deep fold→c invalidation.
test "reuse #4545 hole 3: shared-ns 충돌 rank 변화 후 소비자 warm==cold" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "t.ts", "export function a(){ return 'A'; }\n");
    try writeFile(tmp.dir, "c.ts",
        \\import * as ns from './t';
        \\export const keys = Object.keys(ns).join(',');
        \\
    );
    try writeFile(tmp.dir, "index.ts", "import { keys } from './c';\nconsole.log(keys);\n");
    // sub/t.ts(base "t") 는 warm 편집에서 import 되어 collision 을 만든다.
    try writeFile(tmp.dir, "sub/t.ts", "export const z = 9;\n");
    const entry = try absPath(&tmp, "index.ts");
    defer alloc.free(entry);
    var store = module_store.PersistentModuleStore.init(alloc);
    defer store.deinit();
    var cc = CompiledOutputCache.init(alloc);
    defer cc.deinit();
    const base_opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = false,
        .module_store = &store,
        .compiled_cache = &cc,
    });
    for (0..2) |_| {
        var b = Bundler.init(alloc, base_opts);
        var r = try b.bundle(std.testing.io);
        try std.testing.expect(!r.hasErrors());
        r.deinit(alloc);
        b.deinit();
    }
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    // index.ts 만 편집: sub/t.ts import 추가 → 동명-base collision → t 의 ns var 이름 flip. c.ts 불변.
    try writeFile(tmp.dir, "index.ts",
        \\import { keys } from './c';
        \\import { z } from './sub/t';
        \\console.log(keys, z);
        \\
    );
    const idx_abs = try absPath(&tmp, "index.ts");
    defer alloc.free(idx_abs);
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(alloc);
    try touched.put(alloc, idx_abs, {});
    var warm_opts = base_opts;
    warm_opts.changed_files = &touched;
    var warm = Bundler.init(alloc, warm_opts);
    var warm_r = try warm.bundle(std.testing.io);
    defer warm_r.deinit(alloc);
    defer warm.deinit();
    try std.testing.expect(!warm_r.hasErrors());
    var cold = Bundler.init(alloc, .{ .entry_points = &.{entry}, .dev_mode = false });
    var cold_r = try cold.bundle(std.testing.io);
    defer cold_r.deinit(alloc);
    defer cold.deinit();
    try std.testing.expect(!cold_r.hasErrors());
    // (code-review [3]) mechanism-presence 가드: rank-flip 결과인 `t_ns_2`(rank 1) 가 실제 소비자
    // 출력에 등장함을 확인 — inline ns object 등으로 바뀌어 shared-ns var 이 사라지면 이 warm==cold
    // 가 vacuous 로 통과하는 것을 막는다.
    try std.testing.expect(std.mem.indexOf(u8, cold_r.output, "t_ns_2") != null);
    try std.testing.expect(std.mem.indexOf(u8, warm_r.output, "t_ns_2") != null);
    try std.testing.expectEqualStrings(cold_r.output, warm_r.output);
}

// #4535 [Merkle]: star re-export barrel(`export *`). origin(x.js)이 심볼 rename 하면 deep-fold 가
// barrel 의 deep fp 에 x 의 local fp 를 접어 barrel/main 을 miss 시킨다(single-hop 은 export*=chain
// null 이라 못 잡아 ReferenceError 였음). compiled_cache ON + dev OFF.
test "reuse #4535: star re-export barrel origin rename warm==cold" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "x.js", "export function foo(){ return 'F'; }");
    try writeFile(tmp.dir, "barrel.js", "export * from './x.js';");
    try writeFile(tmp.dir, "main.js", "import { foo } from './barrel.js';\nconsole.log(foo());\n");
    const entry = try absPath(&tmp, "main.js");
    defer std.testing.allocator.free(entry);
    var store = module_store.PersistentModuleStore.init(std.testing.allocator);
    defer store.deinit();
    var cc = CompiledOutputCache.init(std.testing.allocator);
    defer cc.deinit();
    const base_opts = @as(@import("../composition.zig").BundleOptions, .{ .entry_points = &.{entry}, .dev_mode = false, .module_store = &store, .compiled_cache = &cc });
    for (0..2) |_| {
        var b = Bundler.init(std.testing.allocator, base_opts);
        var r = try b.bundle(std.testing.io);
        try std.testing.expect(!r.hasErrors());
        r.deinit(std.testing.allocator);
        b.deinit();
    }
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "x.js", "function fooImpl(){ return 'F2'; }\nexport { fooImpl as foo };");
    const x_abs = try absPath(&tmp, "x.js");
    defer std.testing.allocator.free(x_abs);
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(std.testing.allocator);
    try touched.put(std.testing.allocator, x_abs, {});
    var warm_opts = base_opts;
    warm_opts.changed_files = &touched;
    var warm = Bundler.init(std.testing.allocator, warm_opts);
    var warm_r = try warm.bundle(std.testing.io);
    defer warm_r.deinit(std.testing.allocator);
    defer warm.deinit();
    try std.testing.expect(!warm_r.hasErrors());
    var cold = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .dev_mode = false });
    var cold_r = try cold.bundle(std.testing.io);
    defer cold_r.deinit(std.testing.allocator);
    defer cold.deinit();
    try std.testing.expect(!cold_r.hasErrors());
    try std.testing.expectEqualStrings(cold_r.output, warm_r.output);
}

// #4665 적대적 검증: package.json 의 `"type"` 이 바뀌면 **소스가 그대로여도** interop 이
// 달라져야 한다. 증분 경로는 source/mtime 이 불변이면 모듈을 다시 파싱하지 않으므로,
// `def_format` 이 persisted store 에서 stale 하게 되살아나면 출력이 틀린 채 굳는다.
//
// (Zig 초보자 설명) `module_store` 는 파싱 결과를, `compiled_cache` 는 방출 바이트를 빌드
// 사이에 재사용한다. 둘 다 "입력이 안 바뀌었으면 재사용" 인데, 여기서 입력은 소스 파일만이
// 아니다 — package.json 의 `"type"` 도 방출을 바꾸는 입력이다.
test "#4665: package.json type 변경은 소스 불변이어도 interop 을 바꾼다 (증분)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "package.json", "{\"name\":\"app\"}");
    try writeFile(tmp.dir, "dep.cjs",
        \\Object.defineProperty(exports, '__esModule', { value: true });
        \\exports.default = function f() { return 'FN'; };
        \\
    );
    try writeFile(tmp.dir, "index.js", "import d from './dep.cjs';\nconsole.log(d);\n");
    const entry = try absPath(&tmp, "index.js");
    defer alloc.free(entry);

    var store = module_store.PersistentModuleStore.init(alloc);
    defer store.deinit();
    var cc = CompiledOutputCache.init(alloc);
    defer cc.deinit();
    const base_opts = @as(@import("../composition.zig").BundleOptions, .{
        .entry_points = &.{entry},
        .dev_mode = false,
        .module_store = &store,
        .compiled_cache = &cc,
    });

    // 1) type 없음 → Babel interop
    {
        var b = Bundler.init(alloc, base_opts);
        defer b.deinit();
        var r = try b.bundle(std.testing.io);
        defer r.deinit(alloc);
        try std.testing.expect(!r.hasErrors());
        try std.testing.expect(std.mem.indexOf(u8, r.output, "__toESM(require_dep())") != null);
    }

    // 2) package.json 만 바꾼다 — 소스 파일은 그대로.
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "package.json", "{\"name\":\"app\",\"type\":\"module\"}");

    // 3) 같은 store/cache 로 재빌드 → Node interop 이어야 한다.
    {
        var b = Bundler.init(alloc, base_opts);
        defer b.deinit();
        var r = try b.bundle(std.testing.io);
        defer r.deinit(alloc);
        try std.testing.expect(!r.hasErrors());
        try std.testing.expect(std.mem.indexOf(u8, r.output, "__toESM(require_dep(), 1)") != null);
    }
}

test "foreign import identity provider export removal warm matches cold" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "dep.ts", "export const value = 7;");
    try writeFile(tmp.dir, "entry.ts", "import { value } from './dep'; console.log(value);");
    const entry = try absPath(&tmp, "entry.ts");
    defer alloc.free(entry);
    const dep = try absPath(&tmp, "dep.ts");
    defer alloc.free(dep);
    var rc = Bundler.initResolveCacheFromOptions(alloc, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer rc.deinit();
    var graph = ModuleGraph_t.init(alloc, &rc);
    defer graph.deinit();
    var store = module_store.PersistentModuleStore.init(alloc);
    defer store.deinit();
    const initial_options: @import("../composition.zig").BundleOptions = .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .shim_missing_exports = true,
    };
    {
        var first = Bundler.initWithGraph(alloc, initial_options, &rc, &graph);
        defer first.deinit();
        var result = try first.bundle(std.testing.io);
        defer result.deinit(alloc);
        try std.testing.expect(!result.hasErrors());
        const importer = graph.getModule(graph.path_to_module.get(entry) orelse return error.MissingWarmImportEntry) orelse return error.MissingWarmImportEntry;
        try std.testing.expectEqual(@as(usize, 1), importer.import_bindings.len);
        try std.testing.expect(importer.import_bindings[0].symbol.isValid());
    }
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "dep.ts", "export const replacement = 9;");
    var changed: std.StringHashMapUnmanaged(void) = .empty;
    defer changed.deinit(alloc);
    try changed.put(alloc, dep, {});
    var warm_options = initial_options;
    warm_options.module_store = &store;
    warm_options.changed_files = &changed;
    warm_options.preserve_topology = true;
    var warm = Bundler.initWithGraph(alloc, warm_options, &rc, &graph);
    defer warm.deinit();
    var warm_result = try warm.bundle(std.testing.io);
    defer warm_result.deinit(alloc);
    try std.testing.expect(!warm_result.hasErrors());
    try std.testing.expect(graph.topology_preserved_hits > 0);

    var cold_rc = Bundler.initResolveCacheFromOptions(alloc, .{ .entry_points = &.{entry}, .dev_mode = true });
    defer cold_rc.deinit();
    var cold_graph = ModuleGraph_t.init(alloc, &cold_rc);
    defer cold_graph.deinit();
    var cold = Bundler.initWithGraph(alloc, initial_options, &cold_rc, &cold_graph);
    defer cold.deinit();
    var cold_result = try cold.bundle(std.testing.io);
    defer cold_result.deinit(alloc);
    try std.testing.expect(!cold_result.hasErrors());
    try std.testing.expectEqualStrings(cold_result.output, warm_result.output);
    const warm_importer = graph.getModule(graph.path_to_module.get(entry) orelse return error.MissingWarmImportEntry) orelse return error.MissingWarmImportEntry;
    const cold_importer = cold_graph.getModule(cold_graph.path_to_module.get(entry) orelse return error.MissingColdImportEntry) orelse return error.MissingColdImportEntry;
    try std.testing.expect(!cold_importer.import_bindings[0].symbol.isValid());
    try std.testing.expect(!warm_importer.import_bindings[0].symbol.isValid());
}

test "reuse owner token HMR reparsing adopts the new owner while untouched semantic owners survive" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "import { collision } from './dep'; const decoy = 2; console.log(collision, decoy);");
    try writeFile(tmp.dir, "dep.ts", "export const collision = 1;");
    const entry = try absPath(&tmp, "entry.ts");
    defer alloc.free(entry);
    const dep = try absPath(&tmp, "dep.ts");
    defer alloc.free(dep);
    var ib = IncrementalBundler.init(alloc, .{ .entry_points = &.{entry}, .dev_mode = true, .collect_module_codes = true });
    ib.enable_persistence = true;
    defer ib.deinit();
    {
        const initial = try rebuildPage(&ib, std.testing.io, null);
        switch (initial) {
            .success => |s| BundleResult.ModuleDevCode.freeAll(s.changed_modules, alloc),
            else => return error.TestUnexpectedResult,
        }
    }
    const graph = &ib.persistent_graph.?;
    const dep_index = graph.path_to_module.get(dep).?;
    const entry_index = graph.path_to_module.get(entry).?;
    const dep_token = ib.preserved_renames.?.fingerprint[@backingInt(dep_index)].owner_token.?;
    const entry_token = ib.preserved_renames.?.fingerprint[@backingInt(entry_index)].owner_token.?;
    try std.testing.expect(dep_token != .unassigned and entry_token != .unassigned);
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "dep.ts", "export const collision = 7;");
    var changed: std.StringHashMapUnmanaged(void) = .empty;
    defer changed.deinit(alloc);
    try changed.put(alloc, dep, {});
    const rebuilt = try rebuildPage(&ib, std.testing.io, &changed);
    switch (rebuilt) {
        .success => |s| {
            defer BundleResult.ModuleDevCode.freeAll(s.changed_modules, alloc);
            try std.testing.expect(!s.graph_changed);
            try std.testing.expect(s.changed_modules.len > 0);
        },
        else => return error.TestUnexpectedResult,
    }
    // The edit kept every symbol, so the snapshot's names stay and only the
    // reparsed module's entry moves to its new owner.
    try std.testing.expect(ib.preserved_renames.?.fingerprint[@backingInt(dep_index)].owner_token.? != dep_token);
    try std.testing.expectEqual(entry_token, ib.preserved_renames.?.fingerprint[@backingInt(entry_index)].owner_token.?);
}

fn expect4545ModuleRuntime(tmp: *std.testing.TmpDir, name: []const u8, source: []const u8, expected: []const u8) !void {
    try writeFile(tmp.dir, name, source);
    const path = try absPath(tmp, name);
    defer std.testing.allocator.free(path);
    const result = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", path } });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0)
        std.debug.print("SCC warm/cold runtime failed: {s}\n", .{result.stderr});
    try std.testing.expect(result.term == .exited and result.term.exited == 0);
    try std.testing.expectEqualStrings("", result.stderr);
    try std.testing.expectEqualStrings(expected, result.stdout);
}

test "reuse #4545: cyclic re-export leaf edit warm equals cold and executes the new value" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.mjs", "import './a.mjs'; import {run} from './x.mjs'; console.log(run());\n");
    try writeFile(tmp.dir, "a.mjs", "export * from './b.mjs'; export * from './e.mjs';\n");
    try writeFile(tmp.dir, "b.mjs", "export * from './a.mjs';\n");
    const x_source = "import {value} from './b.mjs'; export function run(){return value;}\n";
    try writeFile(tmp.dir, "x.mjs", x_source);
    try writeFile(tmp.dir, "e.mjs", "export const value=41;\n");
    const entry = try absPath(&tmp, "entry.mjs");
    defer allocator.free(entry);
    const x_path = try absPath(&tmp, "x.mjs");
    defer allocator.free(x_path);
    const e_path = try absPath(&tmp, "e.mjs");
    defer allocator.free(e_path);
    const x_mtime = try @import("../domain/graph/build_flow.zig").getMtime(@import("test_helpers.zig").filesystem, std.testing.io, x_path);
    try expect4545ModuleRuntime(&tmp, "observed-native.mjs", "import './entry.mjs';\n", "41\n");
    var store = module_store.PersistentModuleStore.init(allocator);
    defer store.deinit();
    var cache = CompiledOutputCache.init(allocator);
    defer cache.deinit();
    const options: @import("../composition.zig").BundleOptions = .{
        .entry_points = &.{entry},
        .format = .esm,
        .dev_mode = false,
        .module_store = &store,
        .compiled_cache = &cache,
    };
    for (0..2) |_| {
        var bundler = Bundler.init(allocator, options);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(allocator);
        try std.testing.expect(!result.hasErrors());
        try expect4545ModuleRuntime(&tmp, "observed-before.mjs", result.output, "41\n");
    }
    const old_x_key = (cache.peekEntry(x_path) orelse return error.MissingCyclicConsumerCacheEntry).input_hash;
    try std.testing.expect(cache.hits > 0);
    std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    try writeFile(tmp.dir, "e.mjs", "export const value=42;\n");
    try expect4545ModuleRuntime(&tmp, "observed-native.mjs", "import './entry.mjs';\n", "42\n");
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    defer touched.deinit(allocator);
    try touched.put(allocator, e_path, {});
    var warm_options = options;
    warm_options.changed_files = &touched;
    var warm = Bundler.init(allocator, warm_options);
    defer warm.deinit();
    const warm_result = try warm.bundle(std.testing.io);
    defer warm_result.deinit(allocator);
    try std.testing.expect(!warm_result.hasErrors());
    const new_x_key = (cache.peekEntry(x_path) orelse return error.MissingCyclicConsumerCacheEntry).input_hash;
    try std.testing.expect(old_x_key != new_x_key);
    try std.testing.expectEqual(x_mtime, try @import("../domain/graph/build_flow.zig").getMtime(@import("test_helpers.zig").filesystem, std.testing.io, x_path));
    const actual_x = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, x_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(actual_x);
    try std.testing.expectEqualStrings(x_source, actual_x);
    var cold = Bundler.init(allocator, .{ .entry_points = &.{entry}, .format = .esm, .dev_mode = false });
    defer cold.deinit();
    const cold_result = try cold.bundle(std.testing.io);
    defer cold_result.deinit(allocator);
    try std.testing.expect(!cold_result.hasErrors());
    try std.testing.expectEqualStrings(cold_result.output, warm_result.output);
    try expect4545ModuleRuntime(&tmp, "observed-warm.mjs", warm_result.output, "42\n");
    try expect4545ModuleRuntime(&tmp, "observed-cold.mjs", cold_result.output, "42\n");
}

test "creating a file an import is waiting for repairs the build" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js", "import { mark } from './late'; console.log(mark);");
    const entry = try absPath(&tmp, "entry.js");
    defer allocator.free(entry);
    var ib = IncrementalBundler.init(allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .collect_module_codes = true });
    defer ib.deinit();
    switch (try rebuildPage(&ib, std.testing.io, null)) {
        .build_error => |json| allocator.free(json),
        else => return error.ExpectedUnresolvedImport,
    }

    try writeFile(tmp.dir, "late.js", "export const mark = 'ARRIVED';");
    const late = try absPath(&tmp, "late.js");
    defer allocator.free(late);
    try std.testing.expect(@import("../../util/string_list.zig").contains(ib.last_paths orelse return error.MissingFailedPaths, late));
    var changed: std.StringHashMapUnmanaged(void) = .empty;
    defer changed.deinit(allocator);
    try changed.put(allocator, late, {});
    switch (try rebuildPage(&ib, std.testing.io, &changed)) {
        .success => |result| {
            defer freeChanged(result.changed_modules);
            try std.testing.expect(result.graph_changed);
        },
        .build_error => |json| {
            defer allocator.free(json);
            return error.UnexpectedDiagnostic;
        },
        .fatal => return error.UnexpectedFatal,
    }
}

test "auxiliary-only edits trigger reload and a missing input stays observable until repair" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js", "console.log(globalThis.marker);");
    const entry = try absPath(&tmp, "entry.js");
    defer allocator.free(entry);
    const polyfill = try absPath(&tmp, "init.js");
    defer allocator.free(polyfill);
    var ib = IncrementalBundler.init(allocator, .{
        .entry_points = &.{entry},
        .polyfills = &.{polyfill},
        .dev_mode = true,
        .collect_module_codes = true,
    });
    defer ib.deinit();
    const failed = try rebuildPage(&ib, std.testing.io, null);
    switch (failed) {
        .build_error => |json| {
            defer allocator.free(json);
            try std.testing.expect(std.mem.indexOf(u8, json, "init.js") != null);
            try std.testing.expect(@import("../../util/string_list.zig").contains(ib.last_paths orelse return error.MissingFailedPaths, polyfill));
        },
        else => return error.ExpectedMissingPolyfill,
    }
    var changed: std.StringHashMapUnmanaged(void) = .empty;
    defer changed.deinit(allocator);
    try changed.put(allocator, polyfill, {});
    for ([_][]const u8{ "globalThis.marker=1;", "globalThis.marker=2;" }) |source| {
        try writeFile(tmp.dir, "init.js", source);
        switch (try rebuildPage(&ib, std.testing.io, &changed)) {
            .success => |result| {
                defer freeChanged(result.changed_modules);
                try std.testing.expect(result.graph_changed);
            },
            .build_error => |message| {
                defer allocator.free(message);
                return error.UnexpectedDiagnostic;
            },
            .fatal => return error.UnexpectedFatal,
        }
    }
}

test "an edit of an imported stylesheet does not start over" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js", "import './outer.css';");
    try writeFile(tmp.dir, "outer.css", "@import './inner.css';\n.outer { color: red }");
    try writeFile(tmp.dir, "inner.css", ".inner { color: red }");
    const entry = try absPath(&tmp, "entry.js");
    defer allocator.free(entry);
    const inner = try absPath(&tmp, "inner.css");
    defer allocator.free(inner);
    var ib = IncrementalBundler.init(allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .collect_module_codes = true });
    defer ib.deinit();
    switch (try rebuildPage(&ib, std.testing.io, null)) {
        .success => |result| freeChanged(result.changed_modules),
        else => return error.UnexpectedFailure,
    }
    var changed: std.StringHashMapUnmanaged(void) = .empty;
    defer changed.deinit(allocator);
    try changed.put(allocator, inner, {});
    try writeFile(tmp.dir, "inner.css", ".inner { color: green; margin: 0 }");
    switch (try rebuildPage(&ib, std.testing.io, &changed)) {
        .success => |result| {
            defer freeChanged(result.changed_modules);
            try std.testing.expect(!result.graph_changed);
        },
        else => return error.UnexpectedFailure,
    }
    // The import is resolved again, instead of reading a module that is gone.
    try tmp.dir.deleteFile(std.testing.io, "inner.css");
    var result = try ib.build(std.testing.io, .{ .changed_files = &changed, .changed_paths = &.{inner} });
    defer result.deinit(allocator);
    for (result.getDiagnostics()) |diagnostic| if (diagnostic.severity == .@"error") try std.testing.expectEqual(.unresolved_import, diagnostic.code);
    for (result.css_module_paths) |path| try std.testing.expect(!std.mem.eql(u8, path, inner));
}

// React Native dev builds lower let/const, so reads across an import cycle are checked and
// wrapped while linking. Those edits live in modules the next rebuild keeps.
fn nativeDevOptions(entry: []const []const u8) @import("../composition.zig").BundleOptions {
    return .{
        .entry_points = entry,
        .dev_mode = true,
        .platform = .react_native,
        .format = .iife,
        .strict_execution_order = true,
        .configurable_exports = true,
        .entry_error_guard = true,
        .unsupported = @import("../../transformer/compat.zig").fromESTarget(.es5),
    };
}

test "a kept graph accepts the code its last link lowered" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.js",
        \\import { B, late } from './b';
        \\export class A { b() { return B; } }
        \\export const useB = () => new B().name() + late;
        \\export default useB;
    );
    try writeFile(tmp.dir, "b.js",
        \\import useB, { A } from './a';
        \\export class B { name() { return typeof A + typeof useB; } }
        \\export let late = 1;
        \\export const lazy = () => import('./c');
    );
    try writeFile(tmp.dir, "c.js", "module.exports = { c: 1 };");
    try writeFile(tmp.dir, "index.js", "import './leaf';\nimport { useB } from './a';\nimport c from './c';\nconsole.log(useB(), c.c);");
    try writeFile(tmp.dir, "leaf.js", "globalThis.leaf = 1;");
    const entry = try absPath(&tmp, "index.js");
    defer allocator.free(entry);
    const options = nativeDevOptions(&.{entry});
    var rc = Bundler.initResolveCacheFromOptions(allocator, options);
    defer rc.deinit();
    var store = module_store.PersistentModuleStore.init(allocator);
    defer store.deinit();
    var graph = ModuleGraph_t.init(allocator, &rc);
    defer graph.deinit();
    {
        var first = Bundler.initWithGraph(allocator, options, &rc, &graph);
        defer first.deinit();
        var result = try first.bundle(std.testing.io);
        defer result.deinit(allocator);
        try std.testing.expect(!result.hasErrors());
    }
    const edits = [_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "leaf.js", .source = "globalThis.leaf = 2;" },
        .{ .name = "index.js", .source = "import './leaf';\nimport { useB } from './a';\nimport c from './c';\nconsole.log(useB(), c.c, 'edited');" },
        .{ .name = "index.js", .source = "import './leaf';\nimport { useB } from './a';\nimport c from './c';\nconsole.log(useB(), c.c, 'again');" },
        .{ .name = "b.js", .source =
        \\import useB, { A } from './a';
        \\export class B { name() { return typeof A + typeof useB + 'edited'; } }
        \\export let late = 2;
        \\export const lazy = () => import('./c');
        },
    };
    for (edits) |edit| {
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        try writeFile(tmp.dir, edit.name, edit.source);
        const path = try absPath(&tmp, edit.name);
        defer allocator.free(path);
        var touched: std.StringHashMapUnmanaged(void) = .empty;
        defer touched.deinit(allocator);
        try touched.put(allocator, path, {});
        const hits = graph.topology_preserved_hits;
        var warm = options;
        warm.module_store = &store;
        warm.changed_files = &touched;
        warm.preserve_topology = true;
        var bundler = Bundler.initWithGraph(allocator, warm, &rc, &graph);
        defer bundler.deinit();
        var kept = try bundler.bundle(std.testing.io);
        defer kept.deinit(allocator);
        try std.testing.expect(!kept.hasErrors());
        try std.testing.expectEqual(hits + 1, graph.topology_preserved_hits);
        var fresh = Bundler.init(allocator, options);
        defer fresh.deinit();
        var expected = try fresh.bundle(std.testing.io);
        defer expected.deinit(allocator);
        try std.testing.expectEqualStrings(expected.output, kept.output);
    }
}

test "live watch reuses names while preserving full output for a new tab" {
    const Session = @import("../composition.zig").incremental.IncrementalBundler;
    const helpers = @import("../tests/test_helpers.zig");
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const entry = try helpers.absPath(&tmp, "entry.js");
    defer t.allocator.free(entry);
    const path = try helpers.absPath(&tmp, "dep.js");
    defer t.allocator.free(path);
    try helpers.writeFile(tmp.dir, "entry.js", "import { value } from './dep.js'; const local = 'entry'; console.log(local,value);");
    const options: @import("../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .dev_mode = true, .collect_module_codes = false };
    var session = Session.initWatch(t.allocator, options, .live);
    defer session.deinit();
    var changes: std.StringHashMapUnmanaged(void) = .empty;
    defer changes.deinit(t.allocator);
    try changes.put(t.allocator, path, {});
    var old: ?*const anyopaque = null;
    for ([_][]const u8{
        "const local = 'BEFORE'; export const value = local;",
        "const local = 'AFTER_EDIT'; export const value = local;",
        "const other = 'AFTER_RENAME'; export const value = other;",
    }, 0..) |code, i| {
        try helpers.writeFile(tmp.dir, "dep.js", code);
        const result = try session.build(t.io, .{ .changed_files = &changes, .changed_paths = &.{path} });
        defer result.deinit(t.allocator);
        try t.expect(!result.hasErrors() and !result.module_delta);
        try t.expect(std.mem.indexOf(u8, result.output, "entry") != null);
        const now: *const anyopaque = session.preserved_renames.?.fingerprint.ptr;
        if (i == 1) try t.expect(old == now);
        if (i == 2) try t.expect(old != now);
        old = now;
        session.settle(&result, true);
        var fresh = Session.initWatch(t.allocator, options, .live);
        defer fresh.deinit();
        const cold = try fresh.build(t.io, .{});
        defer cold.deinit(t.allocator);
        try t.expectEqualStrings(cold.output, result.output);
    }
}

test "lazy watch reuses strict functions of unchanged modules and replaces edited declarations" {
    const Session = @import("../composition.zig").incremental.IncrementalBundler;
    const h = @import("../tests/test_helpers.zig");
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const entry = try h.absPath(&tmp, "entry.js");
    defer t.allocator.free(entry);
    const dep = try h.absPath(&tmp, "dep.js");
    defer t.allocator.free(dep);
    const route = try h.absPath(&tmp, "route.js");
    defer t.allocator.free(route);
    try h.writeFile(tmp.dir, "entry.js", "import './sloppy.cjs'; import('./route.js').then(m=>console.log(m.page));");
    try h.writeFile(tmp.dir, "sloppy.cjs", "module.exports=function(){return this}");
    try h.writeFile(tmp.dir, "dep.js", "export function read(v=1){return this || 'BEFORE' + v}");
    const options: @import("../composition.zig").BundleOptions = .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .format = .iife,
        .lazy_compilation = true,
        .code_splitting = true,
        .lazy_force_parse = &.{route},
    };
    var session = Session.initWatch(t.allocator, options, .live);
    defer session.deinit();
    var changes: std.StringHashMapUnmanaged(void) = .empty;
    defer changes.deinit(t.allocator);
    var symbols: ?*const anyopaque = null;
    for (0..6) |i| {
        var buffer: [150]u8 = undefined;
        const replacing = i == 4;
        if (replacing) {
            try h.writeFile(tmp.dir, "dep.js", "export function read(v=2){return this || 'AFTER' + v}");
        } else {
            try h.writeFile(tmp.dir, "route.js", try std.fmt.bufPrint(&buffer, "import {{ read }} from './dep.js';export const page = read({d});", .{i}));
        }
        const path = if (replacing) dep else route;
        changes.clearRetainingCapacity();
        try changes.put(t.allocator, path, {});
        const result = try session.build(t.io, .{ .changed_files = &changes, .changed_paths = &.{path} });
        defer result.deinit(t.allocator);
        try t.expect(!result.hasErrors());
        const graph = &session.persistent_graph.?;
        const module = graph.moduleAtMut(graph.path_to_module.get(dep).?).?;
        try t.expect(module.strict_dev_program != null);
        const now: *const anyopaque = module.semantic.?.symbol_ids.ptr;
        if (symbols != null and !replacing) try t.expect(symbols == now);
        symbols = now;
        var matches: usize = 0;
        for (result.outputs.?) |file| {
            if (std.mem.indexOf(u8, file.contents, if (i < 4) "BEFORE" else "AFTER") != null) matches += 1;
        }
        try t.expectEqual(@as(usize, 1), matches);
        session.settle(&result, true);
    }
}

fn expectSameLazyOutput(actual: BundleResult, expected: BundleResult) !void {
    const t = std.testing;
    const actual_seeds = actual.lazy_seed_paths orelse &.{};
    const expected_seeds = expected.lazy_seed_paths orelse &.{};
    // A fresh scan and a replay can visit the same dynamic target more than
    // once. The watch API publishes one seed per path. Compare both directions.
    for ([_][]const []const u8{ expected_seeds, actual_seeds }, [_][]const []const u8{ actual_seeds, expected_seeds }) |left, right| {
        for (left) |seed| {
            for (right) |path| {
                if (std.mem.eql(u8, path, seed)) break;
            } else return error.MissingSeed;
        }
    }
    try t.expectEqual(expected.outputs.?.len, actual.outputs.?.len);
    for (expected.outputs.?) |file| {
        for (actual.outputs.?) |other| {
            if (!std.mem.eql(u8, file.path, other.path)) continue;
            try t.expectEqualStrings(file.contents, other.contents);
            break;
        } else return error.MissingFile;
    }
    try t.expectEqual(expected.module_dev_codes.?.len, actual.module_dev_codes.?.len);
    for (expected.module_dev_codes.?) |code| {
        for (actual.module_dev_codes.?) |other| {
            if (!std.mem.eql(u8, code.id, other.id)) continue;
            try t.expectEqualStrings(code.code, other.code);
            break;
        } else return error.MissingModuleCode;
    }
}

test "lazy watch preserves a parsed route on body edits and rediscovers changed requests and dynamic edges" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const entry = try absPath(&tmp, "entry.js");
    defer a.free(entry);
    const route = try absPath(&tmp, "route.js");
    defer a.free(route);
    const other = try absPath(&tmp, "other.js");
    defer a.free(other);
    const nested = try absPath(&tmp, "nested.js");
    defer a.free(nested);
    try writeFile(tmp.dir, "entry.js", "import('./route.js').then(m=>m.show()); import('./other.js');");
    try writeFile(tmp.dir, "route.js", "import { value } from './dep.ts'; export function show(){ console.log(value) }");
    try writeFile(tmp.dir, "dep.ts", "export const value: number = 10;");
    try writeFile(tmp.dir, "other.js", "export const other = 'unrequested';");
    try writeFile(tmp.dir, "nested.js", "export const nested = 1;");
    const options: @import("../composition.zig").BundleOptions = .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .format = .iife,
        .lazy_compilation = true,
        .code_splitting = true,
        .collect_module_codes = true,
    };
    var session = IncrementalBundler.initWatch(a, options, .live);
    defer session.deinit();
    var changes: std.StringHashMapUnmanaged(void) = .empty;
    defer changes.deinit(a);
    const Change = struct {
        requested: []const []const u8,
        file: ?[]const u8 = null,
        source: []const u8 = "",
        hit: bool = false,
        broken: bool = false,
    };
    // The host may recycle both the slice headers and the path bytes.
    var storage: [2][std.fs.max_path_bytes]u8 = undefined;
    var paths: [2][]const u8 = undefined;
    for ([_]Change{
        .{ .requested = &.{} },
        .{ .requested = &.{route} },
        .{ .requested = &.{route}, .file = "dep.ts", .source = "export const value: number = 11;", .hit = true },
        .{ .requested = &.{route}, .hit = true },
        .{ .requested = &.{route}, .file = "other.js", .source = "export const other = 'still deferred';" },
        .{ .requested = &.{ route, other }, .file = "dep.ts", .source = "export const value: number = 12;" },
        .{ .requested = &.{ route, other }, .file = "route.js", .source = "import { value } from './dep.ts'; export function show(){ console.log(value + 1) }", .hit = true },
        .{ .requested = &.{ route, route } },
        .{ .requested = &.{ route, route }, .file = "route.js", .source = "export function show(){ return import('./nested.js') }" },
        .{ .requested = &.{ route, route }, .file = "route.js", .source = "export function show(){ return import('./nested.js').then(m=>m.nested) }" },
        .{ .requested = &.{ route, nested } },
        .{ .requested = &.{ route, nested }, .file = "nested.js", .source = "export const nested = 2;", .hit = true },
        .{ .requested = &.{ route, nested }, .file = "nested.js", .source = "import {value} from './dep.ts'; export const nested = value;" },
        .{ .requested = &.{ route, nested }, .file = "nested.js", .source = "import {value} from './dep.ts'; export const nested = value + 1;", .hit = true },
        .{ .requested = &.{ route, nested }, .file = "nested.js", .source = "export const nested = ;", .broken = true },
        .{ .requested = &.{ route, nested }, .file = "nested.js", .source = "export const nested = 3;" },
        .{ .requested = &.{ route, nested }, .file = "nested.js", .source = "export const nested = 4;", .hit = true },
    }) |step| {
        const requested = paths[0..step.requested.len];
        for (requested, step.requested, 0..) |*target, src, i| {
            @memcpy(storage[i][0..src.len], src);
            target.* = storage[i][0..src.len];
        }
        changes.clearRetainingCapacity();
        const path = if (step.file) |file| try absPath(&tmp, file) else null;
        defer if (path) |p| a.free(p);
        if (path) |p| {
            try writeFile(tmp.dir, step.file.?, step.source);
            try changes.put(a, p, {});
        }
        const before = if (session.needs_full_rebuild) 0 else session.persistent_graph.?.topology_preserved_hits;
        const result = try session.build(t.io, .{ .changed_files = &changes, .lazy_force_parse = requested });
        defer result.deinit(a);
        try t.expectEqual(step.broken, result.hasErrors());
        if (step.broken) {
            session.settle(null, false);
            try t.expect(session.needs_full_rebuild and session.last_lazy_requests == null);
            continue;
        }
        const delivery = try session.deliver(&result, .{ .reparsed_only = true });
        defer delivery.deinit(a);
        session.settle(&result, true);

        var fresh = IncrementalBundler.initWatch(a, options, .live);
        defer fresh.deinit();
        const cold = try fresh.build(t.io, .{ .lazy_force_parse = requested });
        defer cold.deinit(a);
        try t.expect(!cold.hasErrors());
        errdefer std.debug.print("edit {s}, force {d}, preserve {}\n", .{ step.source, requested.len, step.hit });
        try expectSameLazyOutput(result, cold);
        try t.expectEqual(before + @intFromBool(step.hit), session.persistent_graph.?.topology_preserved_hits);
        if (step.hit) {
            try t.expect(!delivery.full and !delivery.other_modules);
            const updates: []const BundleResult.ModuleDevCode = delivery.updates orelse &.{};
            try t.expectEqual(changes.count(), updates.len);
            try t.expectEqual(changes.count(), result.reparsed_modules.?);
        }
    }
}

test "cached barrel replay drops obsolete namespace edges and restores them for later requests" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "package.json",
        \\{"type":"module","sideEffects":false}
    );
    try writeFile(tmp.dir, "all.js", "import { Widget, extra } from './index.js'; console.log(Widget(), extra.failure());");
    try writeFile(tmp.dir, "named.js", "import { Widget } from './index.js'; console.log(Widget());");
    try writeFile(tmp.dir, "index.js",
        \\export const local = 1;
        \\export * as extra from './syntax.js';
        \\export { Widget } from './impl.js';
    );
    try writeFile(tmp.dir, "impl.js",
        \\import { parse, generate } from './syntax.js';
        \\export function Widget() { return parse() + generate(); }
    );
    try writeFile(tmp.dir, "syntax.js",
        \\export { failure } from './failure.js';
        \\export { generate } from './generate.js';
        \\export { parse } from './parse.js';
    );
    try writeFile(tmp.dir, "failure.js", "import { parse } from './parse.js'; export function failure(){return parse()+100;}");
    try writeFile(tmp.dir, "parse.js", "export function parse(){return 3;}");
    try writeFile(tmp.dir, "generate.js", "export function generate(){return 4;}");

    var store = module_store.PersistentModuleStore.init(a);
    defer store.deinit();
    for ([_]bool{ true, false, true, false }, 0..) |all, step| {
        const entry = try absPath(&tmp, if (all) "all.js" else "named.js");
        defer a.free(entry);
        var cached = Bundler.init(a, .{ .entry_points = &.{entry}, .module_store = &store, .tree_shaking = true });
        defer cached.deinit();
        const result = try cached.bundle(std.testing.io);
        defer result.deinit(a);
        try std.testing.expect(!result.hasErrors());
        if (step > 0) {
            // A full cache hit has a zero count and no path allocation.
            const count = result.reparsed_modules orelse return error.NotIncremental;
            const paths = result.reparsed_paths orelse &.{};
            try std.testing.expectEqual(count, paths.len);
            for (paths) |path| {
                if (std.mem.endsWith(u8, path, "syntax.js")) return error.BarrelReparsed;
            }
        }
        var found = false;
        for (result.module_paths orelse return error.NoModulePaths) |path| {
            if (std.mem.endsWith(u8, path, "failure.js")) found = true;
        }
        try std.testing.expectEqual(all, found);
        var fresh = Bundler.init(a, .{ .entry_points = &.{entry}, .tree_shaking = true });
        defer fresh.deinit();
        const reference = try fresh.bundle(std.testing.io);
        defer reference.deinit(a);
        try std.testing.expect(!reference.hasErrors());
        try std.testing.expectEqualStrings(reference.output, result.output);
    }
}
