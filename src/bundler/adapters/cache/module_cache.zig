//! Disk configuration, opening and ownership stay in this adapter. Graphs
//! borrow the selected port only for the duration of the build.
const std = @import("std");
const ModuleCache = @import("../../ports/module_cache.zig").ModuleCache;
const build_id = @import("../../../build_id.zig");
const DiskStore = @import("disk_module_store.zig").DiskModuleStore;

/// Preserve the original Zig injection API for callers supplying a store.
pub const Borrowed = *DiskStore;

pub const Binding = struct {
    owned: ?DiskStore = null,

    pub fn deinit(self: *Binding) void {
        if (self.owned) |*store| store.deinit();
        self.owned = null;
    }

    pub fn finish(self: *Binding, io: std.Io) void {
        if (self.owned) |*store| store.endBuild(io);
    }

    /// Only the build-owned disk store has bundle slots. Injected ports
    /// continue to receive module operations only.
    pub fn canStoreBundle(self: *const Binding) bool {
        return self.owned != null;
    }

    /// The caller owns the bytes independently of the discovery packs.
    pub fn loadBundle(self: *const Binding, io: std.Io, allocator: std.mem.Allocator, key: [32]u8) ?[]u8 {
        const store = if (self.owned) |*s| s else return null;
        return store.disk.loadBundle(io, allocator, key) catch null;
    }

    pub fn storeBundle(self: *const Binding, io: std.Io, key: [32]u8, payload: anytype) void {
        const store = if (self.owned) |*s| s else return;
        store.disk.storeBundle(io, key, payload) catch {};
    }

    pub fn loadPageInputs(self: *const Binding, io: std.Io, allocator: std.mem.Allocator, key: [32]u8) ?[]u8 {
        const store = if (self.owned) |*s| s else return null;
        return store.disk.loadPageInputs(io, allocator, key) catch null;
    }

    pub fn storePageInputs(self: *const Binding, io: std.Io, key: [32]u8, payload: anytype) void {
        const store = if (self.owned) |*s| s else return;
        store.disk.storePageInputs(io, key, payload) catch {};
    }

    pub fn select(self: *Binding, allocator: std.mem.Allocator, io: std.Io, options: anytype) ?ModuleCache {
        if (options.module_cache) |port| return port;
        if (options.disk_cache_dir) |dir| {
            // Dirty binaries share a build ID even when their AST layout differs.
            if (build_id.isDirty()) return null;
            if (self.owned == null) {
                self.owned = DiskStore.initVersioned(allocator, io, dir, build_id.current()) catch null;
            }
            if (self.owned) |*store| {
                store.beginIndexedBuild(io);
                return ModuleCache.init(store);
            }
        }
        return if (options.disk_module_cache) |store| ModuleCache.init(store) else null;
    }
};

test "cache binding never releases a borrowed store and honors an explicit port" {
    const a = std.testing.allocator;
    var primary = try DiskStore.init(a, "primary");
    defer primary.deinit();
    var fallback = try DiskStore.init(a, "fallback");
    defer fallback.deinit();
    var binding: Binding = .{};
    defer binding.deinit();
    const opts = struct {
        module_cache: ?ModuleCache,
        disk_cache_dir: ?[]const u8 = null,
        disk_module_cache: ?Borrowed,
    };
    var config: opts = .{ .module_cache = ModuleCache.init(&primary), .disk_module_cache = &fallback };
    try std.testing.expect(binding.select(a, std.testing.io, &config).?.context == @as(*const anyopaque, &primary));
    config.module_cache = null;
    try std.testing.expect(binding.select(a, std.testing.io, &config).?.context == @as(*const anyopaque, &fallback));
    try std.testing.expect(!binding.canStoreBundle());
    try std.testing.expect(binding.loadBundle(std.testing.io, a, @splat(1)) == null);
    try std.testing.expect(binding.loadPageInputs(std.testing.io, a, @splat(1)) == null);
}

const TestPayload = struct {
    bytes: []const u8,
    pub fn writeTo(self: TestPayload, out: *std.Io.Writer) !void {
        try out.writeAll(self.bytes);
    }
};

test "cache binding: bundle and page inputs reopen independently after discovery" {
    const t = std.testing;
    const io = t.io;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const key: [32]u8 = @splat(1);
    const other: [32]u8 = @splat(2);
    {
        var binding: Binding = .{ .owned = try DiskStore.initVersioned(a, io, root, 10) };
        defer binding.deinit();
        binding.owned.?.beginIndexedBuild(io);
        binding.finish(io);
        try t.expect(binding.canStoreBundle());
        try t.expect(binding.loadBundle(io, a, key) == null);
        try t.expect(binding.loadPageInputs(io, a, key) == null);
        binding.storeBundle(io, key, TestPayload{ .bytes = "initial" });
        binding.storePageInputs(io, key, TestPayload{ .bytes = "inputs" });
        var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
        try t.expect(binding.loadBundle(io, failing.allocator(), other) == null);
        try t.expect(binding.loadPageInputs(io, failing.allocator(), other) == null);
        try t.expect(!failing.has_induced_failure);
        try t.expect(binding.loadBundle(io, failing.allocator(), key) == null);
        try t.expect(failing.has_induced_failure);

        const first = binding.loadBundle(io, a, key).?;
        defer a.free(first);
        binding.storeBundle(io, other, TestPayload{ .bytes = "new" });
        try t.expect(binding.loadBundle(io, a, key) == null);
        try t.expectEqualStrings("initial", first);
    }
    var reopened: Binding = .{ .owned = try DiskStore.initVersioned(a, io, root, 10) };
    defer reopened.deinit();
    const latest = reopened.loadBundle(io, a, other).?;
    defer a.free(latest);
    try t.expectEqualStrings("new", latest);
    const inputs = reopened.loadPageInputs(io, a, key).?;
    defer a.free(inputs);
    reopened.storePageInputs(io, other, TestPayload{ .bytes = "changed" });
    try t.expectEqualStrings("inputs", inputs);
    try t.expect(reopened.loadPageInputs(io, a, key) == null);
    const changed = reopened.loadPageInputs(io, a, other).?;
    defer a.free(changed);
    try t.expectEqualStrings("changed", changed);
    const unchanged = reopened.loadBundle(io, a, other).?;
    defer a.free(unchanged);
    try t.expectEqualStrings("new", unchanged);
}

test "cache binding: a blocked bundle slot is a miss and leaves existing files intact" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(root);
    var binding: Binding = .{ .owned = try DiskStore.init(t.allocator, root) };
    defer binding.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "bundle", .data = "existing" });
    binding.storeBundle(io, @splat(3), TestPayload{ .bytes = "new" });
    binding.storePageInputs(io, @splat(3), TestPayload{ .bytes = "inputs" });
    try t.expect(binding.loadBundle(io, t.allocator, @splat(3)) == null);
    try t.expect(binding.loadPageInputs(io, t.allocator, @splat(3)) == null);
    const original = try tmp.dir.readFileAlloc(io, "bundle", t.allocator, .limited(16));
    defer t.allocator.free(original);
    try t.expectEqualStrings("existing", original);
}

test "cache binding: page inputs never follow a link to a valid bundle with the same key" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(root);
    var binding: Binding = .{ .owned = try DiskStore.init(t.allocator, root) };
    defer binding.deinit();
    const key: [32]u8 = @splat(4);
    binding.storeBundle(io, key, TestPayload{ .bytes = "output" });
    tmp.dir.symLink(io, "latest-v1", "bundle/inputs-v1", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    try t.expect(binding.loadPageInputs(io, t.allocator, key) == null);
    binding.storePageInputs(io, key, TestPayload{ .bytes = "inputs" });
    const output = binding.loadBundle(io, t.allocator, key).?;
    defer t.allocator.free(output);
    try t.expectEqualStrings("output", output);
}
