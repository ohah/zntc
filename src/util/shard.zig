//! Which of a few maps with a lock of their own a string belongs to.

const std = @import("std");

/// `count` is a power of two. A string map uses the lowest bits of the same hash for the slot and
/// the highest seven to compare, so these come from the middle. With the lowest ones every key of a
/// map would want one of the few slots that end in the number of the map.
pub fn shardIndex(key: []const u8, comptime count: usize) usize {
    comptime std.debug.assert(std.math.isPowerOfTwo(count) and count <= 1 << 16);
    return @intCast((std.hash_map.hashString(key) >> 32) & (count - 1));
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
