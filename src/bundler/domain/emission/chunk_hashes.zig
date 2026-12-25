//! The hash in the name of a split file.
//!
//! A file contains the names of the files that it imports, and those names contain a hash. A hash of the
//! own text alone would stay the same when only such a name changes, so two different files would have the
//! same name, and a browser that has the old one in its cache asks for files that are gone.
//!
//! So a hash covers the file and all files that can be reached from it. Files that import each other in a
//! circle cannot wait for each other's hash: what is hashed is their text without the names of others.
const std = @import("std");

const unseen = std.math.maxInt(u32);
const Frame = struct { file: u32, next: usize };

/// `own`: hash of the text of each file, without the names of other files. `refs`: the files that it names, in
/// the order of the text and as often as it names them. The result does not depend on the order of the files.
/// A file that names no other file keeps `own`.
pub fn combine(allocator: std.mem.Allocator, own: []const u64, refs: []const []const u32) ![]u64 {
    std.debug.assert(own.len == refs.len);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const groups = try findCircles(a, refs);

    const result = try allocator.dupe(u64, own);
    errdefer allocator.free(result);
    // A group comes after the groups that it needs, so the hashes of those are final.
    for (groups.members, 0..) |members, group| {
        const hashes = try a.alloc(u64, members.len);
        for (members, hashes) |file, *hash| {
            var hasher = std.hash.Wyhash.init(own[file]);
            var names_others = false;
            for (refs[file]) |target| {
                if (target == file) continue;
                names_others = true;
                const same_circle = groups.of[target] == group;
                hasher.update(&.{@intFromBool(same_circle)});
                hasher.update(std.mem.asBytes(&(if (same_circle) own[target] else result[target])));
            }
            hash.* = if (names_others) hasher.final() else own[file];
        }
        if (members.len > 1) {
            const sorted = try a.dupe(u64, hashes);
            std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
            const circle = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(sorted));
            for (hashes) |*hash| hash.* = std.hash.Wyhash.hash(circle, std.mem.asBytes(hash));
        }
        for (members, hashes) |file, hash| result[file] = hash;
    }
    return result;
}

const Groups = struct {
    /// The files of each group. A group comes after all groups that can be reached from it.
    members: []const []const u32,
    /// The group of each file.
    of: []const u32,
};

/// Puts files that can reach each other into one group (Tarjan's algorithm, without recursion).
fn findCircles(a: std.mem.Allocator, refs: []const []const u32) !Groups {
    const order = try a.alloc(u32, refs.len);
    @memset(order, unseen);
    const lowest = try a.alloc(u32, refs.len);
    const of = try a.alloc(u32, refs.len);
    @memset(of, unseen);
    var open: std.ArrayList(u32) = .empty;
    var frames: std.ArrayList(Frame) = .empty;
    var members: std.ArrayList([]const u32) = .empty;
    var count: u32 = 0;
    for (0..refs.len) |start| {
        if (order[start] != unseen) continue;
        try frames.append(a, .{ .file = @intCast(start), .next = 0 });
        while (frames.items.len > 0) {
            const frame = &frames.items[frames.items.len - 1];
            const file = frame.file;
            if (frame.next == 0 and order[file] == unseen) {
                order[file] = count;
                lowest[file] = count;
                count += 1;
                try open.append(a, file);
            }
            if (frame.next < refs[file].len) {
                const target = refs[file][frame.next];
                frame.next += 1;
                if (order[target] == unseen) {
                    try frames.append(a, .{ .file = target, .next = 0 });
                } else if (of[target] == unseen) {
                    lowest[file] = @min(lowest[file], order[target]);
                }
                continue;
            }
            _ = frames.pop();
            if (frames.items.len > 0) {
                const parent = frames.items[frames.items.len - 1].file;
                lowest[parent] = @min(lowest[parent], lowest[file]);
            }
            if (lowest[file] != order[file]) continue;
            const first = std.mem.lastIndexOfScalar(u32, open.items, file).?;
            const group = try a.dupe(u32, open.items[first..]);
            open.shrinkRetainingCapacity(first);
            for (group) |member| of[member] = @intCast(members.items.len);
            try members.append(a, group);
        }
    }
    return .{ .members = members.items, .of = of };
}

fn expectChanged(own: []const u64, refs: []const []const u32, changed_file: usize, expected: []const bool) !void {
    const a = std.testing.allocator;
    const before = try combine(a, own, refs);
    defer a.free(before);
    const changed = try a.dupe(u64, own);
    defer a.free(changed);
    changed[changed_file] +%= 1;
    const after = try combine(a, changed, refs);
    defer a.free(after);
    for (expected, before, after) |differs, x, y| try std.testing.expectEqual(differs, x != y);
}

test "a change renames the file and all that can reach it, nothing else" {
    // entry -> a, b, c; a -> shared; b -> shared, other; c -> other
    const refs = [_][]const u32{ &.{ 1, 2, 3 }, &.{4}, &.{ 4, 5 }, &.{5}, &.{}, &.{} };
    const own = [_]u64{ 10, 11, 12, 13, 14, 15 };
    try expectChanged(&own, &refs, 0, &.{ true, false, false, false, false, false });
    try expectChanged(&own, &refs, 1, &.{ true, true, false, false, false, false });
    try expectChanged(&own, &refs, 4, &.{ true, true, true, false, true, false });
    try expectChanged(&own, &refs, 5, &.{ true, false, true, true, false, true });
}

test "a circle changes as a whole, what it only uses does not" {
    // entry -> page -> entry, page -> shared; entry -> alone
    const refs = [_][]const u32{ &.{ 1, 3 }, &.{ 0, 2 }, &.{}, &.{} };
    const own = [_]u64{ 1, 2, 3, 4 };
    try expectChanged(&own, &refs, 1, &.{ true, true, false, false });
    try expectChanged(&own, &refs, 2, &.{ true, true, true, false });
    try expectChanged(&own, &refs, 3, &.{ true, true, false, true });
}

test "the order of the files does not matter" {
    const a = std.testing.allocator;
    const x = try combine(a, &.{ 1, 2, 3, 4 }, &.{ &.{ 1, 2 }, &.{ 3, 0 }, &.{3}, &.{} });
    defer a.free(x);
    // The same files, listed backwards.
    const y = try combine(a, &.{ 4, 3, 2, 1 }, &.{ &.{}, &.{0}, &.{ 0, 3 }, &.{ 2, 1 } });
    defer a.free(y);
    for (x, 0..) |hash, i| try std.testing.expectEqual(hash, y[3 - i]);
}

test "a file that names the same files in another order is another file" {
    const a = std.testing.allocator;
    // The last file names the first one, whose text does not change.
    const own = [_]u64{ 1, 2, 3, 4 };
    const x = try combine(a, &own, &.{ &.{ 1, 2 }, &.{}, &.{}, &.{0} });
    defer a.free(x);
    const y = try combine(a, &own, &.{ &.{ 2, 1 }, &.{}, &.{}, &.{0} });
    defer a.free(y);
    try std.testing.expect(x[0] != y[0]);
    try std.testing.expect(x[3] != y[3]);
}

test "a file that names nobody keeps the hash of its text" {
    const a = std.testing.allocator;
    // The second one only names itself.
    const hashes = try combine(a, &.{ 7, 8 }, &.{ &.{}, &.{1} });
    defer a.free(hashes);
    try std.testing.expectEqualSlices(u64, &.{ 7, 8 }, hashes);
}

test "a long chain needs no deep stack" {
    const a = std.testing.allocator;
    const count = 100_000;
    const own = try a.alloc(u64, count);
    defer a.free(own);
    const next = try a.alloc([1]u32, count);
    defer a.free(next);
    const refs = try a.alloc([]const u32, count);
    defer a.free(refs);
    for (0..count) |i| {
        own[i] = i;
        next[i] = .{@intCast(i + 1)};
        refs[i] = if (i + 1 < count) &next[i] else &.{};
    }
    const before = try combine(a, own, refs);
    defer a.free(before);
    own[count - 1] += 1;
    const after = try combine(a, own, refs);
    defer a.free(after);
    try std.testing.expect(before[0] != after[0]);
}
