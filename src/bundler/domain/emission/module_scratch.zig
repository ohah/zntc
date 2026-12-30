//! Scratch space for a single worker emitting a range of modules. The emitted
//! code, mappings and names belong to the output allocator. Only temporaries
//! that previously died at the end of emitModule may use this arena.
const std = @import("std");
const ModuleScratch = @This();
const SourceMap = @import("../../../codegen/sourcemap.zig");

arena: std.heap.ArenaAllocator,
factories: FactoryNames = .{},
mappings: std.ArrayList(SourceMap.Mapping) = .empty,

/// One worker range or one chunk's update writer, after renames are final.
/// The names belong to the linker. Never carry these past a chunk boundary
/// or a graph edit. First use performs normal validation, in the same order
/// as an uncached lookup. Failures do not publish a name.
pub const FactoryNames = struct {
    esm: ?[]const u8 = null,
    cjs: ?[]const u8 = null,

    pub fn esmName(self: *FactoryNames, linker: anytype) ![]const u8 {
        if (self.esm) |name| return name;
        const name = try linker.esmFactoryRuntimeName();
        self.esm = name;
        return name;
    }

    pub fn cjsName(self: *FactoryNames, linker: anytype) ![]const u8 {
        if (self.cjs) |name| return name;
        const name = try linker.cjsFactoryRuntimeName();
        self.cjs = name;
        return name;
    }
};

/// A large dependency must not pin its working set for the rest of the batch.
const retained_bytes = 256 * 1024;

pub fn init(allocator: std.mem.Allocator) ModuleScratch {
    return .{ .arena = .init(allocator) };
}

pub fn deinit(self: *ModuleScratch) void {
    self.mappings.deinit(self.arena.child_allocator);
    self.arena.deinit();
}

// Point arrays grow interleaved with names and generated code. Growing
// them inside the arena strands old copies until the module is finished.
// Move only this array to the worker, never a builder's module-local state.
pub fn lendMappings(self: *ModuleScratch, sm: *SourceMap.SourceMapBuilder) void {
    std.debug.assert(sm.mappings.capacity == 0 and self.mappings.items.len == 0);
    sm.mapping_allocator = self.arena.child_allocator;
    sm.mappings = self.mappings;
    self.mappings = .empty;
}

pub fn reclaimMappings(self: *ModuleScratch, sm: *SourceMap.SourceMapBuilder) void {
    std.debug.assert(self.mappings.capacity == 0);
    self.mappings = sm.mappings;
    sm.mappings = .empty;
    sm.mapping_allocator = sm.allocator;
}

pub fn beginModule(self: *ModuleScratch) std.mem.Allocator {
    // Until here the serial join may still hold the preceding slice.
    if (self.mappings.capacity > retained_bytes / @sizeOf(SourceMap.Mapping))
        self.mappings.clearAndFree(self.arena.child_allocator)
    else
        self.mappings.clearRetainingCapacity();
    const remaining = retained_bytes - self.mappings.capacity * @sizeOf(SourceMap.Mapping);
    // If both resize and replacement allocation fail, reset keeps the
    // original block. Drop it so even that path respects the limit.
    if (!self.arena.reset(.{ .retain_with_limit = remaining })) {
        _ = self.arena.reset(.free_all);
    }
    return self.arena.allocator();
}

test "module mapping scratch keeps borrowed points until the next module and resets names" {
    const t = std.testing;
    var scratch = ModuleScratch.init(t.allocator);
    defer scratch.deinit();
    const Emit = struct {
        fn run(worker: *ModuleScratch, name: []const u8, line: u32) ![]const SourceMap.Mapping {
            var sm = SourceMap.SourceMapBuilder.init(worker.beginModule());
            worker.lendMappings(&sm);
            defer worker.reclaimMappings(&sm);
            const id = try sm.addName(name);
            try t.expectEqual(0, id);
            for (0..128) |i| try sm.addMapping(.{
                .generated_line = line,
                .generated_column = @intCast(i),
                .original_line = line,
                .original_column = @intCast(i + 1),
                .name_index = id,
            });
            return sm.mappings.items;
        }
    };
    const first = try Emit.run(&scratch, "before", 7);
    const address = @intFromPtr(first.ptr);
    try t.expectEqual(7, first[127].generated_line);
    try t.expectEqual(128, first[127].original_column);
    const next = try Emit.run(&scratch, "after", 0);
    try t.expectEqual(address, @intFromPtr(next.ptr));
    try t.expectEqual(128, next.len);
    try t.expectEqual(0, next[0].generated_line);
    try t.expectEqual(0, next[127].name_index);

    // Both buffers share one retention budget. A large point array is
    // still available to the serial join, then released on the next reset.
    const arena = scratch.beginModule();
    _ = try arena.alloc(u8, retained_bytes);
    try t.expect(scratch.mappings.capacity > 0);
    _ = scratch.beginModule();
    try t.expect(scratch.arena.queryCapacity() + scratch.mappings.capacity * @sizeOf(SourceMap.Mapping) <= retained_bytes);
    {
        var sm = SourceMap.SourceMapBuilder.init(scratch.arena.allocator());
        scratch.lendMappings(&sm);
        defer scratch.reclaimMappings(&sm);
        try sm.mappings.ensureTotalCapacity(sm.mapping_allocator, retained_bytes / @sizeOf(SourceMap.Mapping) + 1);
    }
    try t.expect(scratch.mappings.capacity > retained_bytes / @sizeOf(SourceMap.Mapping));
    _ = scratch.beginModule();
    try t.expectEqual(0, scratch.mappings.capacity);
}

test "module mapping scratch reclaims a growing buffer after allocation failure" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var scratch = ModuleScratch.init(allocator);
            defer scratch.deinit();
            var sm = SourceMap.SourceMapBuilder.init(scratch.beginModule());
            scratch.lendMappings(&sm);
            defer scratch.reclaimMappings(&sm);
            for (0..100) |i| try sm.addMapping(.{
                .generated_line = 0,
                .generated_column = @intCast(i),
                .original_line = 1,
                .original_column = @intCast(i),
            });
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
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

test "factory names validate lazily once per range and retry failures" {
    const Probe = struct {
        esm_calls: usize = 0,
        cjs_calls: usize = 0,
        invalid: bool = true,

        fn esmFactoryRuntimeName(self: *@This()) ![]const u8 {
            self.esm_calls += 1;
            if (self.invalid) return error.EsmRuntimeFactoryIdentityInvalid;
            return "__esm$1";
        }

        fn cjsFactoryRuntimeName(self: *@This()) ![]const u8 {
            self.cjs_calls += 1;
            return "__commonJS$1";
        }
    };
    var probe: Probe = .{};
    {
        var scratch = ModuleScratch.init(std.testing.allocator);
        defer scratch.deinit();
        try std.testing.expectError(error.EsmRuntimeFactoryIdentityInvalid, scratch.factories.esmName(&probe));
        try std.testing.expectEqual(0, probe.cjs_calls);
        probe.invalid = false;
        for (0..1000) |_| {
            _ = scratch.beginModule();
            try std.testing.expectEqualStrings("__esm$1", try scratch.factories.esmName(&probe));
            try std.testing.expectEqualStrings("__commonJS$1", try scratch.factories.cjsName(&probe));
        }
        try std.testing.expectEqual(2, probe.esm_calls);
        try std.testing.expectEqual(1, probe.cjs_calls);
    }
    probe.invalid = true;
    var next: FactoryNames = .{};
    try std.testing.expectError(error.EsmRuntimeFactoryIdentityInvalid, next.esmName(&probe));
}
