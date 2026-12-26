//! File dependencies outside the JavaScript module registry. The owner lives
//! as long as the decisions that depend on these reads (resolver or build).
const std = @import("std");
const SpinLock = @import("../../../util/spin_lock.zig").SpinLock;
const Allocator = std.mem.Allocator;

pub const InputSet = struct {
    allocator: Allocator,
    paths: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// Every package.json that is there but cannot be used.
    broken: std.StringArrayHashMapUnmanaged(Broken) = .empty,
    lock: SpinLock = .{},
    incomplete: bool = false,

    /// `reason` is static text. Without a `line` the file could not be read.
    pub const Broken = struct { reason: []const u8, line: u32 = 0, column: u32 = 0, offset: u32 = 0, length: u32 = 0 };

    pub fn deinit(self: *InputSet) void {
        for (self.paths.keys()) |path| self.allocator.free(path);
        self.paths.deinit(self.allocator);
        self.broken.deinit(self.allocator);
    }

    /// Null when the file is fine (again). `add` owns the path.
    pub fn setBroken(self: *InputSet, path: []const u8, broken: ?Broken) !void {
        self.lock.lock();
        defer self.lock.unlock();
        if (broken) |problem| {
            const owned = self.paths.getKey(path) orelse return;
            try self.broken.put(self.allocator, owned, problem);
        } else _ = self.broken.orderedRemove(path);
    }

    pub fn add(self: *InputSet, path: []const u8) !void {
        self.lock.lock();
        defer self.lock.unlock();
        // Some optional file probes swallow errors. Never publish an output
        // based on a partial record of their inputs, even on allocation failure.
        errdefer self.incomplete = true;
        if (self.paths.contains(path)) return;
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.paths.putNoClobber(self.allocator, owned, {});
    }

    /// Only call once discovery workers have joined. Order does not depend on
    /// which resolver worker entered the critical section first.
    pub fn ordered(self: *InputSet) ![]const []const u8 {
        if (self.incomplete) return error.OutOfMemory;
        // `sort` of the map is an insertion sort, too slow for the files of a large app.
        self.paths.sortUnstable(struct {
            keys: []const []const u8,
            pub fn lessThan(ctx: @This(), i: usize, j: usize) bool {
                return std.mem.lessThan(u8, ctx.keys[i], ctx.keys[j]);
            }
        }{ .keys = self.paths.keys() });
        return self.paths.keys();
    }

    pub fn merge(self: *InputSet, other: *InputSet) !void {
        if (other.incomplete) return error.OutOfMemory;
        for (other.paths.keys()) |path| try self.add(path);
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
