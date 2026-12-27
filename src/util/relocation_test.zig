const std = @import("std");
const Allocator = std.mem.Allocator;
const Relocation = @import("relocation.zig").Relocation;

test "published edits keep the owner allocator and shared data after scratch is released" {
    var retained = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer retained.deinit();
    const source = try retained.allocator().dupe(u8, "previous");
    const Output = struct { allocator: Allocator, text: []u8, same: []const u8 };
    var result: Output = undefined;
    {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        const value = try scratch.allocator().dupe(u8, "current");
        result = .{ .allocator = scratch.allocator(), .text = value, .same = value };
        try Relocation.publish(&scratch, &retained, &result);
        try std.testing.expect(result.text.ptr != value.ptr);
    }
    try std.testing.expect(result.allocator.ptr == retained.allocator().ptr);
    const more = try result.allocator.dupe(u8, "later");
    result.text[0] = 'C';
    try std.testing.expectEqualStrings("Current", result.same);
    try std.testing.expectEqualStrings("previous", source);
    try std.testing.expectEqualStrings("later", more);
}

test "published edits leave the owner untouched on partial allocation failure" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    var retained = std.heap.ArenaAllocator.init(failing.allocator());
    defer retained.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var staged = .{
        .first = try scratch.allocator().dupe(u8, "first"),
        .second = try scratch.allocator().alloc(u8, 4096),
    };
    @memset(staged.second, 1);
    try std.testing.expectError(error.OutOfMemory, Relocation.publish(&scratch, &retained, &staged));
    try std.testing.expectEqual(0, retained.queryCapacity());
}
