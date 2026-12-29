//! This tree has no representation on the host. Any accidental OS fallback
//! in resolution, loading, polyfills, workers or rebuilds must fail the test.
const std = @import("std");
const t = std.testing;
const rebuildPage = @import("test_helpers.zig").rebuildPage;
const fs = @import("../ports/filesystem.zig");
const api = @import("../composition.zig");
const Graph = @import("../domain/graph/graph.zig").ModuleGraph;
const Allocator = std.mem.Allocator;
const root = "/zntc-port-no-host";
const entry = root ++ "/main.js";

const Memory = struct {
    version: u8,
    listings: ?*std.atomic.Value(usize) = null,
    realpath_probe: ?*RealpathProbe = null,
    const RealpathProbe = struct {
        calls: std.atomic.Value(usize) = .init(0),
        directory: ?[]const u8 = null,
    };
    const names = [_][]const u8{ "main.js", "shared.js", "worker.js", "poly.js", "package.json", "dev.js" };

    fn contents(self: *const Memory, path: []const u8) fs.FsError![]const u8 {
        if (std.mem.eql(u8, path, entry)) return "import {tag} from './shared'; console.log(tag); new Worker(new URL('./worker.js', import.meta.url));";
        if (std.mem.eql(u8, path, root ++ "/worker.js")) return "import {tag} from './shared'; self.postMessage(tag);";
        if (std.mem.eql(u8, path, root ++ "/shared.js")) return if (self.version == 1) "export const tag='MEMORY_ONE';" else "export const tag='MEMORY_TWO';";
        if (std.mem.eql(u8, path, root ++ "/dev.js")) return "import {tag} from './shared'; console.log(tag);";
        if (std.mem.eql(u8, path, root ++ "/poly.js")) return "globalThis.MEMORY_POLY = 1;";
        if (std.mem.eql(u8, path, root ++ "/package.json")) return "{\"type\":\"module\"}";
        return error.NotFound;
    }
    pub fn statFile(self: *const Memory, _: std.Io, path: []const u8) fs.FsError!fs.FileStat {
        const dir = std.mem.eql(u8, path, root) or std.mem.eql(u8, path, "/");
        return .{ .is_dir = dir, .size = if (dir) 0 else (try self.contents(path)).len, .kind = if (dir) .directory else .file, .mtime = self.version };
    }
    pub fn access(self: *const Memory, io: std.Io, path: []const u8) fs.FsError!void {
        _ = try self.statFile(io, path);
    }
    pub fn realpath(self: *const Memory, io: std.Io, a: Allocator, path: []const u8) fs.FsError![]const u8 {
        if (self.realpath_probe) |probe| {
            _ = probe.calls.fetchAdd(1, .monotonic);
            if (!std.mem.eql(u8, path, root)) return error.NotFound;
            return a.dupe(u8, probe.directory orelse return error.IoError);
        }
        if (std.mem.eql(u8, path, ".")) return a.dupe(u8, root);
        try self.access(io, path);
        return a.dupe(u8, path);
    }
    pub fn readFile(self: *const Memory, _: std.Io, a: Allocator, path: []const u8, limit: usize) fs.FsError!fs.LoadedModule {
        const bytes = try self.contents(path);
        if (bytes.len >= limit) return error.IoError;
        return .{ .contents = try a.dupe(u8, bytes), .path = path };
    }
    pub fn readFileWithStat(self: *const Memory, io: std.Io, a: Allocator, path: []const u8, limit: usize) fs.FsError!fs.LoadedModuleWithStat {
        const stat = try self.statFile(io, path);
        return .{ .loaded = try self.readFile(io, a, path, limit +| 1), .stat = stat };
    }
    pub fn listDir(self: *const Memory, _: std.Io, a: Allocator, path: []const u8) fs.FsError![]fs.DirEntry {
        if (self.listings) |counter| _ = counter.fetchAdd(1, .monotonic);
        const top = std.mem.eql(u8, path, "/");
        if (!top and !std.mem.eql(u8, path, root)) return error.NotFound;
        const items = try a.alloc(fs.DirEntry, if (top) 1 else names.len);
        var filled: usize = 0;
        errdefer {
            for (items[0..filled]) |item| a.free(item.name);
            a.free(items);
        }
        for (items, 0..) |*item, i| {
            item.* = .{ .name = try a.dupe(u8, if (top) root[1..] else names[i]), .kind = if (top) .directory else .file };
            filled += 1;
        }
        return items;
    }
};

fn options(source: *const Memory) api.BundleOptions {
    return .{ .entry_points = &.{entry}, .format = .esm, .filesystem = fs.FileSystem.init(source), .polyfills = &.{root ++ "/poly.js"} };
}

test "filesystem port isolates identical paths through the resolver, graph, worker and inline polyfill" {
    const sources = [_]Memory{ .{ .version = 1 }, .{ .version = 2 } };
    for (&sources, [_][]const u8{ "MEMORY_ONE", "MEMORY_TWO" }) |*source, expected| {
        var b = api.Bundler.init(t.allocator, options(source));
        defer b.deinit();
        const result = try b.bundle(t.io);
        defer result.deinit(t.allocator);
        try t.expect(!result.hasErrors());
        try t.expect(std.mem.indexOf(u8, result.output, expected) != null);
        try t.expect(std.mem.indexOf(u8, result.output, "MEMORY_POLY") != null);
        const assets = result.asset_outputs orelse return error.MissingWorker;
        try t.expectEqual(1, assets.len);
        try t.expect(std.mem.indexOf(u8, assets[0].contents, expected) != null);
        try t.expect(std.mem.indexOf(u8, assets[0].contents, "MEMORY_POLY") != null);
        try t.expect(result.requiresFullReload(&.{root ++ "/worker.js"}));
    }
}

test "filesystem port rejects foreign resolver and graph before touching their state" {
    const first = Memory{ .version = 1 };
    const second = Memory{ .version = 2 };
    var rc = api.Bundler.initResolveCacheFromOptions(t.allocator, options(&first));
    defer rc.deinit();
    var b = api.Bundler.initWithResolveCache(t.allocator, options(&second), &rc);
    defer b.deinit();
    try t.expectError(error.FilesystemOwnerMismatch, b.bundle(t.io));

    var other = api.Bundler.initResolveCacheFromOptions(t.allocator, options(&first));
    defer other.deinit();
    var graph = Graph.init(t.allocator, &other);
    defer graph.deinit();
    var c = api.Bundler.initWithGraph(t.allocator, options(&first), &rc, &graph);
    defer c.deinit();
    try t.expectError(error.ResolveCacheOwnerMismatch, c.bundle(t.io));
    try t.expectEqual(0, graph.moduleCount());
}

test "filesystem port reads changed modules from the injected backend on a warm rebuild" {
    var source = Memory{ .version = 1 };
    var ib = api.incremental.IncrementalBundler.init(t.allocator, .{
        .entry_points = &.{root ++ "/dev.js"},
        .dev_mode = true,
        .collect_module_codes = true,
        .filesystem = fs.FileSystem.init(&source),
    });
    defer ib.deinit();
    for (1..3) |version| {
        source.version = @intCast(version);
        switch (try rebuildPage(&ib, t.io, null)) {
            .success => |r| {
                defer api.BundleResult.ModuleDevCode.freeAll(r.changed_modules, t.allocator);
                try t.expect(r.paths.len >= 2);
                if (version == 2) {
                    // The page starts over, so the new code is in its baseline and not an update.
                    try t.expect(r.graph_changed);
                    var it = ib.module_cache.valueIterator();
                    while (it.next()) |module| {
                        if (std.mem.indexOf(u8, module.code, "MEMORY_TWO") != null) break;
                    } else return error.MissingWarmUpdate;
                }
            },
            .build_error => |message| {
                defer t.allocator.free(message);
                std.debug.print("{s}\n", .{message});
                return error.UnexpectedBuildError;
            },
            .fatal => return error.UnexpectedFatal,
        }
    }
}

test "filesystem port rejects a partially replaced cache or graph even with the same resolver pointer" {
    const first = Memory{ .version = 1 };
    const second = Memory{ .version = 2 };
    const opts = options(&first);
    var rc = api.Bundler.initResolveCacheFromOptions(t.allocator, opts);
    defer rc.deinit();
    var graph = Graph.init(t.allocator, &rc);
    defer graph.deinit();
    for ([_]*fs.FileSystem{ &rc.dir_cache.filesystem, &rc.realpath_cache.filesystem, &rc.pkg_json_cache.filesystem, &graph.filesystem }) |slot| {
        slot.* = fs.FileSystem.init(&second);
        defer slot.* = opts.filesystem;
        var b = api.Bundler.initWithGraph(t.allocator, opts, &rc, &graph);
        defer b.deinit();
        try t.expectError(error.FilesystemOwnerMismatch, b.bundle(t.io));
        try t.expectEqual(0, graph.moduleCount());
    }
}

test "filesystem port switching a persistent build requires reset even at the automatic cache interval" {
    const first = Memory{ .version = 1 };
    const second = Memory{ .version = 2 };
    var ib = api.incremental.IncrementalBundler.init(t.allocator, .{
        .entry_points = &.{root ++ "/dev.js"},
        .dev_mode = true,
        .collect_module_codes = true,
        .filesystem = fs.FileSystem.init(&first),
    });
    defer ib.deinit();
    ib.enable_persistence = true;
    ib.rebuild_reset_interval = 1;
    for ([_][]const u8{ "MEMORY_ONE", "MEMORY_TWO" }, 0..) |expected, i| {
        if (i == 1) {
            ib.options.filesystem = fs.FileSystem.init(&second);
            try t.expectError(error.FilesystemOwnerMismatch, rebuildPage(&ib, t.io, null));
            try t.expect(ib.persistent_graph.?.filesystem.sameBackend(fs.FileSystem.init(&first)));
            try t.expectEqual(1, ib.rebuild_count);
            ib.reset();
            try t.expect(ib.persistent_graph == null and ib.resolve_cache == null);
        }
        switch (try rebuildPage(&ib, t.io, null)) {
            .success => |r| {
                defer api.BundleResult.ModuleDevCode.freeAll(r.changed_modules, t.allocator);
                try t.expectEqual(0, r.changed_modules.len);
                var it = ib.module_cache.valueIterator();
                while (it.next()) |update| {
                    if (std.mem.indexOf(u8, update.code, expected) != null) break;
                } else return error.MissingColdModule;
            },
            .build_error => |message| {
                defer t.allocator.free(message);
                std.debug.print("{s}\n", .{message});
                return error.UnexpectedBuildError;
            },
            .fatal => return error.UnexpectedFatal,
        }
        try t.expect(ib.persistent_graph.?.filesystem.sameBackend(ib.options.filesystem));
        try t.expect(ib.persistent_graph.?.resolve_cache == &ib.resolve_cache.?);
    }
}

test "concurrent resolution shares both positive and missing directory listings" {
    const Cache = @import("../domain/dependency/resolver.zig").DirEntryCache;
    var listings: std.atomic.Value(usize) = .init(0);
    const source: Memory = .{ .version = 1, .listings = &listings };
    var cache = Cache.init(t.allocator, fs.FileSystem.init(&source));
    defer cache.deinit();

    const Worker = struct {
        fn run(c: *Cache, ok: *bool) void {
            ok.* = c.hasFile(t.io, root, "main.js") and
                !c.hasFile(t.io, root ++ "/missing", "main.js") and
                c.hasDir(t.io, "/", root[1..]) and
                !c.hasDir(t.io, root ++ "/missing", "sub");
        }
    };
    var ok: [32]bool = @splat(false);
    var group: std.Io.Group = .init;
    defer group.cancel(t.io);
    for (&ok) |*result| group.async(t.io, Worker.run, .{ &cache, result });
    try group.await(t.io);
    for (ok) |result| try t.expect(result);
    try t.expectEqual(3, listings.load(.monotonic));
}

test "concurrent resolution shares the first realpath of siblings including a failed lookup" {
    const resolver = @import("../domain/dependency/resolver.zig");
    var probe: Memory.RealpathProbe = .{};
    const source: Memory = .{ .version = 1, .realpath_probe = &probe };
    const filesystem = fs.FileSystem.init(&source);
    var dirs = resolver.DirEntryCache.init(t.allocator, filesystem);
    defer dirs.deinit();
    try t.expect(dirs.hasFile(t.io, root, "main.js"));

    const Worker = struct {
        fn run(cache: *resolver.RealpathCache, entries: *resolver.DirEntryCache, path: []const u8, expected_dir: []const u8, ok: *bool) void {
            const found = cache.resolve(t.io, path, entries) catch return;
            defer t.allocator.free(found);
            ok.* = std.mem.eql(u8, std.fs.path.dirname(found) orelse return, expected_dir) and
                std.mem.eql(u8, std.fs.path.basename(found), std.fs.path.basename(path));
        }
    };
    // The directory listing can outlive the canonical path cache. A new
    // cache must still probe the backend after the first lookup failed.
    for ([_]?[]const u8{ null, "/canonical" }) |directory| {
        probe.directory = directory;
        probe.calls.store(0, .monotonic);
        var cache = resolver.RealpathCache.init(t.allocator, filesystem);
        defer cache.deinit();
        var ok: [32]bool = @splat(false);
        var group: std.Io.Group = .init;
        defer group.cancel(t.io);
        for (&ok, 0..) |*result, i| {
            const path = if (i % 2 == 0) entry else root ++ "/shared.js";
            group.async(t.io, Worker.run, .{ &cache, &dirs, path, directory orelse root, result });
        }
        try group.await(t.io);
        for (ok) |result| try t.expect(result);
        try t.expectEqual(1, probe.calls.load(.monotonic));
    }
}

test "a failed realpath cache insertion can be retried for the same directory" {
    const resolver = @import("../domain/dependency/resolver.zig");
    var probe: Memory.RealpathProbe = .{};
    const source: Memory = .{ .version = 1, .realpath_probe = &probe };
    const filesystem = fs.FileSystem.init(&source);
    var dirs = resolver.DirEntryCache.init(t.allocator, filesystem);
    defer dirs.deinit();

    // Exercise both a shared spelling and a separate canonical path. A
    // failed join after insertion must leave the cache's own bytes valid.
    for ([_][]const u8{ root, "/canonical" }) |directory| {
        probe.directory = directory;
        for (0..3) |fail_index| {
            var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = fail_index });
            var cache = resolver.RealpathCache.init(failing.allocator(), filesystem);
            defer cache.deinit();
            try t.expectError(error.OutOfMemory, cache.resolve(t.io, entry, &dirs));
            failing.fail_index = std.math.maxInt(usize);
            const found = try cache.resolve(t.io, entry, &dirs);
            defer failing.allocator().free(found);
            try t.expectEqualStrings(directory, std.fs.path.dirname(found).?);
            try t.expectEqualStrings("main.js", std.fs.path.basename(found));
        }
    }
}
