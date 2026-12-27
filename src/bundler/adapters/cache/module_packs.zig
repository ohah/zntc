//! Thousands of tiny module reads can cost more than parsing the sources.
//! Group small snapshots by key. Graph workers borrow immutable slices until
//! the build joins them. Only changed buckets are published, once per build.
const std = @import("std");
const codec = @import("../../../util/codec_io.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Packs = @This();

const bucket_count = 64;
const max_bucket = 2 * 1024 * 1024;
pub const max_item = 64 * 1024;
const max_rows = 4096;
const checksum_len = @sizeOf(u64);
const row_header = @sizeOf(u64) + @sizeOf(u32);

allocator: Allocator,
root: []const u8,
buckets: [bucket_count]Bucket = @splat(.{}),

const Record = struct {
    bytes: []const u8,
    owned: bool,
};

const Bucket = struct {
    mutex: Io.Mutex = .init,
    opened: bool = false,
    original: ?[]u8 = null,
    index: std.AutoHashMapUnmanaged(u64, Record) = .empty,
    size: usize = checksum_len,
    dirty: bool = false,

    fn deinit(self: *Bucket, a: Allocator) void {
        var rows = self.index.valueIterator();
        while (rows.next()) |row| if (row.owned) a.free(row.bytes);
        self.index.deinit(a);
        if (self.original) |bytes| a.free(bytes);
    }

    fn read(self: *Bucket, a: Allocator, io: Io, path: []const u8, number: usize) !void {
        const data = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_bucket + 1));
        errdefer a.free(data);
        var reader: codec.Reader = .{ .buf = data };
        const digest = std.mem.bytesToValue(u64, try reader.take(checksum_len));
        // The module codecs protect the AST and semantic data. This checksum
        // also covers the association between each key and its payload.
        if (digest != std.hash.Wyhash.hash(0, data[checksum_len..])) return error.InvalidPack;
        errdefer self.index.clearRetainingCapacity();
        while (reader.remaining() != 0) {
            const key = std.mem.bytesToValue(u64, try reader.take(@sizeOf(u64)));
            const value = try reader.bytes();
            if (key % bucket_count != number or value.len > max_item or value.len == 0 or
                self.index.count() == max_rows or self.index.contains(key)) return error.InvalidPack;
            try self.index.put(a, key, .{ .bytes = value, .owned = false });
        }
        self.size = data.len;
        self.original = data;
    }

    fn write(self: *Bucket, a: Allocator, io: Io, path: []const u8) !void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        try buf.ensureTotalCapacityPrecise(a, self.size);
        try codec.putU64(&buf, a, 0);
        var rows = self.index.iterator();
        while (rows.next()) |row| {
            try codec.putU64(&buf, a, row.key_ptr.*);
            try codec.putBytes(&buf, a, row.value_ptr.bytes);
        }
        std.debug.assert(buf.items.len == self.size);
        const digest = std.hash.Wyhash.hash(0, buf.items[checksum_len..]);
        @memcpy(buf.items[0..checksum_len], std.mem.asBytes(&digest));
        // Concurrent builds can lose a hit, never expose a partial file.
        var tmp = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
        defer tmp.deinit(io);
        try tmp.file.writeStreamingAll(io, buf.items);
        try tmp.replace(io);
    }
};

fn fileName(root: []const u8, n: usize, storage: *[std.fs.max_path_bytes]u8) ![]const u8 {
    return std.fmt.bufPrint(storage, "{s}{c}modules-v1-{x:0>2}", .{ root, std.fs.path.sep, n });
}

fn acquire(self: *Packs, io: Io, key: u64) *Bucket {
    const number = key % bucket_count;
    const bucket = &self.buckets[number];
    bucket.mutex.lockUncancelable(io);
    if (!bucket.opened) {
        bucket.opened = true;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = fileName(self.root, number, &buf) catch return bucket;
        bucket.read(self.allocator, io, path, number) catch {};
    }
    return bucket;
}

pub fn get(self: *Packs, io: Io, key: u64) ?[]const u8 {
    const bucket = self.acquire(io, key);
    defer bucket.mutex.unlock(io);
    const row = bucket.index.get(key) orelse return null;
    return row.bytes;
}

/// Large modules and excess entries retain the individual file path.
pub fn put(self: *Packs, io: Io, key: u64, bytes: []const u8) !bool {
    if (bytes.len == 0 or bytes.len > max_item) return false;
    const bucket = self.acquire(io, key);
    defer bucket.mutex.unlock(io);
    if (bucket.index.contains(key)) return true;
    if (bucket.index.count() == max_rows or bucket.size + row_header + bytes.len > max_bucket) return false;
    const copy = try self.allocator.dupe(u8, bytes);
    errdefer self.allocator.free(copy);
    try bucket.index.put(self.allocator, key, .{ .bytes = copy, .owned = true });
    bucket.size += row_header + bytes.len;
    bucket.dirty = true;
    return true;
}

pub fn flush(self: *Packs, io: Io) void {
    var ready = false;
    for (&self.buckets, 0..) |*bucket, n| {
        if (!bucket.dirty) continue;
        if (!ready) {
            Io.Dir.cwd().createDirPath(io, self.root) catch return;
            ready = true;
        }
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = fileName(self.root, n, &buf) catch continue;
        bucket.write(self.allocator, io, path) catch continue;
        bucket.dirty = false;
    }
}

pub fn deinit(self: *Packs) void {
    for (&self.buckets) |*bucket| bucket.deinit(self.allocator);
}

test "module packs keep immutable rows across growth, flush and reopen" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    {
        var p: Packs = .{ .allocator = a, .root = path };
        defer p.deinit();
        try std.testing.expect(p.get(io, 7) == null);
        try std.testing.expect(try p.put(io, 7, "first"));
        const first = p.get(io, 7).?;
        for (1..100) |i| try std.testing.expect(try p.put(io, 7 + bucket_count * i, "more"));
        try std.testing.expectEqualStrings("first", first);
        try std.testing.expect(p.get(io, 8) == null);
        p.flush(io);
        try std.testing.expect(!p.buckets[7].dirty);
    }
    var p: Packs = .{ .allocator = a, .root = path };
    defer p.deinit();
    try std.testing.expectEqualStrings("first", p.get(io, 7).?);
    try std.testing.expectEqualStrings("more", p.get(io, 7 + 99 * bucket_count).?);
    try std.testing.expect(try p.put(io, 7, "first"));
    try std.testing.expect(!p.buckets[7].dirty);
    const large = try a.alloc(u8, max_item + 1);
    defer a.free(large);
    @memset(large, 0);
    try std.testing.expect(!try p.put(io, 8, large));
    try std.testing.expect(p.get(io, 8) == null);
}

test "module packs reject damaged keys, invalid lengths and duplicate keys without leaking earlier rows" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var storage: [std.fs.max_path_bytes]u8 = undefined;
    const file = try fileName(path, 0, &storage);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    for (0..3) |case| {
        buf.clearRetainingCapacity();
        try codec.putU64(&buf, a, 0);
        try codec.putU64(&buf, a, 0);
        try codec.putBytes(&buf, a, "a");
        try codec.putU64(&buf, a, if (case == 2) 0 else bucket_count);
        if (case == 1) try codec.putU32(&buf, a, std.math.maxInt(u32)) else try codec.putBytes(&buf, a, "b");
        const digest = std.hash.Wyhash.hash(0, buf.items[checksum_len..]);
        @memcpy(buf.items[0..checksum_len], std.mem.asBytes(&digest));
        if (case == 0) buf.items[checksum_len] ^= bucket_count;
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = buf.items });
        var p: Packs = .{ .allocator = a, .root = path };
        defer p.deinit();
        try std.testing.expect(p.get(io, 0) == null);
        try std.testing.expect(p.get(io, bucket_count) == null);
        try std.testing.expect(try p.put(io, 0, "recovered"));
        p.flush(io);
        var restored: Packs = .{ .allocator = a, .root = path };
        defer restored.deinit();
        try std.testing.expectEqualStrings("recovered", restored.get(io, 0).?);
    }
}
