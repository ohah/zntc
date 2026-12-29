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
    try std.testing.expect(binding.owned == null);
}
