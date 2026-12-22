//! Application service. Readers register each candidate before reading it.
//! No disk or process environment access is allowed here.
const std = @import("std");
const policy = @import("policy.zig");
const EnvMap = policy.EnvMap;

pub const Shell = struct {
    context: *const anyopaque,
    /// Returns an owned value, including the empty string, or null when unset.
    lookup: *const fn (*const anyopaque, std.mem.Allocator, []const u8) anyerror!?[]const u8,
};

pub const LoadOptions = struct {
    mode: []const u8,
    env_dir: []const u8 = ".",
    prefixes: []const []const u8 = policy.default_prefixes,
    shell: ?Shell = null,
    /// Optional caller-owned map for the web template adapter.
    html: ?*EnvMap = null,
};

/// The reader receives every candidate before parsing, even when it does not
/// exist yet. Watch adapters can record missing paths in the same lookup.
pub fn loadFrom(alloc: std.mem.Allocator, opts: LoadOptions, reader: anytype) !EnvMap {
    const names = try policy.fileNames(opts.mode, alloc);
    defer policy.freeFileNames(names, alloc);
    var result: EnvMap = .empty;
    errdefer policy.deinitMap(&result, alloc);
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
