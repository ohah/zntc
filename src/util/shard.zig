//! Which of a few maps with a lock of their own a string belongs to.

const std = @import("std");

/// Borrowed for a single operation. Only the slice goes into the string
/// map, which uses the same standard hash when it grows.
pub const StringKey = struct {
    bytes: []const u8,
    hash_value: u64,

    pub fn init(bytes: []const u8) StringKey {
        return .{ .bytes = bytes, .hash_value = std.hash_map.hashString(bytes) };
    }

    /// The map uses the low bits for the slot and the top seven for the
    /// fingerprint. Pick the shard from the middle to keep both independent.
    pub fn index(self: StringKey, comptime count: usize) usize {
        comptime std.debug.assert(std.math.isPowerOfTwo(count) and count <= 1 << 16);
        return @intCast((self.hash_value >> 32) & (count - 1));
    }

    pub const Adapter = struct {
        pub fn hash(_: Adapter, key: StringKey) u64 {
            return key.hash_value;
        }

        pub fn eql(_: Adapter, key: StringKey, stored: []const u8) bool {
            return std.hash_map.eqlString(key.bytes, stored);
        }
    };
};

pub fn shardIndex(key: []const u8, comptime count: usize) usize {
    return StringKey.init(key).index(count);
}

test "the keys of one shard differ in the bits that choose a slot of its map" {
    var low_bits: std.StaticBitSet(16) = .empty;
    var used: std.StaticBitSet(16) = .empty;
    var buffer: [32]u8 = undefined;
    for (0..2000) |i| {
        const key = try std.fmt.bufPrint(&buffer, "/project/src/file{d}.js", .{i});
        const shard = shardIndex(key, 16);
        used.set(shard);
        if (shard == 3) low_bits.set(@intCast(std.hash_map.hashString(key) & 15));
    }
    try std.testing.expectEqual(16, used.count());
    try std.testing.expectEqual(16, low_bits.count());
}

test "matching hashes still compare bytes after embedded zeros" {
    var map: std.StringHashMapUnmanaged(u32) = .empty;
    defer map.deinit(std.testing.allocator);
    const key = StringKey.init("dir\x00./x\x00static_import");
    try map.put(std.testing.allocator, key.bytes, 42);
    try std.testing.expectEqual(42, map.getAdapted(key, StringKey.Adapter{}).?);
    const collision = StringKey{ .bytes = "dir\x00./y\x00static_import", .hash_value = key.hash_value };
    try std.testing.expect(map.getAdapted(collision, StringKey.Adapter{}) == null);
}
