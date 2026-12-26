//! File dependencies outside the JavaScript module registry. The owner lives
//! as long as the decisions that depend on these reads (resolver or build).
const std = @import("std");
const SpinLock = @import("../../../util/spin_lock.zig").SpinLock;
const shardIndex = @import("../../../util/shard.zig").shardIndex;
const Allocator = std.mem.Allocator;

pub const InputSet = struct {
    allocator: Allocator,
    /// Every thread that resolves an import adds each name that it looks for.
    shards: [16]Shard = @splat(.{}),
    /// Every package.json that is there but cannot be used.
    broken: std.StringArrayHashMapUnmanaged(Broken) = .empty,
    broken_lock: SpinLock = .{},
    incomplete: std.atomic.Value(bool) = .init(false),
    sorted: std.ArrayList([]const u8) = .empty,

    const Shard = struct {
        lock: SpinLock align(std.atomic.cache_line) = .{},
        paths: std.StringHashMapUnmanaged(void) = .empty,
    };

    /// `reason` is static text. Without a `line` the file could not be read.
    pub const Broken = struct { reason: []const u8, line: u32 = 0, column: u32 = 0, offset: u32 = 0, length: u32 = 0 };

    pub fn deinit(self: *InputSet) void {
        for (&self.shards) |*shard| {
            var it = shard.paths.keyIterator();
            while (it.next()) |path| self.allocator.free(path.*);
            shard.paths.deinit(self.allocator);
        }
        self.sorted.deinit(self.allocator);
        self.broken.deinit(self.allocator);
    }

    fn shardOf(self: *const InputSet, path: []const u8) *Shard {
        return &@constCast(self).shards[shardIndex(path, 16)];
    }

    pub fn contains(self: *const InputSet, path: []const u8) bool {
        const shard = self.shardOf(path);
        shard.lock.lock();
        defer shard.lock.unlock();
        return shard.paths.contains(path);
    }

    /// Null when the file is fine (again). `add` owns the path.
    pub fn setBroken(self: *InputSet, path: []const u8, broken: ?Broken) !void {
        const owned = if (broken != null) owned: {
            const shard = self.shardOf(path);
            shard.lock.lock();
            defer shard.lock.unlock();
            break :owned shard.paths.getKey(path) orelse return;
        } else path;
        self.broken_lock.lock();
        defer self.broken_lock.unlock();
        if (broken) |problem| {
            try self.broken.put(self.allocator, owned, problem);
        } else _ = self.broken.orderedRemove(path);
    }

    pub fn add(self: *InputSet, path: []const u8) !void {
        // Some optional file probes swallow errors. Never publish an output
        // based on a partial record of their inputs, even on allocation failure.
        errdefer self.incomplete.store(true, .monotonic);
        const shard = self.shardOf(path);
        shard.lock.lock();
        defer shard.lock.unlock();
        if (shard.paths.contains(path)) return;
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try shard.paths.putNoClobber(self.allocator, owned, {});
    }

    /// Only call once discovery workers have joined. Order does not depend on
    /// which resolver worker entered the critical section first. Valid until the next `add`.
    pub fn ordered(self: *InputSet) ![]const []const u8 {
        if (self.incomplete.load(.monotonic)) return error.OutOfMemory;
        var count: usize = 0;
        for (&self.shards) |*shard| count += shard.paths.count();
        // Nothing is ever taken out, so the number tells whether the list is still right.
        if (self.sorted.items.len == count) return self.sorted.items;
        self.sorted.clearRetainingCapacity();
        try self.sorted.ensureTotalCapacity(self.allocator, count);
        for (&self.shards) |*shard| {
            var it = shard.paths.keyIterator();
            while (it.next()) |path| self.sorted.appendAssumeCapacity(path.*);
        }
        std.mem.sortUnstable([]const u8, self.sorted.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return self.sorted.items;
    }

    pub fn merge(self: *InputSet, other: *InputSet) !void {
        if (other.incomplete.load(.monotonic)) return error.OutOfMemory;
        for (&other.shards) |*shard| {
            var it = shard.paths.keyIterator();
            while (it.next()) |path| try self.add(path.*);
        }
        for (other.broken.keys(), other.broken.values()) |path, problem| try self.setBroken(path, problem);
    }
};

test "auxiliary paths own temporary names, deduplicate and survive child destruction" {
    const a = std.testing.allocator;
    var parent = InputSet{ .allocator = a };
    defer parent.deinit();
    {
        var child = InputSet{ .allocator = a };
        defer child.deinit();
        var name = "b.js".*;
        try child.add(&name);
        name[0] = 'a';
        try child.add(&name);
        try parent.merge(&child);
        try parent.add("b.js");
    }
    const paths = try parent.ordered();
    try std.testing.expectEqual(2, paths.len);
    try std.testing.expectEqualStrings("a.js", paths[0]);
    try std.testing.expectEqualStrings("b.js", paths[1]);
    try parent.add("c.js");
    try parent.add("a.js");
    try std.testing.expectEqual(3, (try parent.ordered()).len);
}

test "a swallowed probe allocation failure makes the input snapshot fail closed" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var inputs = InputSet{ .allocator = failing.allocator() };
    defer inputs.deinit();
    inputs.add("metadata") catch {};
    try std.testing.expectError(error.OutOfMemory, inputs.ordered());
}
