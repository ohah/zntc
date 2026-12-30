//! In-memory index and bounded wire format for one batch of small modules.
//! The disk adapter owns synchronization, file access and atomic publication.
const std = @import("std");
const codec = @import("../../../util/codec_io.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bucket = @This();

pub const bucket_count = 64;
pub const max_bucket = 2 * 1024 * 1024;
pub const max_item = 64 * 1024;
pub const max_rows = 4096;
pub const checksum_len = @sizeOf(u64);
pub const row_header = @sizeOf(u64) + @sizeOf(u32);

// Both module keys and path keys are already 64-bit digests. The low bits
// select the pack, so fold the next bits down for the table's initial slot.
// Equality still compares the entire key, and the wire checksums are unchanged.
const KeyContext = struct {
    pub fn hash(_: @This(), key: u64) u64 {
        return key ^ (key / bucket_count);
    }
    pub fn eql(_: @This(), a: u64, b: u64) bool {
        return a == b;
    }
};
const Rows = std.HashMapUnmanaged(u64, []const u8, KeyContext, std.hash_map.default_max_load_percentage);

mutex: Io.Mutex = .init,
opened: bool = false,
original: ?[]u8 = null,
// Once published, disk_rows and original remain immutable until all workers
// join, including when a concurrent writer repairs a rejected row.
disk_rows: Rows = .empty,
read_only: std.atomic.Value(bool) = .init(false),
// Only writers and readers holding the bucket lock can access these rows.
pending: Rows = .empty,
writes: ?std.heap.ArenaAllocator = null,
row_count: usize = 0,
size: usize = checksum_len,
dirty: bool = false,

/// Called under this bucket's lock. Readers can keep the resulting slice
/// through publication, until discovery has joined all workers.
pub fn stage(self: *Bucket, backing: Allocator, bytes: []const u8) ![]const u8 {
    if (self.writes == null) self.writes = .init(backing);
    return self.writes.?.allocator().dupe(u8, bytes);
}

pub fn deinit(self: *Bucket, a: Allocator, backing: Allocator) void {
    if (self.writes) |*arena| arena.deinit();
    self.pending.deinit(a);
    self.disk_rows.deinit(a);
    if (self.original) |bytes| backing.free(bytes);
}

/// On success the index takes ownership of data.
pub fn decode(self: *Bucket, a: Allocator, data: []u8, number: usize) !void {
    var reader: codec.Reader = .{ .buf = data };
    const digest = std.mem.bytesToValue(u64, try reader.take(checksum_len));
    // The module codecs protect the AST and semantic data. This checksum
    // also covers the association between each key and its payload.
    if (digest != std.hash.Wyhash.hash(0, data[checksum_len..])) return error.InvalidPack;
    errdefer self.disk_rows.clearRetainingCapacity();
    while (reader.remaining() != 0) {
        const key = std.mem.bytesToValue(u64, try reader.take(@sizeOf(u64)));
        const value = try reader.bytes();
        if (key % bucket_count != number or value.len > max_item or value.len == 0 or
            self.disk_rows.count() == max_rows) return error.InvalidPack;
        const row = try self.disk_rows.getOrPut(a, key);
        if (row.found_existing) return error.InvalidPack;
        row.value_ptr.* = value;
    }
    self.size = data.len;
    self.original = data;
    self.row_count = self.disk_rows.count();
    self.read_only.store(true, .release);
}

pub fn encode(self: *Bucket, a: Allocator) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    try buf.ensureTotalCapacityPrecise(a, self.size);
    try codec.putU64(&buf, a, 0);
    var original_rows = self.disk_rows.iterator();
    while (original_rows.next()) |row| {
        if (self.pending.contains(row.key_ptr.*)) continue;
        try codec.putU64(&buf, a, row.key_ptr.*);
        try codec.putBytes(&buf, a, row.value_ptr.*);
    }
    var updates = self.pending.iterator();
    while (updates.next()) |row| {
        try codec.putU64(&buf, a, row.key_ptr.*);
        try codec.putBytes(&buf, a, row.value_ptr.*);
    }
    std.debug.assert(buf.items.len == self.size);
    const digest = std.hash.Wyhash.hash(0, buf.items[checksum_len..]);
    @memcpy(buf.items[0..checksum_len], std.mem.asBytes(&digest));
    return buf.toOwnedSlice(a);
}
