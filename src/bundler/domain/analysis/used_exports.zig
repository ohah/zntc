//! The exports that something reads. Each row leads to the row that was added before it for the same
//! file, so the names of one file are found without a look at all others.

const std = @import("std");
const symbols = @import("../symbol/symbol.zig");
const Allocator = std.mem.Allocator;

pub const UsedExports = struct {
    const none = std.math.maxInt(u32);

    rows: std.ArrayHashMapUnmanaged(symbols.ExportKey, u32, symbols.ExportKeyArrayContext, true) = .empty,
    /// By module, its last row.
    last: []u32,
    names: std.heap.ArenaAllocator,

    pub fn init(a: Allocator, modules: usize) Allocator.Error!UsedExports {
        const last = try a.alloc(u32, modules);
        @memset(last, none);
        return .{ .last = last, .names = .init(a) };
    }

    pub fn deinit(self: *UsedExports, a: Allocator) void {
        self.rows.deinit(a);
        a.free(self.last);
        self.names.deinit();
    }

    pub fn count(self: *const UsedExports) usize {
        return self.rows.count();
    }

    pub fn contains(self: *const UsedExports, module: u32, name: []const u8) bool {
        return self.rows.contains(.{ .module_index = module, .name = name });
    }

    /// Copies a new name. False if it was there already.
    pub fn add(self: *UsedExports, a: Allocator, module: u32, name: []const u8) Allocator.Error!bool {
        const slot = try self.rows.getOrPut(a, .{ .module_index = module, .name = name });
        if (slot.found_existing) return false;
        // Without its copy the row would keep a name of the caller.
        errdefer _ = self.rows.pop();
        slot.key_ptr.name = try self.names.allocator().dupe(u8, name);
        slot.value_ptr.* = none;
        if (module < self.last.len) {
            slot.value_ptr.* = self.last[module];
            self.last[module] = @intCast(slot.index);
        }
        return true;
    }

    /// The names of one file, the newest first. Adding others meanwhile is allowed.
    pub fn of(self: *const UsedExports, module: u32) Iterator {
        return .{ .used = self, .next_row = if (module < self.last.len) self.last[module] else none };
    }

    pub const Iterator = struct {
        used: *const UsedExports,
        next_row: u32,

        pub fn next(self: *Iterator) ?[]const u8 {
            if (self.next_row == none) return null;
            const row = self.next_row;
            self.next_row = self.used.rows.values()[row];
            return self.used.rows.keys()[row].name;
        }
    };
};

fn fillUsed(a: Allocator) !void {
    var used = try UsedExports.init(a, 3);
    defer used.deinit(a);
    var text = "first".*;
    try std.testing.expect(try used.add(a, 1, &text));
    try std.testing.expect(!try used.add(a, 1, "first"));
    // The row has its own copy of the name.
    text = "other".*;
    try std.testing.expect(used.contains(1, "first") and !used.contains(1, "other") and !used.contains(2, "first"));
    try std.testing.expect(try used.add(a, 2, "first"));
    for (0..40) |i| {
        var buffer: [8]u8 = undefined;
        try std.testing.expect(try used.add(a, 0, std.fmt.bufPrint(&buffer, "n{d}", .{i}) catch unreachable));
    }
    try std.testing.expect(try used.add(a, 1, "second"));
    // A module the graph got later has names, but no list.
    try std.testing.expect(try used.add(a, 9, "late"));
    try std.testing.expect(used.contains(9, "late"));
    var late = used.of(9);
    try std.testing.expect(late.next() == null);

    var names = used.of(1);
    try std.testing.expectEqualStrings("second", names.next().?);
    try std.testing.expectEqualStrings("first", names.next().?);
    try std.testing.expect(names.next() == null);
    var many = used.of(0);
    var seen: usize = 0;
    while (many.next()) |_| seen += 1;
    try std.testing.expectEqual(40, seen);
    try std.testing.expectEqual(44, used.count());
}

test "a file has the names that were added for it" {
    try fillUsed(std.testing.allocator);
}

test "a name that could not be copied is not in the table" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, fillUsed, .{});
}
