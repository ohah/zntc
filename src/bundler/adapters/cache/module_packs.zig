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

const Record = struct {
    bytes: []const u8,
    staged: bool,
};

mutex: Io.Mutex = .init,
opened: bool = false,
original: ?[]u8 = null,
// Entries read from disk borrow original. New entries share a lifetime
// but must stay at stable addresses even when the index grows.
writes: ?std.heap.ArenaAllocator = null,
index: std.AutoHashMapUnmanaged(u64, Record) = .empty,
size: usize = checksum_len,
dirty: bool = false,

/// Called under this bucket's lock. Readers can keep the resulting slice
/// through publication, until discovery has joined all workers.
pub fn stage(self: *Bucket, backing: Allocator, bytes: []const u8) ![]const u8 {
    if (self.writes == null) self.writes = .init(backing);
    return self.writes.?.allocator().dupe(u8, bytes);
}

pub fn deinit(self: *Bucket, a: Allocator) void {
    if (self.writes) |*arena| arena.deinit();
    self.index.deinit(a);
    if (self.original) |bytes| a.free(bytes);
}

/// On success the index takes ownership of data.
pub fn decode(self: *Bucket, a: Allocator, data: []u8, number: usize) !void {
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
        try self.index.put(a, key, .{ .bytes = value, .staged = false });
    }
    self.size = data.len;
    self.original = data;
}

pub fn encode(self: *Bucket, a: Allocator) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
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
    return buf.toOwnedSlice(a);
}
