//! Record the answers the resolver and source reader actually consumed.
//! A list of loaded modules alone omits unsuccessful probes and higher
//! priority names in directories which were successfully resolved.
const std = @import("std");
const fs = @import("../ports/filesystem.zig");
const Trace = @import("../ports/runtime.zig").Trace;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Hash = std.crypto.hash.sha2.Sha256;
const Digest = [32]u8;
const Kind = enum(u8) { contents, version, directory, canonical, stat, access };
const Status = enum(u8) { present, missing, not_directory };
const shard_count = 16;
const limit = 48 * 1024 * 1024;

fn digest(bytes: []const u8) Digest {
    var out: Digest = undefined;
    Hash.hash(bytes, &out, .{});
    return out;
}

fn listing(entries: []const fs.DirEntry) Digest {
    var h = Hash.init(.{});
    for (entries) |entry| {
        h.update(&.{@backingInt(entry.kind)});
        h.update(entry.name);
        h.update(&.{0}); // Directory entry names cannot contain NUL.
    }
    return h.finalResult();
}

// Prepared styles live in a different temporary folder on each invocation.
// Store a relative suffix and use this build's folder for validation and
// output protection. All other paths, including symlink spellings, are exact.
pub fn relative(base: []const u8, path: []const u8) bool {
    return base.len != 0 and std.mem.startsWith(u8, path, base) and
        (path.len == base.len or std.fs.path.isSep(path[base.len]));
}
const prepared: u32 = 1 << 31;
pub fn writePath(w: *Io.Writer, base: []const u8, path: []const u8) !void {
    const rel = relative(base, path);
    const value = if (rel) path[base.len..] else path;
    if (value.len >= prepared) return error.TooLarge;
    try w.writeInt(u32, @as(u32, @intCast(value.len)) | (if (rel) prepared else 0), .little);
    try w.writeAll(value);
}

pub const Reader = struct {
    bytes: []const u8,

    pub fn take(self: *Reader, n: usize) ![]const u8 {
        if (self.bytes.len < n) return error.Invalid;
        defer self.bytes = self.bytes[n..];
        return self.bytes[0..n];
    }

    pub fn int(self: *Reader) !u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }

    pub fn path(self: *Reader, a: Allocator, base: []const u8, comptime copy: bool) ![]const u8 {
        const n = try self.int();
        const suffix = try self.take(n & ~prepared);
        if (std.mem.indexOfScalar(u8, suffix, 0) != null) return error.Invalid;
        if (n & prepared == 0) return if (copy) try a.dupe(u8, suffix) else suffix;
        if (base.len == 0 or (suffix.len != 0 and !std.fs.path.isSep(suffix[0]))) return error.Invalid;
        return std.mem.concat(a, u8, &.{ base, suffix });
    }
};

const Shard = struct {
    mutex: Io.Mutex = .init,
    bytes: std.ArrayList(u8) = .empty,
};

pub const Log = struct {
    allocator: Allocator,
    inner: fs.FileSystem,
    base: []const u8,
    shards: [shard_count]Shard = @splat(.{}),
    failed: std.atomic.Value(bool) = .init(false),

    pub fn deinit(self: *Log) void {
        for (&self.shards) |*s| s.bytes.deinit(self.allocator);
    }

    pub fn filesystem(self: *Log) fs.FileSystem {
        return fs.FileSystem.init(self);
    }

    fn disable(self: *const Log) void {
        @constCast(self).failed.store(true, .monotonic);
    }

    fn record(self: *const Log, io: Io, kind: Kind, path: []const u8, status: Status, data: []const u8) void {
        if (self.failed.load(.monotonic)) return;
        const rel = relative(self.base, path);
        const name = if (rel) path[self.base.len..] else path;
        if (name.len >= prepared) return self.disable();
        const shard = &@constCast(self).shards[@intCast(std.hash_map.hashString(path) % shard_count)];
        shard.mutex.lockUncancelable(io);
        defer shard.mutex.unlock(io);
        const n = 6 + name.len + data.len;
        if (n > (limit / shard_count) -| shard.bytes.items.len) return self.disable();
        const dst = shard.bytes.addManyAsSlice(self.allocator, n) catch return self.disable();
        dst[0] = @backingInt(kind);
        dst[1] = @backingInt(status);
        std.mem.writeInt(u32, dst[2..6], @as(u32, @intCast(name.len)) | (if (rel) prepared else 0), .little);
        @memcpy(dst[6..][0..name.len], name);
        @memcpy(dst[6 + name.len ..], data);
    }

    fn failure(self: *const Log, io: Io, kind: Kind, path: []const u8, err: fs.FsError) fs.FsError {
        switch (err) {
            error.NotFound => self.record(io, kind, path, .missing, &.{}),
            error.NotDirectory => self.record(io, kind, path, .not_directory, &.{}),
            else => self.disable(),
        }
        return err;
    }

    pub fn writeTo(self: *const Log, out: *Io.Writer) !void {
        if (self.failed.load(.monotonic)) return error.Incomplete;
        for (&self.shards) |*s| {
            try out.writeInt(u32, @intCast(s.bytes.items.len), .little);
            try out.writeAll(s.bytes.items);
        }
    }

    pub fn readFile(self: *const Log, io: Io, a: Allocator, path: []const u8, cap: usize) fs.FsError!fs.LoadedModule {
        const file = self.inner.readFile(io, a, path, cap) catch |e| return self.failure(io, .contents, path, e);
        self.record(io, .contents, path, .present, &digest(file.contents));
        return file;
    }

    pub fn readFileWithStat(self: *const Log, io: Io, a: Allocator, path: []const u8, cap: usize) fs.FsError!fs.LoadedModuleWithStat {
        self.disable(); // Incremental callers also consume the exact mtime.
        return self.inner.readFileWithStat(io, a, path, cap);
    }

    pub fn access(self: *const Log, io: Io, path: []const u8) fs.FsError!void {
        self.inner.access(io, path) catch |e| return self.failure(io, .access, path, e);
        self.record(io, .access, path, .present, &.{});
    }

    pub fn statFile(self: *const Log, io: Io, path: []const u8) fs.FsError!fs.FileStat {
        const value = self.inner.statFile(io, path) catch |e| return self.failure(io, .stat, path, e);
        // Non-incremental resolution asks only for the kind. An actual
        // read of this file is independently bound to the bytes or version.
        self.record(io, .stat, path, .present, &.{@backingInt(value.kind)});
        return value;
    }

    pub fn realpath(self: *const Log, io: Io, a: Allocator, path: []const u8) fs.FsError![]const u8 {
        const value = self.inner.realpath(io, a, path) catch |e| return self.failure(io, .canonical, path, e);
        self.record(io, .canonical, path, .present, &digest(value));
        return value;
    }

    pub fn listDir(self: *const Log, io: Io, a: Allocator, path: []const u8) fs.FsError![]fs.DirEntry {
        const entries = self.inner.listDir(io, a, path) catch |e| return self.failure(io, .directory, path, e);
        self.record(io, .directory, path, .present, &listing(entries));
        return entries;
    }

    pub fn newCache(self: *const Log, a: Allocator) ?fs.ReadFileCache {
        const inner = self.inner.newCache(a) orelse return null;
        return fs.ReadFileCache.createInitialized(a, SourceReader{ .observations = self, .inner = inner }) catch {
            inner.deinit(a);
            self.disable();
            return null;
        };
    }
};

// Source reads go through the graph's separate directory-handle cache.
const SourceReader = struct {
    observations: *const Log,
    inner: fs.ReadFileCache,

    pub fn deinit(self: *SourceReader, a: Allocator) void {
        self.inner.deinit(a);
    }

    pub fn readFile(self: *SourceReader, io: Io, a: Allocator, contents: Allocator, path: []const u8, cap: usize, trace: *const Trace) fs.FsError!fs.LoadedModule {
        const file = self.inner.readFile(io, a, contents, path, cap, trace) catch |e| return self.observations.failure(io, .contents, path, e);
        self.observations.record(io, .contents, path, .present, &digest(file.contents));
        return file;
    }

    pub fn readFileWithStat(self: *SourceReader, io: Io, a: Allocator, contents: Allocator, path: []const u8, cap: usize, trace: *const Trace) fs.FsError!fs.LoadedModuleWithStat {
        self.observations.disable();
        return self.inner.readFileWithStat(io, a, contents, path, cap, trace);
    }

    pub fn readVersioned(self: *SourceReader, io: Io, a: Allocator, contents: Allocator, path: []const u8, cap: usize, trace: *const Trace, hint: ?fs.SourceSnapshot, observed: *?fs.SourceVersion) fs.FsError!fs.LoadedModule {
        const read = self.inner.readVersionedFn orelse return self.readFile(io, a, contents, path, cap, trace);
        const file = read(self.inner.context, io, a, contents, path, cap, trace, hint, observed) catch |e| return self.observations.failure(io, .contents, path, e);
        const version = observed.* orelse if (hint) |old|
            (if (std.mem.eql(u8, old.bytes, file.contents)) old.version else null)
        else
            null;
        if (version) |v| {
            self.observations.record(io, .version, path, .present, &v);
        } else {
            self.observations.record(io, .contents, path, .present, &digest(file.contents));
        }
        return file;
    }
};

const Validation = struct {
    fsys: fs.FileSystem,
    cache: ?fs.ReadFileCache,
    base: []const u8,
    a: Allocator,
    data: [shard_count][]const u8 = undefined,
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *Validation, io: Io, lane: usize, lanes: usize) void {
        var arena = std.heap.ArenaAllocator.init(self.a);
        defer arena.deinit();
        var i = lane;
        while (i < shard_count) : (i += lanes) {
            var r: Reader = .{ .bytes = self.data[i] };
            while (r.bytes.len != 0) {
                if (self.failed.load(.monotonic)) return;
                _ = arena.reset(.{ .retain_with_limit = 128 * 1024 });
                if (!(self.one(io, arena.allocator(), &r) catch false)) {
                    self.failed.store(true, .monotonic);
                    return;
                }
            }
        }
    }

    fn one(self: *Validation, io: Io, a: Allocator, r: *Reader) !bool {
        const header = try r.take(2);
        if (header[0] > @backingInt(Kind.access) or header[1] > @backingInt(Status.not_directory)) return false;
        const kind: Kind = @fromBackingInt(@intCast(header[0]));
        const status: Status = @fromBackingInt(@intCast(header[1]));
        const path = try r.path(a, self.base, false);
        const matched = self.check(io, a, kind, path, r) catch |err| return switch (err) {
            error.NotFound => status == .missing,
            error.NotDirectory => status == .not_directory,
            else => false,
        };
        return status == .present and matched;
    }

    fn check(self: *Validation, io: Io, a: Allocator, kind: Kind, path: []const u8, r: *Reader) !bool {
        const value = switch (kind) {
            .directory => listing(try self.fsys.listDir(io, a, path)),
            .canonical => digest(try self.fsys.realpath(io, a, path)),
            .contents => digest(try self.fsys.readBytes(io, a, path, 100 * 1024 * 1024 + 1)),
            .version => {
                const cache = self.cache orelse return false;
                const matches = cache.matchesVersionFn orelse return false;
                const n = @sizeOf(fs.SourceVersion);
                return matches(cache.context, io, self.a, path, (try r.take(n))[0..n].*);
            },
            .access => {
                try self.fsys.access(io, path);
                return true;
            },
            .stat => {
                const st = try self.fsys.statFile(io, path);
                return @backingInt(st.kind) == (try r.take(1))[0];
            },
        };
        return std.mem.eql(u8, try r.take(value.len), &value);
    }
};

/// Each shard is self-delimiting. All readers join before a miss can
/// proceed to discovery, so no directory handle survives into that build.
pub fn validate(log: *const Log, io: Io, reader: *Reader, threads: usize) !bool {
    var v: Validation = .{ .a = log.allocator, .fsys = log.inner, .cache = log.inner.newCache(log.allocator), .base = log.base };
    defer if (v.cache) |cache| cache.deinit(log.allocator);
    var total: usize = 0;
    for (&v.data) |*data| {
        const len = try reader.int();
        if (len > limit / shard_count) return false;
        data.* = try reader.take(len);
        total += len;
    }
    if (total == 0) return false;
    const limit_lanes = if (v.cache) |cache| cache.validation_parallelism else shard_count;
    const lanes = if (total < 32 * 1024) 1 else @max(1, @min(shard_count, threads, limit_lanes));
    var group: Io.Group = .init;
    for (1..lanes) |i| group.async(io, Validation.run, .{ &v, io, i, lanes });
    v.run(io, 0, lanes);
    try group.await(io);
    return !v.failed.load(.monotonic);
}
