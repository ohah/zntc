//! Environment loading for native hosts and N-API. The host supplies file reads
//! and, only for CLI-style loads, lookup of declared keys in the process shell.
const std = @import("std");
const policy = @import("env/policy.zig");
pub const DefineEntry = policy.DefineEntry;
pub const EnvMap = policy.EnvMap;
pub const default_prefixes = policy.default_prefixes;
pub const fileNames = policy.fileNames;
pub const freeFileNames = policy.freeFileNames;
pub const envToDefine = policy.envToDefine;
pub const freeDefines = policy.freeDefines;
pub const deinitMap = policy.deinitMap;

const loader = @import("env/load.zig");
pub const Shell = loader.Shell;
pub const LoadOptions = loader.LoadOptions;
pub const loadFrom = loader.loadFrom;
pub const normalizeBase = policy.normalizeBase;
pub const htmlValue = policy.htmlValue;

pub fn shellFromMap(map: *const std.process.Environ.Map) Shell {
    return .{ .context = map, .lookup = lookupMap };
}

fn lookupMap(ctx: *const anyopaque, alloc: std.mem.Allocator, key: []const u8) !?[]const u8 {
    const map: *const std.process.Environ.Map = @ptrCast(@alignCast(ctx));
    return try alloc.dupe(u8, map.get(key) orelse return null);
}

const DiskReader = struct {
    io: std.Io,
    dir: []const u8,

    pub fn read(self: DiskReader, alloc: std.mem.Allocator, name: []const u8) !?[]const u8 {
        const path = try std.fs.path.join(alloc, &.{ self.dir, name });
        defer alloc.free(path);
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, alloc, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => return err,
        };
    }
};

pub fn loadEnv(alloc: std.mem.Allocator, io: std.Io, opts: LoadOptions) !EnvMap {
    return loadFrom(alloc, opts, DiskReader{ .io = io, .dir = opts.env_dir });
}
