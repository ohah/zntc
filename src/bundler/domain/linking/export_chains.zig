//! Where the exports that were asked for so far end. Each importer of a barrel and each phase of a
//! build asks for the same names again, in part on several threads at once. All of them ask for a
//! few names, such as `jsx`, so nobody takes a lock: an end never changes once it is stored.

const std = @import("std");
const symbols = @import("../symbol/symbol.zig");
const Allocator = std.mem.Allocator;
const ExportKey = symbols.ExportKey;

pub fn ExportChains(comptime End: type) type {
    return struct {
        const Self = @This();

        const Entry = struct {
            hash: u64,
            key: ExportKey,
            end: ?End,

            fn has(self: *const Entry, hash: u64, key: ExportKey) bool {
                return self.hash == hash and symbols.ExportKeyContext.eql(.{}, self.key, key);
            }
        };

        /// At least half of the slots stay empty, so every search ends. When the other half is used a
        /// larger table takes the place of this one, which then is only read.
        const Table = struct {
            older: ?*const Table,
            used: std.atomic.Value(usize) = .init(0),
            slots: []std.atomic.Value(?*const Entry),

            fn create(a: Allocator, size: usize, older: ?*const Table) Allocator.Error!*Table {
                const self = try a.create(Table);
                self.* = .{ .older = older, .slots = try a.alloc(std.atomic.Value(?*const Entry), size) };
                @memset(self.slots, .init(null));
                return self;
            }

            fn get(self: *const Table, hash: u64, key: ExportKey) ?*const Entry {
                const mask = self.slots.len - 1;
                var slot = @as(usize, @truncate(hash)) & mask;
                while (self.slots[slot].load(.acquire)) |entry| : (slot = (slot + 1) & mask) {
                    if (entry.has(hash, key)) return entry;
                }
                return null;
            }

            /// False if there is no room.
            fn put(self: *Table, entry: *const Entry) bool {
                if (self.used.fetchAdd(1, .monotonic) >= self.slots.len / 2) {
                    _ = self.used.fetchSub(1, .monotonic);
                    return false;
                }
                const mask = self.slots.len - 1;
                var slot = @as(usize, @truncate(entry.hash)) & mask;
                while (self.slots[slot].cmpxchgStrong(null, entry, .release, .acquire)) |other| : (slot = (slot + 1) & mask) {
                    // Another thread can have followed the same chain.
                    if (!other.?.has(entry.hash, entry.key)) continue;
                    _ = self.used.fetchSub(1, .monotonic);
                    break;
                }
                return true;
            }
        };

        /// For all of this. Several threads can use it.
        arena: std.heap.ArenaAllocator,
        newest: std.atomic.Value(*Table),
        is_growing: std.atomic.Value(bool) = .init(false),

        /// `expected` is the number of different names, as far as it is known.
        pub fn create(a: Allocator, expected: usize) Allocator.Error!*Self {
            var arena: std.heap.ArenaAllocator = .init(a);
            errdefer arena.deinit();
            const table: *Table = try .create(arena.allocator(), std.math.ceilPowerOfTwo(usize, @max(expected, 32) *| 2) catch return error.OutOfMemory, null);
            const self = try arena.allocator().create(Self);
            self.* = .{ .arena = arena, .newest = .init(table) };
            return self;
        }

        pub fn destroy(self: *Self) void {
            const arena = self.arena;
            arena.deinit();
        }

        /// Null if nobody asked before. The end of an export that does not exist is null as well.
        pub fn get(self: *const Self, key: ExportKey) ??End {
            const hash = symbols.ExportKeyContext.hash(.{}, key);
            var next: ?*const Table = self.newest.load(.acquire);
            while (next) |table| : (next = table.older) if (table.get(hash, key)) |entry| return entry.end;
            return null;
        }

        /// Copies the name. Without memory the end is calculated again next time.
        pub fn put(self: *Self, key: ExportKey, end: ?End) void {
            const a = self.arena.allocator();
            const entry = a.create(Entry) catch return;
            entry.* = .{
                .hash = symbols.ExportKeyContext.hash(.{}, key),
                .key = .{ .module_index = key.module_index, .name = a.dupe(u8, key.name) catch return },
                .end = end,
            };
            const table = self.newest.load(.acquire);
            if (table.put(entry)) return;
            // One thread makes the larger table. What the others have found meanwhile is found again.
            if (self.is_growing.swap(true, .acquire)) return;
            defer self.is_growing.store(false, .release);
            if (self.newest.load(.acquire) != table) return;
            const larger = Table.create(a, table.slots.len *| 4, table) catch return;
            _ = larger.put(entry);
            self.newest.store(larger, .release);
        }
    };
}

test "an end is found under its module and name, also when it does not exist" {
    const Chains = ExportChains(u32);
    const chains = try Chains.create(std.testing.allocator, 0);
    defer chains.destroy();
    var name = "value".*;
    chains.put(.{ .module_index = 1, .name = &name }, 7);
    chains.put(.{ .module_index = 2, .name = &name }, null);
    chains.put(.{ .module_index = 1, .name = &name }, 9);
    name = "other".*;
    try std.testing.expectEqual(@as(??u32, 7), chains.get(.{ .module_index = 1, .name = "value" }));
    try std.testing.expect(chains.get(.{ .module_index = 2, .name = "value" }).? == null);
    try std.testing.expect(chains.get(.{ .module_index = 1, .name = "other" }) == null);
    try std.testing.expect(chains.get(.{ .module_index = 3, .name = "value" }) == null);
}

test "an end that does not fit in memory is not stored" {
    for (0..6) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const chains = ExportChains(u32).create(failing.allocator(), 0) catch continue;
        defer chains.destroy();
        for (0..200) |i| {
            const module: u32 = @intCast(i);
            chains.put(.{ .module_index = module, .name = "value" }, module);
        }
        for (0..200) |i| {
            const module: u32 = @intCast(i);
            if (chains.get(.{ .module_index = module, .name = "value" })) |end| try std.testing.expectEqual(@as(?u32, module), end);
        }
    }
}

test "workers that follow the same chains find the same ends" {
    const Chains = ExportChains(u32);
    const Work = struct {
        fn key(buffer: *[8]u8, index: usize) ExportKey {
            return .{ .module_index = @intCast(index % 7), .name = std.fmt.bufPrint(buffer, "n{d}", .{index % 50}) catch unreachable };
        }
        fn step(shared: *Chains, index: usize) void {
            var buffer: [8]u8 = undefined;
            const end: u32 = @intCast(index % 350);
            if (shared.get(key(&buffer, index))) |known| std.debug.assert(known.? == end);
            shared.put(key(&buffer, index), end);
        }
    };
    // The first table is far too small for 350 names, the second one is not.
    for ([_]usize{ 0, 350 }) |expected| {
        const chains = try Chains.create(std.testing.allocator, expected);
        defer chains.destroy();
        @import("../graph/module_workers.zig").forEach(std.testing.io, 8, 2800, chains, Work.step);
        // What was lost while a table grew is stored by the next one who asks.
        for (0..350) |index| Work.step(chains, index);
        for (0..350) |index| {
            var buffer: [8]u8 = undefined;
            const end: u32 = @intCast(index);
            try std.testing.expectEqual(@as(??u32, end), chains.get(Work.key(&buffer, index)));
        }
    }
}
