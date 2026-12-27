//! Scratch space for a single worker emitting a range of modules. The emitted
//! code, mappings and names belong to the output allocator. Only temporaries
//! that previously died at the end of emitModule may use this arena.
const std = @import("std");
const ModuleScratch = @This();

arena: std.heap.ArenaAllocator,

/// A large dependency must not pin its working set for the rest of the batch.
const retained_bytes = 256 * 1024;

pub fn init(allocator: std.mem.Allocator) ModuleScratch {
    return .{ .arena = .init(allocator) };
}

pub fn deinit(self: *ModuleScratch) void {
    self.arena.deinit();
}

pub fn beginModule(self: *ModuleScratch) std.mem.Allocator {
    // If both resize and replacement allocation fail, reset keeps the
    // original block. Drop it so even that path respects the limit.
    if (!self.arena.reset(.{ .retain_with_limit = retained_bytes })) {
        _ = self.arena.reset(.free_all);
    }
    return self.arena.allocator();
}

test "module scratch reuses a small allocation and sheds an outlier" {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var scratch = ModuleScratch.init(backing.allocator());
    defer scratch.deinit();
    for (0..500) |_| {
        _ = try scratch.beginModule().alloc(u8, 8192);
    }
    try std.testing.expectEqual(1, backing.allocations);
    _ = try scratch.beginModule().alloc(u8, retained_bytes * 4);
    const fresh = scratch.beginModule();
    try std.testing.expect(scratch.arena.queryCapacity() <= retained_bytes);
    _ = try fresh.alloc(u8, 8192);
}

test "a failed shrink does not leave a large module resident" {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = 1,
        .resize_fail_index = 0,
    });
    var scratch = ModuleScratch.init(backing.allocator());
    defer scratch.deinit();
    _ = try scratch.beginModule().alloc(u8, retained_bytes * 4);
    _ = scratch.beginModule();
    try std.testing.expect(backing.has_induced_failure);
    try std.testing.expectEqual(0, scratch.arena.queryCapacity());
}
