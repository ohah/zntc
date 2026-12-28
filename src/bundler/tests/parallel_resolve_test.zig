//! Names are requested from barrels while other files are still scanned, so the main thread resolves
//! imports next to the workers. `scripts/thread-sanitizer.mjs` shows what they share without a lock.
const std = @import("std");
const builtin = @import("builtin");
const composition = @import("../composition.zig");
const Bundler = composition.Bundler;
const BundleOptions = composition.BundleOptions;
const BundleResult = composition.BundleResult;
const IncrementalBundler = composition.incremental.IncrementalBundler;
const plugin_mod = @import("../ports/plugin.zig");
const test_helpers = @import("test_helpers.zig");

const leaves = 160;
const parts = 8;
const pages = 12;
const packages = 10;

/// Pages that `import()` opens and leaves that ask one barrel for names, which passes them on from
/// other barrels. Every fourth leaf is a CommonJS file, and the others need an installed package that
/// has another file for browsers.
fn writeProject(dir: std.Io.Dir, arena: std.mem.Allocator) !void {
    const print = std.fmt.allocPrint;
    var barrel: std.ArrayList(u8) = .empty;
    var part_text: [parts]std.ArrayList(u8) = @splat(.empty);
    for (0..leaves) |i| {
        const part = i % parts;
        const ending: []const u8 = if (i % 4 == 0) "cjs" else "js";
        try barrel.appendSlice(arena, try print(arena, "export {{ name{0d} }} from './part{1d}';\n", .{ i, part }));
        try part_text[part].appendSlice(arena, try print(arena, "export {{ name{0d} }} from './lib/leaf{0d}.{1s}';\n", .{ i, ending }));
        try test_helpers.writeFile(dir, try print(arena, "lib/leaf{d}.{s}", .{ i, ending }), if (i % 4 == 0) try print(arena,
            \\const next = require('./leaf{1d}.cjs');
            \\exports.name{0d} = () => [{0d}, typeof next];
        , .{ i, (i + 4) % leaves }) else try print(arena,
            \\import {{ name{1d} as far }} from '../index';
            \\import {{ name{2d} as near }} from '../part{3d}';
            \\import {{ host }} from 'package{4d}';
            \\export const name{0d} = () => [{0d}, typeof far, typeof near, host];
        , .{ i, (i * 7 + 3) % leaves, (i + parts) % leaves, part, i % packages }));
    }
    for (&part_text, 0..) |*text, part| {
        try text.appendSlice(arena, try print(arena, "export * from './extra{d}';\n", .{part}));
        try test_helpers.writeFile(dir, try print(arena, "part{d}.js", .{part}), text.items);
        try test_helpers.writeFile(dir, try print(arena, "extra{d}.js", .{part}), try print(arena, "export const extra{0d} = {0d};", .{part}));
    }
    for (0..packages) |i| {
        const folder = try print(arena, "node_modules/package{d}", .{i});
        try test_helpers.writeFile(dir, try print(arena, "{s}/package.json", .{folder}),
            \\{ "main": "lib/index.mjs", "browser": { "./lib/host.mjs": "./lib/browser.mjs" } }
        );
        try test_helpers.writeFile(dir, try print(arena, "{s}/lib/index.mjs", .{folder}), "export { host } from './host.mjs';");
        try test_helpers.writeFile(dir, try print(arena, "{s}/lib/host.mjs", .{folder}), try print(arena, "export const host = 'node {d}';", .{i}));
        try test_helpers.writeFile(dir, try print(arena, "{s}/lib/browser.mjs", .{folder}), try print(arena, "export const host = 'browser {d}';", .{i}));
    }
    var entry: std.ArrayList(u8) = .empty;
    try entry.appendSlice(arena, "import { name1, name2 } from './index'; console.log(name1(), name2());\n");
    for (0..pages) |i| {
        try entry.appendSlice(arena, try print(arena, "import('./page{0d}').then((page) => console.log(page.show()));\n", .{i}));
        try test_helpers.writeFile(dir, try print(arena, "page{d}.js", .{i}), try print(arena,
            \\import {{ name{0d}, name{1d} as other }} from './index';
            \\import * as part from './part{2d}';
            \\export const show = () => [name{0d}(), other(), Object.keys(part).length];
        , .{ i * 13 % leaves, (i * 11 + 5) % leaves, i % parts }));
    }
    try test_helpers.writeFile(dir, "package.json", "{\"sideEffects\":false}");
    try test_helpers.writeFile(dir, "index.js", barrel.items);
    try test_helpers.writeFile(dir, "main.js", entry.items);
}

/// The locks of the testing allocator would hide a race.
const allocator = if (builtin.sanitize_thread) std.heap.c_allocator else std.testing.allocator;

const Project = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    entry: []const u8,

    fn init() !Project {
        var self: Project = .{ .arena = .init(allocator), .tmp = std.testing.tmpDir(.{}), .entry = undefined };
        try writeProject(self.tmp.dir, self.arena.allocator());
        self.entry = try test_helpers.absPath(&self.tmp, "main.js");
        return self;
    }

    fn deinit(self: *Project) void {
        std.testing.allocator.free(self.entry);
        self.tmp.cleanup();
        self.arena.deinit();
    }

    /// All files of the output in one text.
    fn textOf(self: *Project, result: *const BundleResult) ![]const u8 {
        if (result.hasErrors()) {
            for (result.getDiagnostics()) |diagnostic| std.debug.print("{s}: {s}\n", .{ diagnostic.file_path, diagnostic.message });
            return error.BuildFailed;
        }
        var text: std.ArrayList(u8) = .empty;
        const arena = self.arena.allocator();
        try text.appendSlice(arena, result.output);
        for (result.outputs orelse &.{}) |file| {
            for ([_][]const u8{ "\n// ", file.path, "\n", file.contents }) |part| try text.appendSlice(arena, part);
        }
        return text.items;
    }

    fn build(self: *Project, base: BundleOptions, threads: u32) ![]const u8 {
        var options = base;
        options.max_threads = threads;
        var bundler = Bundler.init(allocator, options);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(allocator);
        return self.textOf(&result);
    }

    fn expectSameWithThreads(self: *Project, options: BundleOptions) !void {
        const expected = try self.build(options, 1);
        for (0..if (builtin.sanitize_thread) 4 else 1) |_|
            try std.testing.expectEqualStrings(expected, try self.build(options, 16));
    }
};

test "workers that scan while names are requested from barrels write what one thread writes" {
    var project = try Project.init();
    defer project.deinit();
    for ([_]BundleOptions{
        .{ .entry_points = &.{project.entry}, .platform = .node, .format = .iife, .tree_shaking = true, .scope_hoist = true },
        .{ .entry_points = &.{project.entry}, .platform = .node, .format = .cjs, .tree_shaking = true, .scope_hoist = true },
        .{ .entry_points = &.{project.entry}, .platform = .browser, .format = .esm, .tree_shaking = true, .scope_hoist = true, .code_splitting = true },
    }) |options| try project.expectSameWithThreads(options);
}

test "workers that share pending scans emit the same cyclic graph as a serial build" {
    var project = try Project.init();
    defer project.deinit();
    const Probe = struct {
        fn cores() ?usize {
            return 16;
        }
    };
    var options: BundleOptions = .{
        .entry_points = &.{project.entry},
        .platform = .browser,
        .format = .esm,
        .tree_shaking = true,
        .scope_hoist = true,
        .code_splitting = true,
    };
    options.runtime.cpuCountFn = Probe.cores;
    const expected = try project.build(options, 1);
    for ([_]usize{ 1, 3, 11 }) |workers| {
        options.runtime.shared_scan_workers = workers;
        try std.testing.expectEqualStrings(expected, try project.build(options, 0));
    }
}

/// Hooks that look at every import, every file and every text, and change a few.
const Hooks = struct {
    const HookContext = plugin_mod.HookContext;
    const plugins = [_]plugin_mod.Plugin{.{ .name = "looks-at-all", .resolveId = resolveId, .load = load, .transform = transform }};

    fn resolveId(_: ?*anyopaque, _: []const u8, _: ?[]const u8, _: std.mem.Allocator, _: *HookContext) plugin_mod.PluginError!?plugin_mod.ResolvedModule {
        return null;
    }

    fn load(_: ?*anyopaque, path: []const u8, arena: std.mem.Allocator, _: *HookContext) plugin_mod.PluginError!?plugin_mod.LoadResult {
        if (std.mem.indexOf(u8, path, "extra3") == null) return null;
        return .{ .contents = try arena.dupe(u8, "export const extra3 = 'loaded';") };
    }

    fn transform(_: ?*anyopaque, code: []const u8, id: []const u8, arena: std.mem.Allocator, _: *HookContext) plugin_mod.PluginError!?[]const u8 {
        if (std.mem.indexOf(u8, id, "page") == null) return null;
        return try std.mem.concat(arena, u8, &.{ code, "\nexport const transformed = true;" });
    }
};

test "workers that scan for React Native with a plugin write what one thread writes" {
    var project = try Project.init();
    defer project.deinit();
    for ([_]bool{ false, true }) |dev| try project.expectSameWithThreads(.{
        .entry_points = &.{project.entry},
        .platform = .react_native,
        .format = .iife,
        .tree_shaking = !dev,
        .scope_hoist = true,
        .dev_mode = dev,
        .strict_execution_order = true,
        .configurable_exports = true,
        .entry_error_guard = true,
        .plugins = &Hooks.plugins,
    });
}

test "workers that scan again after a save write what one thread writes" {
    var project = try Project.init();
    defer project.deinit();
    const options: BundleOptions = .{ .entry_points = &.{project.entry}, .platform = .browser, .format = .iife, .tree_shaking = true, .scope_hoist = true };
    var watched = options;
    watched.max_threads = 16;
    var session = IncrementalBundler.initWatch(allocator, watched, .disk);
    defer session.deinit();
    {
        var first = try session.build(std.testing.io, .{});
        defer first.deinit(allocator);
        try std.testing.expectEqualStrings(try project.build(options, 1), try project.textOf(&first));
        session.settle(&first, true);
    }
    for ([_][2][]const u8{
        .{ "page3.js", "import { name77, name78 } from './index'; export const show = () => [name77(), name78()];" },
        .{ "extra3.js", "export const extra3 = 'saved'; export { name5 as passed } from './part5';" },
        .{ "lib/leaf1.js", "import { name9 as far, name90 } from '../index'; export const name1 = () => [typeof far, name90()];" },
        .{ "main.js", "import * as all from './index'; console.log(Object.keys(all).length); import('./page3').then((page) => page.show());" },
        .{ "package.json", "{}" },
    }) |save| {
        std.testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
        try test_helpers.writeFile(project.tmp.dir, save[0], save[1]);
        const path = try test_helpers.absPath(&project.tmp, save[0]);
        defer std.testing.allocator.free(path);
        var changed: std.StringHashMapUnmanaged(void) = .empty;
        defer changed.deinit(allocator);
        try changed.put(allocator, path, {});
        var result = try session.build(std.testing.io, .{ .changed_files = &changed, .changed_paths = &.{path} });
        defer result.deinit(allocator);
        try std.testing.expectEqualStrings(try project.build(options, 1), try project.textOf(&result));
        session.settle(&result, true);
    }
}
