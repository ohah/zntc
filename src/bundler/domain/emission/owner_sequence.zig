//! Process-local owner IDs. Each ownership domain keeps its own sequence.
const std = @import("std");
const builtin = @import("builtin");
const SpinLock = @import("../../../util/spin_lock.zig").SpinLock;

// On narrow targets the two domains share a lock, never their counters.
// All accesses to either counter go through the same compile-time branch.
var sequence_lock: SpinLock = .{};

/// Zero means unassigned. Saturate permanently to avoid reusing an old ID.
pub fn next(sequence: *std.atomic.Value(u64)) u64 {
    if (builtin.single_threaded) return nextSingle(&sequence.raw);
    if (comptime @bitSizeOf(usize) < @bitSizeOf(u64) or builtin.target.cpu.arch.isWasm())
        return nextLocked(sequence);

    var current = sequence.load(.monotonic);
    while (current != 0 and current != std.math.maxInt(u64)) {
        if (sequence.cmpxchgWeak(current, current + 1, .monotonic, .monotonic)) |actual| {
            current = actual;
        } else return current;
    }
    return 0;
}

fn nextLocked(sequence: *std.atomic.Value(u64)) u64 {
    sequence_lock.lock();
    defer sequence_lock.unlock();
    return nextSingle(&sequence.raw);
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

test "owner IDs cross the 32-bit boundary in independent sequences" {
    var first = std.atomic.Value(u64).init(std.math.maxInt(u32));
    var other = std.atomic.Value(u64).init(1);
    try std.testing.expectEqual(std.math.maxInt(u32), next(&first));
    try std.testing.expectEqual(1, next(&other));
    try std.testing.expectEqual(@as(u64, 1) << 32, next(&first));
    var unassigned = std.atomic.Value(u64).init(0);
    try std.testing.expectEqual(0, next(&unassigned));
    try std.testing.expectEqual(0, next(&unassigned));
}

test "owner IDs under the 32-bit lock stay unique through concurrent saturation" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const Worker = struct {
        fn run(counter: *std.atomic.Value(u64), start: *std.atomic.Value(u32), ids: []u64) void {
            while (start.load(.acquire) == 0) std.atomic.spinLoopHint();
            // Exercise the fallback even when the test host has 64-bit atomics.
            for (ids) |*id| id.* = nextLocked(counter);
        }
    };
    const available = 1000;
    const first: u64 = std.math.maxInt(u64) - available;
    var sequence = std.atomic.Value(u64).init(first);
    var results: [4][256]u64 = undefined;
    {
        var start = std.atomic.Value(u32).init(0);
        var threads: [results.len]std.Thread = undefined;
        var spawned: usize = 0;
        defer {
            start.store(1, .release);
            for (threads[0..spawned]) |thread| thread.join();
        }
        for (&threads, &results) |*thread, *ids| {
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &sequence, &start, ids });
            spawned += 1;
        }
    }
    var seen: [available]bool = @splat(false);
    var exhausted: usize = 0;
    for (&results) |*ids| {
        for (ids) |id| {
            if (id == 0) {
                exhausted += 1;
                continue;
            }
            try std.testing.expect(id >= first and id < std.math.maxInt(u64));
            const index: usize = @intCast(id - first);
            try std.testing.expect(!seen[index]);
            seen[index] = true;
        }
    }
    try std.testing.expectEqual(results.len * results[0].len - available, exhausted);
    try std.testing.expectEqual(0, nextLocked(&sequence));
    try std.testing.expectEqual(std.math.maxInt(u64), sequence.raw);
}
