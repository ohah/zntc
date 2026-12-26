//! What the code of development bundles calls modules (`Module.dev_number`).
const std = @import("std");

/// The numbers of one watch session. Code of earlier builds is reused and contains them, so a path
/// keeps its number, also after it was gone, and no other path gets that number.
pub const ModuleNumbers = struct {
    by_path: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn deinit(self: *ModuleNumbers, allocator: std.mem.Allocator) void {
        var paths = self.by_path.keyIterator();
        while (paths.next()) |path| allocator.free(path.*);
        self.by_path.deinit(allocator);
    }

    pub fn of(self: *ModuleNumbers, allocator: std.mem.Allocator, path: []const u8) !u32 {
        if (self.by_path.get(path)) |number| return number;
        const key = try allocator.dupe(u8, path);
        errdefer allocator.free(key);
        const number = self.by_path.count() + 1;
        try self.by_path.put(allocator, key, number);
        return number;
    }
};

test ModuleNumbers {
    const allocator = std.testing.allocator;
    var numbers: ModuleNumbers = .{};
    defer numbers.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), try numbers.of(allocator, "/a.js"));
    try std.testing.expectEqual(@as(u32, 2), try numbers.of(allocator, "/b.js"));
    try std.testing.expectEqual(@as(u32, 1), try numbers.of(allocator, "/a.js"));
    try std.testing.expectEqual(@as(u32, 3), try numbers.of(allocator, "/c.js"));
}
