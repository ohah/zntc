//! Every public name of every file. The entries stand in a list that the threads of a build fill, and
//! the table over them has only their places, so it stays small next to the large entries.

const std = @import("std");
const symbols = @import("../symbol/symbol.zig");
const ExportBinding = @import("../symbol/binding_scanner.zig").ExportBinding;
const ExportKey = symbols.ExportKey;
const Allocator = std.mem.Allocator;

pub const ExportMap = struct {
    pub const Entry = struct {
        binding: ExportBinding,
        module_index: symbols.ModuleIndex,
        /// The first export of the file with this name, in `export_bindings`.
        position: u32,

        fn key(self: *const Entry) ExportKey {
            return .{ .module_index = self.module_index.toU32(), .name = self.binding.exported_name };
        }
    };

    /// The names are borrowed from the exports of the files.
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    places: std.HashMapUnmanaged(u32, void, Places, 80) = .empty,

    pub const empty: ExportMap = .{};

    const Places = struct {
        entries: []const Entry,

        pub fn hash(self: Places, place: u32) u64 {
            return symbols.ExportKeyContext.hash(.{}, self.entries[place].key());
        }
        pub fn eql(_: Places, a: u32, b: u32) bool {
            return a == b;
        }
    };

    /// Finds the place of a key whose hash is known.
    const Lookup = struct {
        entries: []const Entry,
        known_hash: u64,

        pub fn hash(self: Lookup, _: ExportKey) u64 {
            return self.known_hash;
        }
        pub fn eql(self: Lookup, key: ExportKey, place: u32) bool {
            return symbols.ExportKeyContext.eql(.{}, key, self.entries[place].key());
        }
    };

    pub fn deinit(self: *ExportMap, a: Allocator) void {
        self.entries.deinit(a);
        self.places.deinit(a);
    }

    /// Empties the map and makes room for `count` entries, which the caller fills before `index`.
    pub fn prepare(self: *ExportMap, a: Allocator, count: u32) Allocator.Error![]Entry {
        self.places.clearRetainingCapacity();
        self.entries.clearRetainingCapacity();
        errdefer self.entries.clearRetainingCapacity();
        const entries = try self.entries.addManyAsSlice(a, count);
        try self.places.ensureTotalCapacityContext(a, count, .{ .entries = entries });
        return entries;
    }

    pub fn hashOf(entry: *const Entry) u64 {
        return symbols.ExportKeyContext.hash(.{}, entry.key());
    }

    /// `hashes` has the `hashOf` of each entry. Of several exports with the same name the last one
    /// counts, with the position of the first.
    pub fn index(self: *ExportMap, hashes: []const u64) void {
        const entries = self.entries.items;
        for (entries, hashes, 0..) |*entry, hash, i| {
            const slot = self.places.getOrPutAssumeCapacityAdapted(entry.key(), Lookup{ .entries = entries, .known_hash = hash });
            if (slot.found_existing) entry.position = entries[slot.key_ptr.*].position;
            slot.key_ptr.* = @intCast(i);
        }
    }

    pub fn get(self: *const ExportMap, key: ExportKey) ?*Entry {
        const entries = self.entries.items;
        const place = self.places.getKeyAdapted(key, Lookup{ .entries = entries, .known_hash = symbols.ExportKeyContext.hash(.{}, key) }) orelse return null;
        return &entries[place];
    }

    pub fn contains(self: *const ExportMap, key: ExportKey) bool {
        return self.get(key) != null;
    }
};

test "the last export of a name counts, at the position of the first" {
    const a = std.testing.allocator;
    var map: ExportMap = .empty;
    defer map.deinit(a);
    const Row = struct { module: u32, name: []const u8, local: []const u8 };
    const rows = [_]Row{
        .{ .module = 0, .name = "x", .local = "one" },
        .{ .module = 0, .name = "y", .local = "two" },
        .{ .module = 0, .name = "x", .local = "three" },
        .{ .module = 1, .name = "x", .local = "four" },
    };
    for (0..2) |_| {
        const entries = try map.prepare(a, rows.len);
        var hashes: [rows.len]u64 = undefined;
        for (rows, entries, &hashes, 0..) |row, *entry, *hash, i| {
            entry.* = .{
                .binding = .{ .exported_name = row.name, .local_name = row.local, .local_span = .EMPTY, .kind = .local },
                .module_index = .fromUsize(row.module),
                .position = @intCast(i),
            };
            hash.* = ExportMap.hashOf(entry);
        }
        map.index(&hashes);
        const twice = map.get(.{ .module_index = 0, .name = "x" }).?;
        try std.testing.expectEqualStrings("three", twice.binding.local_name);
        try std.testing.expectEqual(0, twice.position);
        try std.testing.expectEqualStrings("two", map.get(.{ .module_index = 0, .name = "y" }).?.binding.local_name);
        try std.testing.expectEqualStrings("four", map.get(.{ .module_index = 1, .name = "x" }).?.binding.local_name);
        try std.testing.expect(!map.contains(.{ .module_index = 1, .name = "y" }) and !map.contains(.{ .module_index = 2, .name = "x" }));
    }
    _ = try map.prepare(a, 0);
    try std.testing.expect(!map.contains(.{ .module_index = 0, .name = "x" }));
}
