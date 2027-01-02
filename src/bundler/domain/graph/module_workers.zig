//! One step for each of many modules, on the worker threads of the build.
const std = @import("std");
const util = @import("../../../util/mod.zig");

/// Calls `step(context, index)` once for every index below `total` and returns after the last
/// call. A step may only write what no other step reads: then neither the order nor the number
/// of threads can show in the output. Without `io` all steps run on this thread.
pub fn forEach(
    io: ?std.Io,
    parallelism: usize,
    total: usize,
    context: anytype,
    comptime step: fn (@TypeOf(context), usize) void,
) void {
    const Range = struct {
        fn run(shared: @TypeOf(context), start: usize, end: usize) void {
            for (start..end) |index| step(shared, index);
        }
    };
    const threads = io orelse return Range.run(context, 0, total);
    if (total < 2) return Range.run(context, 0, total);
    var group: std.Io.Group = .init;
    const chunk = util.chunkSize(total, parallelism);
    var start: usize = 0;
    while (start < total) {
        const end = @min(start + chunk, total);
        group.async(threads, Range.run, .{ context, start, end });
        start = end;
    }
    group.await(threads) catch {};
}

/// Keeps the error of the lowest index, which is the one that a single thread would have met first.
pub fn FirstError(comptime Error: type) type {
    return struct {
        lock: util.SpinLock = .{},
        index: usize = std.math.maxInt(usize),
        value: ?Error = null,

        pub fn set(self: *@This(), index: usize, value: Error) void {
            self.lock.lock();
            defer self.lock.unlock();
            if (self.value != null and index >= self.index) return;
            self.index = index;
            self.value = value;
        }

        /// Call this after `forEach` has returned.
        pub fn check(self: *const @This()) Error!void {
            if (self.value) |value| return value;
        }
    };
}

test "workers that fail report the error of the first module" {
    const Fail = struct {
        fn step(first: *FirstError(error{ Third, Other }), index: usize) void {
            if (index == 3) first.set(index, error.Third) else if (index > 3) first.set(index, error.Other);
        }
    };
    for ([_]?std.Io{ null, std.testing.io }) |io| {
        var first: FirstError(error{ Third, Other }) = .{};
        try first.check();
        forEach(io, 4, 100, &first, Fail.step);
        try std.testing.expectError(error.Third, first.check());
    }
}

test "each module gets one step, with and without threads" {
    const Count = struct {
        fn step(counts: []u8, index: usize) void {
            counts[index] += 1;
        }
    };
    for ([_]?std.Io{ null, std.testing.io }) |io| for ([_]usize{ 0, 1, 2, 100 }) |total| {
        var counts: [100]u8 = @splat(0);
        forEach(io, 4, total, @as([]u8, &counts), Count.step);
        for (counts, 0..) |count, index| try std.testing.expectEqual(@as(u8, if (index < total) 1 else 0), count);
    };
}
