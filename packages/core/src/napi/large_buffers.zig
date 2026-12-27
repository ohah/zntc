//! On macOS, return large temporary buffers to the VM as soon as their
//! build phase ends. Small objects keep using the thread-safe libc heap.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

// At smaller sizes mapping each allocation adds substantial syscall overhead.
const threshold = 2 * 1024 * 1024;

pub const allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
};

inline fn backing(len: usize) Allocator {
    return if (len >= threshold) std.heap.page_allocator else std.heap.c_allocator;
}

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    return backing(len).rawAlloc(len, alignment, ra);
}

// free uses the current length to identify the owner. Across the threshold
// Allocator.realloc must allocate from the new owner and free the old slice.
fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ra: usize) bool {
    if ((memory.len >= threshold) != (len >= threshold)) return false;
    return backing(memory.len).rawResize(memory, alignment, len, ra);
}

fn remap(_: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
    if ((memory.len >= threshold) != (len >= threshold)) return null;
    return backing(memory.len).rawRemap(memory, alignment, len, ra);
}

fn free(_: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
    backing(memory.len).rawFree(memory, alignment, ra);
}

test "large buffers preserve alignment, data and allocator ownership across both boundaries" {
    var data = try allocator.alignedAlloc(u8, .@"64", threshold - 1);
    defer allocator.free(data);
    @memset(data[0..256], 11);
    try std.testing.expect(!allocator.resize(data, threshold));
    try std.testing.expect(allocator.remap(data, threshold) == null);
    data = try allocator.realloc(data, threshold);
    try std.testing.expect(@intFromPtr(data.ptr) % std.heap.pageSize() == 0);
    data[threshold - 1] = 17;
    data = try allocator.realloc(data, threshold + 65536);
    try std.testing.expectEqual(17, data[threshold - 1]);
    data = try allocator.realloc(data, threshold);
    try std.testing.expectEqual(17, data[threshold - 1]);
    try std.testing.expect(!allocator.resize(data, threshold - 1));
    try std.testing.expect(allocator.remap(data, threshold - 1) == null);
    data = try allocator.realloc(data, 256);
    try std.testing.expect(@intFromPtr(data.ptr) % 64 == 0);
    for (data) |byte| try std.testing.expectEqual(11, byte);
}
