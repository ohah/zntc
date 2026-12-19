//! Process-local owner IDs. Each ownership domain keeps its own sequence.
const std = @import("std");
const builtin = @import("builtin");

/// Zero means unassigned. Saturate permanently to avoid reusing an old ID.
pub fn next(sequence: *std.atomic.Value(u64)) u64 {
    // The single-threaded wasm32 bundler cannot perform 64-bit atomics.
    // Keep the full ID width and only access raw storage without other threads.
    if (builtin.single_threaded) return nextSingle(&sequence.raw);

    var current = sequence.load(.monotonic);
    while (current != 0 and current != std.math.maxInt(u64)) {
        if (sequence.cmpxchgWeak(current, current + 1, .monotonic, .monotonic)) |actual| {
            current = actual;
        } else return current;
    }
    return 0;
}

fn nextSingle(sequence: *u64) u64 {
    const current = sequence.*;
    if (current == 0 or current == std.math.maxInt(u64)) return 0;
    sequence.* = current + 1;
    return current;
}

test "single-threaded owner IDs retain 64 bits and never wrap or reuse tokens" {
    var sequence: u64 = std.math.maxInt(u32);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u32)), nextSingle(&sequence));
    try std.testing.expectEqual(@as(u64, 1) << 32, nextSingle(&sequence));
    sequence = std.math.maxInt(u64) - 1;
    try std.testing.expectEqual(std.math.maxInt(u64) - 1, nextSingle(&sequence));
    try std.testing.expectEqual(0, nextSingle(&sequence));
    try std.testing.expectEqual(0, nextSingle(&sequence));
    try std.testing.expectEqual(std.math.maxInt(u64), sequence);
    sequence = 0;
    try std.testing.expectEqual(0, nextSingle(&sequence));
    try std.testing.expectEqual(0, sequence);
}
