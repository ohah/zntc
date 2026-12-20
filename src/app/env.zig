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

pub const Shell = struct {
    context: *const anyopaque,
    /// Returns an owned value, including the empty string, or null when unset.
    lookup: *const fn (*const anyopaque, std.mem.Allocator, []const u8) anyerror!?[]const u8,

    pub fn fromMap(map: *const std.process.Environ.Map) Shell {
        return .{ .context = map, .lookup = lookupMap };
    }

    fn lookupMap(ctx: *const anyopaque, alloc: std.mem.Allocator, key: []const u8) !?[]const u8 {
        const map: *const std.process.Environ.Map = @ptrCast(@alignCast(ctx));
        return try alloc.dupe(u8, map.get(key) orelse return null);
    }
};

pub const LoadOptions = struct {
    mode: []const u8,
    env_dir: []const u8 = ".",
    prefixes: []const []const u8 = default_prefixes,
    shell: ?Shell = null,
    /// Optional caller-owned map for the web template adapter.
    html: ?*EnvMap = null,
};

/// The reader receives every candidate before parsing, even when it does not
/// exist yet. Watch adapters can record missing paths in the same lookup.
pub fn loadFrom(alloc: std.mem.Allocator, opts: LoadOptions, reader: anytype) !EnvMap {
    const names = try fileNames(opts.mode, alloc);
    defer freeFileNames(names, alloc);
    var result: EnvMap = .empty;
    errdefer deinitMap(&result, alloc);
    for (names) |name| {
        const content = try reader.read(alloc, name) orelse continue;
        defer alloc.free(content);
        try policy.merge(alloc, &result, content, opts.prefixes, opts.html);
    }
    if (opts.shell) |shell| {
        for (result.keys(), result.values()) |key, *value| {
            if (try shell.lookup(shell.context, alloc, key)) |override| {
                alloc.free(value.*);
                value.* = override;
            }
        }
    }
    return result;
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
