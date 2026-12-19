//! Compatibility wiring for the disk-backed cache options. The graph
//! only sees the borrowed port. The bundler owns any store opened here.
const std = @import("std");
const ModuleCache = @import("../../ports/module_cache.zig").ModuleCache;
const build_id = @import("../../../build_id.zig");
pub const DiskStore = @import("disk_module_store.zig").DiskModuleStore;

pub fn select(allocator: std.mem.Allocator, io: std.Io, supplied: ?ModuleCache, directory: ?[]const u8, legacy: ?*DiskStore, owned: *?DiskStore) ?ModuleCache {
    if (supplied) |port| return port;
    if (directory) |dir| {
        // Dirty binaries share a build ID even when their AST layout differs.
        if (build_id.isDirty()) return null;
        if (owned.* == null) {
            owned.* = DiskStore.initVersioned(allocator, io, dir, build_id.current()) catch null;
        }
        if (owned.*) |*store| return ModuleCache.init(store);
    }
    return if (legacy) |store| ModuleCache.init(store) else null;
}
