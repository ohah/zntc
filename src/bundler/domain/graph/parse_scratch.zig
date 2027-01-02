//! One scan range owns the temporary storage for parsing its files in order.
//! Each file still has its own arena header. In particular, if relocation
//! fails, the module keeps its arena header and adopts all the live blocks.
const std = @import("std");
const Scratch = @This();
const Arena = std.heap.ArenaAllocator;
const retained_limit = 256 * 1024;

previous: Arena.State = .init,

/// The transformer reads the live parse tree while checking a candidate.
/// Its temporary proofs must never share blocks with the parse result:
/// relocation can transfer the latter to the installed module.
pub const Worker = struct {
    repeated: @import("repeated_parse.zig") = .{},
    parse: Scratch = .{},
    transform: Scratch = .{},
    aliases: @import("../../../util/relocation.zig").Relocation.Index = .empty,

    pub fn deinit(self: Worker, allocator: std.mem.Allocator) void {
        self.repeated.deinit(allocator);
        self.parse.deinit(allocator);
        self.transform.deinit(allocator);
        var aliases = self.aliases;
        aliases.deinit(allocator);
    }
};

pub fn deinit(self: Scratch, allocator: std.mem.Allocator) void {
    self.previous.promote(allocator).deinit();
}

/// Reset on demand. The last file in a range never pays to coalesce its blocks.
pub fn take(self: *Scratch, allocator: std.mem.Allocator) Arena {
    var step = self.previous.promote(allocator);
    self.previous = .init;
    if (step.state.used_list != null) _ = step.reset(.retain_capacity);
    return step;
}

/// Call after moving the result to the module. Don't hold a large dependency's
/// working set while resolving its imports or waiting for another file.
pub fn release(self: *Scratch, step: *Arena) void {
    if (step.queryCapacity() > retained_limit) {
        step.deinit();
    } else {
        self.previous = step.state;
    }
    step.state = .init;
}

test "parse scratch reuses storage but never borrows an adopted result or retains a large file" {
    const a = std.testing.allocator;
    var scratch: Scratch = .{};
    defer scratch.deinit(a);
    var first = scratch.take(a);
    const address = @intFromPtr((try first.allocator().alloc(u8, 4096)).ptr);
    scratch.release(&first);
    try std.testing.expectEqual(0, first.queryCapacity());

    var second = scratch.take(a);
    const source = try second.allocator().dupe(u8, "export const answer = 42;");
    try std.testing.expectEqual(address, @intFromPtr(source.ptr));
    var module = Arena.init(a);
    defer module.deinit();
    @import("../../../util/relocation.zig").adopt(&module, &second);
    scratch.release(&second);

    var large = scratch.take(a);
    try std.testing.expectEqual(0, large.queryCapacity());
    @memset(try large.allocator().alloc(u8, retained_limit + 1), 'x');
    scratch.release(&large);
    const last = scratch.take(a);
    defer last.deinit();
    try std.testing.expectEqual(0, last.queryCapacity());
    try std.testing.expectEqualStrings("export const answer = 42;", source);
}

test "transform scratch is reused independently of an adopted parse result" {
    const a = std.testing.allocator;
    var worker: Worker = .{};
    defer worker.deinit(a);
    var parse = worker.parse.take(a);
    const result = try parse.allocator().dupe(u8, "installed");
    var work = worker.transform.take(a);
    const temporary = try work.allocator().alloc(u8, 4096);
    const address = @intFromPtr(temporary.ptr);
    @memset(temporary, 1);
    worker.transform.release(&work);

    var module = Arena.init(a);
    defer module.deinit();
    @import("../../../util/relocation.zig").adopt(&module, &parse);
    worker.parse.release(&parse);
    var next = worker.parse.take(a);
    defer next.deinit();
    try std.testing.expectEqual(0, next.queryCapacity());
    var proof = worker.transform.take(a);
    defer proof.deinit();
    const bytes = try proof.allocator().alloc(u8, 4096);
    try std.testing.expectEqual(address, @intFromPtr(bytes.ptr));
    @memset(bytes, 2);
    try std.testing.expectEqualStrings("installed", result);
}
