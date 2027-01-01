//! Moves what a value holds from one arena to another allocator.
//!
//! Work on a file leaves several times the memory that its result needs. If all of that goes into an
//! arena of its own, the result can move out, and the rest goes away with the arena.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Relocation = struct {
    from: *std.heap.ArenaAllocator,
    to: Allocator,
    owner: Allocator,
    /// What `from` held at the start.
    ranges: []const Range,
    /// Two fields can hold the same list, and some code compares addresses to see that. They get
    /// the same copy.
    moved: std.AutoHashMap(Range, usize),
    /// Copies of texts that names point into.
    texts: std.ArrayList(Text) = .empty,

    const Range = struct { start: usize, end: usize };
    const Text = struct { old: Range, new: usize };

    pub fn init(from: *std.heap.ArenaAllocator, to: Allocator) Allocator.Error!Relocation {
        // The list of ranges itself may put another node before these.
        const first = from.state.used_list;
        var count: usize = 0;
        var node = first;
        while (node) |used| : (node = used.next) count += 1;
        const ranges = try from.allocator().alloc(Range, count);
        node = first;
        for (ranges) |*range| {
            const used = node.?;
            const size = @as(usize, @bitCast(used.size)) & ~@as(usize, 1);
            range.* = .{ .start = @intFromPtr(used), .end = @intFromPtr(used) + size };
            node = used.next;
        }
        return .{ .from = from, .to = to, .owner = to, .ranges = ranges, .moved = .init(from.allocator()) };
    }

    // The alias index is temporary even if the caller adopts the entire
    // source arena on failure. A worker can keep its empty buckets between
    // files by allocating them independently of that arena.
    pub const Index = std.AutoHashMapUnmanaged(Range, usize);

    pub fn takeIndex(self: *Relocation, index: *Index) void {
        std.debug.assert(self.moved.capacity() == 0 and index.count() == 0);
        self.moved = index.move().promote(self.from.child_allocator);
    }

    pub fn returnIndex(self: *Relocation, index: *Index) void {
        std.debug.assert(index.capacity() == 0);
        // A large dependency should not increase the cost of clearing the
        // table for every small file that follows it.
        if (self.moved.capacity() > 256) {
            self.moved.clearAndFree();
        } else {
            self.moved.clearRetainingCapacity();
            index.* = self.moved.unmanaged.move();
        }
    }

    /// Copy a finished edit into its own blocks. Growing the module's last
    /// block for a small edit can reserve space proportional to the entire
    /// module. Only publish the new blocks on success. Any stored allocator
    /// must refer to the long-lived owner, never the temporary arena header.
    /// As with value(), discard the staged value on failure.
    pub fn publish(from: *std.heap.ArenaAllocator, owner: *std.heap.ArenaAllocator, staged: anytype) Allocator.Error!void {
        var blocks = std.heap.ArenaAllocator.init(owner.child_allocator);
        defer blocks.deinit();
        var move = try init(from, blocks.allocator());
        move.owner = owner.allocator();
        try move.value(staged);
        adopt(owner, &blocks);
    }

    /// Moves everything that `at`, a pointer to the value, reaches in the arena. What lies
    /// elsewhere stays where it is.
    pub fn value(self: *Relocation, at: anytype) Allocator.Error!void {
        @setEvalBranchQuota(100_000);
        const T = @typeInfo(@TypeOf(at)).pointer.child;
        if (comptime !holdsPointer(T)) return;
        if (T == Allocator) {
            if (at.ptr == @as(*anyopaque, @ptrCast(self.from))) at.* = self.owner;
            return;
        }
        if (T == std.DynamicBitSetUnmanaged) {
            if (self.holds(@intFromPtr(at.masks))) at.* = try at.clone(self.to);
            return;
        }
        switch (@typeInfo(T)) {
            .pointer => |info| switch (info.size) {
                .slice => try self.slice(at),
                .one => try self.pointee(at),
                else => @compileError("a pointer without a length: " ++ @typeName(T)),
            },
            .optional => if (at.*) |*present| try self.value(present),
            .array => for (at) |*element| try self.value(element),
            .@"union" => |info| if (info.tag_type == null)
                @compileError("a union without a tag: " ++ @typeName(T))
            else switch (at.*) {
                inline else => |*payload| try self.value(payload),
            },
            .@"struct" => |info| if (@hasDecl(T, "relocate"))
                try at.relocate(self)
            else if (comptime isHashMap(T))
                try self.map(at)
            else if (@hasDecl(T, "DataList") and @hasField(T, "index_header") and @hasField(T, "entries"))
                try self.arrayMap(at)
            else if (comptime isList(T))
                try self.list(at)
            else inline for (info.field_names, info.field_attrs) |name, attributes| {
                if (!attributes.@"comptime") try self.value(&@field(at.*, name));
            },
            else => @compileError("no rule for " ++ @typeName(T)),
        }
    }

    /// Like `value`, for a text that names point into. They follow it.
    pub fn text(self: *Relocation, at: anytype) Allocator.Error!void {
        const old: Range = .{ .start = @intFromPtr(at.ptr), .end = @intFromPtr(at.ptr) + at.len };
        try self.value(at);
        if (at.len != 0 and @intFromPtr(at.ptr) != old.start)
            try self.texts.append(self.from.allocator(), .{ .old = old, .new = @intFromPtr(at.ptr) });
    }

    /// Whether `from` held this address at the start.
    pub fn holds(self: *const Relocation, address: usize) bool {
        for (self.ranges) |range| if (address >= range.start and address < range.end) return true;
        return false;
    }

    fn slice(self: *Relocation, at: anytype) Allocator.Error!void {
        const Slice = @typeInfo(@TypeOf(at)).pointer.child;
        const info = @typeInfo(Slice).pointer;
        const start = @intFromPtr(at.ptr);
        if (self.holds(start)) {
            if (at.len == 0) {
                // Nobody reads the address of nothing, but some code compares it.
                if (comptime info.sentinel()) |end| at.* = &[_:end]info.child{};
                return;
            }
            const old: Range = .{ .start = start, .end = start + at.len * @sizeOf(info.child) };
            if (self.moved.get(old)) |new| {
                at.* = viewOf(Slice, new, at.len);
                return;
            }
            if (info.child == u8 and info.sentinel_ptr == null) for (self.texts.items) |known| {
                if (old.start < known.old.start or old.end > known.old.end) continue;
                at.* = viewOf(Slice, known.new + old.start - known.old.start, at.len);
                return;
            };
            const copy = try self.to.allocWithOptions(info.child, at.len, .of(info.child), comptime info.sentinel());
            @memcpy(copy, at.*);
            try self.moved.put(old, @intFromPtr(copy.ptr));
            at.* = copy;
        }
        if (comptime holdsPointer(info.child)) for (@constCast(at.*)) |*element| try self.value(element);
    }

    fn pointee(self: *Relocation, at: anytype) Allocator.Error!void {
        const Child = @typeInfo(@typeInfo(@TypeOf(at)).pointer.child).pointer.child;
        if (@typeInfo(Child) == .@"opaque" or Child == std.heap.ArenaAllocator) return;
        const start = @intFromPtr(at.*);
        const old: Range = .{ .start = start, .end = start + @sizeOf(Child) };
        if (!self.holds(start)) {
            // What lies elsewhere can point into `from`, too. A type that relocates itself has an
            // owner who does that.
            if (comptime !holdsPointer(Child) or (@typeInfo(Child) == .@"struct" and @hasDecl(Child, "relocate"))) return;
            const known = try self.moved.getOrPut(old);
            if (known.found_existing) return;
            known.value_ptr.* = start;
            return self.value(@constCast(at.*));
        }
        if (self.moved.get(old)) |new| {
            at.* = @ptrFromInt(new);
            return;
        }
        const copy = try self.to.create(Child);
        copy.* = at.*.*;
        try self.moved.put(old, @intFromPtr(copy));
        at.* = copy;
        try self.value(copy);
    }

    /// Move a pointer-free list before its aliases, with room for a known
    /// edit. An alias sees only the original length. A list already copied
    /// elsewhere must keep that copy, even if it will have to grow later.
    pub fn reserveList(self: *Relocation, at: anytype, extra: usize) Allocator.Error!void {
        const T = @typeInfo(@TypeOf(at.items)).pointer.child;
        if (comptime holdsPointer(T)) @compileError("use value to move lists containing pointers");
        const start = @intFromPtr(at.items.ptr);
        if (extra == 0 or at.items.len == 0 or !self.holds(start)) return;
        const old: Range = .{ .start = start, .end = start + at.items.len * @sizeOf(T) };
        if (self.moved.contains(old)) return;
        const capacity = std.math.add(usize, at.items.len, extra) catch return error.OutOfMemory;
        const copy = try self.to.alloc(T, capacity);
        @memcpy(copy[0..at.items.len], at.items);
        try self.moved.put(old, @intFromPtr(copy.ptr));
        at.items = copy[0..at.items.len];
        at.capacity = capacity;
    }

    fn list(self: *Relocation, at: anytype) Allocator.Error!void {
        // The memory for more items goes away.
        if (at.items.len == 0) {
            if (self.holds(@intFromPtr(at.items.ptr))) at.capacity = 0;
            return;
        }
        const start = at.items.ptr;
        // A nested pointer can fail after the list itself moved. Even when
        // the owner adopts the original blocks, the new list fits only len.
        defer if (at.items.ptr != start) {
            at.capacity = at.items.len;
        };
        try self.slice(&at.items);
    }

    fn arrayMap(self: *Relocation, at: anytype) Allocator.Error!void {
        const Map = @typeInfo(@TypeOf(at)).pointer.child;
        if (at.entries.capacity == 0) return;
        const start = @intFromPtr(at.entries.bytes);
        if (self.holds(start) or (at.index_header != null and self.holds(@intFromPtr(at.index_header.?)))) {
            const old: Range = .{ .start = start, .end = start };
            if (self.moved.get(old)) |first| {
                at.* = @as(*const Map, @ptrFromInt(first)).*;
                return;
            }
            // A normal clone reserves growth capacity. These long-lived rows
            // can be large even when a module has only one of them. Size the
            // columns exactly and let the map allocate just the lookup index.
            var copy: Map = .empty;
            if (at.count() != 0) {
                try copy.entries.setCapacity(self.to, at.count());
                try copy.ensureTotalCapacity(self.to, at.count());
                for (at.keys(), at.values()) |key, *value_ptr| copy.putAssumeCapacityNoClobber(key, value_ptr.*);
            }
            try self.moved.put(old, @intFromPtr(at));
            at.* = copy;
        }
        if (comptime !holdsPointer(Map.Data)) return;
        var entries = at.iterator();
        while (entries.next()) |entry| {
            try self.value(entry.key_ptr);
            try self.value(entry.value_ptr);
        }
    }

    fn map(self: *Relocation, at: anytype) Allocator.Error!void {
        const Map = @typeInfo(@TypeOf(at)).pointer.child;
        const start = @intFromPtr(at.metadata orelse return);
        if (self.holds(start)) {
            const old: Range = .{ .start = start, .end = start };
            if (self.moved.get(old)) |first| {
                at.* = @as(*const Map, @ptrFromInt(first)).*;
                return;
            }
            const copy = try at.clone(self.to);
            try self.moved.put(old, @intFromPtr(at));
            at.* = copy;
        }
        if (comptime !holdsPointer(Map.KV)) return;
        var entries = at.iterator();
        while (entries.next()) |entry| {
            // The content of a key stays, and so does its hash.
            try self.value(entry.key_ptr);
            try self.value(entry.value_ptr);
        }
    }
};

/// Gives all memory of `from` to `to`, without a copy and without a way to fail. Both have the same
/// child allocator.
pub fn adopt(to: *std.heap.ArenaAllocator, from: *std.heap.ArenaAllocator) void {
    const first = from.state.used_list orelse return;
    var last = first;
    while (last.next) |next| last = next;
    // The first node is the one that `to` allocates from.
    if (to.state.used_list) |current| {
        last.next = current.next;
        current.next = first;
    } else to.state.used_list = first;
    from.state.used_list = null;
}

fn viewOf(comptime Slice: type, start: usize, len: usize) Slice {
    const many: @TypeOf(@as(Slice, undefined).ptr) = @ptrFromInt(start);
    return if (comptime @typeInfo(Slice).pointer.sentinel()) |end| many[0..len :end] else many[0..len];
}

fn isHashMap(comptime T: type) bool {
    return @hasDecl(T, "KV") and @hasField(T, "metadata") and @hasField(T, "available");
}

fn isList(comptime T: type) bool {
    return @hasField(T, "items") and @hasField(T, "capacity");
}

fn holdsPointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |info| @typeInfo(info.child) != .@"fn",
        .optional => |info| holdsPointer(info.child),
        .array => |info| info.len != 0 and holdsPointer(info.child),
        inline .@"struct", .@"union" => |info| info.layout != .@"packed" and for (info.field_types) |Field| {
            if (holdsPointer(Field)) break true;
        } else false,
        else => false,
    };
}

test "relocation reuses empty buckets even when the next file occupies the same addresses" {
    const a = std.testing.allocator;
    var step = std.heap.ArenaAllocator.init(a);
    defer step.deinit();
    var owner = std.heap.ArenaAllocator.init(a);
    defer owner.deinit();
    var index: Relocation.Index = .empty;
    defer index.deinit(a);
    _ = try step.allocator().alloc(u8, 4096);
    var address: usize = 0;
    var buckets: usize = 0;
    var first: []const u8 = undefined;
    for ([_][]const u8{ "first", "other" }, 0..) |name, i| {
        try std.testing.expect(step.reset(.retain_capacity));
        const source = try step.allocator().dupe(u8, name);
        if (i == 0) address = @intFromPtr(source.ptr);
        try std.testing.expectEqual(address, @intFromPtr(source.ptr));
        var refs = [_][]const u8{ source, source };
        var move = try Relocation.init(&step, owner.allocator());
        move.takeIndex(&index);
        defer move.returnIndex(&index);
        try std.testing.expectEqual(0, move.moved.count());
        try move.value(&refs);
        try std.testing.expect(refs[0].ptr == refs[1].ptr);
        try std.testing.expect(refs[0].ptr != source.ptr);
        if (i == 0) {
            first = refs[0];
            buckets = @intFromPtr(move.moved.unmanaged.metadata.?);
        }
        try std.testing.expectEqual(buckets, @intFromPtr(move.moved.unmanaged.metadata.?));
        try std.testing.expectEqualStrings("first", first);
        try std.testing.expectEqualStrings(name, refs[0]);
    }
    try std.testing.expectEqual(0, index.count());
    var large = try Relocation.init(&step, owner.allocator());
    large.takeIndex(&index);
    try large.moved.ensureTotalCapacity(257);
    large.returnIndex(&index);
    try std.testing.expectEqual(0, index.capacity());
}

test "relocation returns the alias index after a failed copy adopts the input" {
    const a = std.testing.allocator;
    var index: Relocation.Index = .empty;
    defer index.deinit(a);
    var owner = std.heap.ArenaAllocator.init(a);
    defer owner.deinit();
    var step = std.heap.ArenaAllocator.init(a);
    defer step.deinit();
    var first = try step.allocator().dupe(u8, "first");
    var second = try step.allocator().dupe(u8, "second");
    var failing = std.testing.FailingAllocator.init(owner.allocator(), .{ .fail_index = 1 });
    {
        var move = try Relocation.init(&step, failing.allocator());
        move.takeIndex(&index);
        defer move.returnIndex(&index);
        try move.value(&first);
        try std.testing.expectError(error.OutOfMemory, move.value(&second));
        adopt(&owner, &step);
    }
    try std.testing.expect(index.capacity() > 0);
    try std.testing.expectEqual(0, index.count());
    try std.testing.expectEqualStrings("first", first);
    try std.testing.expectEqualStrings("second", second);
}

test "relocation does not keep spare list capacity after a nested copy fails" {
    const a = std.testing.allocator;
    var owner = std.heap.ArenaAllocator.init(a);
    defer owner.deinit();
    var step = std.heap.ArenaAllocator.init(a);
    defer step.deinit();
    const s = step.allocator();
    var list: std.ArrayList([]const u8) = .empty;
    try list.ensureTotalCapacity(s, 8);
    list.appendAssumeCapacity(try s.dupe(u8, "still live"));
    const original = list.items.ptr;
    var failing = std.testing.FailingAllocator.init(owner.allocator(), .{ .fail_index = 1 });
    var move = try Relocation.init(&step, failing.allocator());
    try std.testing.expectError(error.OutOfMemory, move.value(&list));
    adopt(&owner, &step);
    try std.testing.expect(original != list.items.ptr);
    try std.testing.expectEqual(list.items.len, list.capacity);
    try list.append(owner.allocator(), "next");
    try std.testing.expectEqualStrings("still live", list.items[0]);
    try std.testing.expectEqualStrings("next", list.items[1]);
}

test "reserving space during relocation preserves aliases and the next append" {
    var kept = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer kept.deinit();
    var numbers: std.ArrayList(u32) = .empty;
    var old: []const u32 = undefined;
    {
        var step = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer step.deinit();
        try numbers.appendSlice(step.allocator(), &.{ 3, 4 });
        old = numbers.items;
        var move: Relocation = try .init(&step, kept.allocator());
        try move.reserveList(&numbers, 1);
        try move.value(&old);
        try move.value(&numbers);
    }
    try std.testing.expectEqual(@as(usize, 3), numbers.capacity);
    numbers.appendAssumeCapacity(5);
    try std.testing.expectEqual(old.ptr, numbers.items.ptr);
    try std.testing.expectEqualSlices(u32, &.{ 3, 4 }, old);
    try std.testing.expectEqualSlices(u32, &.{ 3, 4, 5 }, numbers.items);
}

test "relocation keeps one dense copy of array map rows and their nested data" {
    const Map = std.AutoArrayHashMapUnmanaged(u32, []const u8);
    for ([_]u32{ 0, 1, 73 }) |n| {
        var kept = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer kept.deinit();
        var rows: Map = .empty;
        var alias: Map = undefined;
        {
            var step = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer step.deinit();
            try rows.ensureTotalCapacity(step.allocator(), n + 20);
            const text = try step.allocator().dupe(u8, "retained");
            for (0..n) |idx| rows.putAssumeCapacity(@intCast(idx), text);
            alias = rows;
            var move: Relocation = try .init(&step, kept.allocator());
            try move.value(&rows);
            try move.value(&alias);
        }
        try std.testing.expectEqual(n, rows.entries.capacity);
        try std.testing.expectEqual(n, alias.count());
        for (0..n) |idx| {
            const key: u32 = @intCast(idx);
            try std.testing.expectEqual(rows.getPtr(key), alias.getPtr(key));
            try std.testing.expectEqualStrings("retained", alias.get(key).?);
        }
        try rows.put(kept.allocator(), n, "new");
        try std.testing.expectEqualStrings("new", rows.get(n).?);
    }
}

test "a relocated value does not need the old arena" {
    const a = std.testing.allocator;
    const Leaf = struct { names: []const []const u8, next: ?*const @This() = null };
    const Kind = union(enum) { none, word: []const u8, leaf: *Leaf };
    const Whole = struct {
        source: []const u8,
        name: []const u8,
        fixed: []const u8,
        numbers: std.ArrayList(u32),
        same_numbers: []const u32,
        scopes: std.AutoHashMapUnmanaged(u32, u32),
        same_scopes: std.AutoHashMapUnmanaged(u32, u32),
        words: std.StringHashMapUnmanaged([]const u8),
        kinds: []Kind,
        bits: std.DynamicBitSetUnmanaged,
        /// This one does not lie in the arena, but its names do.
        elsewhere: *Leaf,
        closed: [:0]const u8,
        allocator: Allocator,
        empty: []const u8,
        call: *const fn () bool,
    };
    var kept = std.heap.ArenaAllocator.init(a);
    defer kept.deinit();
    var whole: Whole = undefined;
    {
        var step = std.heap.ArenaAllocator.init(a);
        defer step.deinit();
        const s = step.allocator();
        const source = try s.dupe(u8, "let first = second;");
        whole = .{
            .source = source,
            .name = source[4..9],
            .fixed = "static",
            .numbers = .empty,
            .same_numbers = &.{},
            .scopes = .empty,
            .same_scopes = .empty,
            .words = .empty,
            .kinds = try s.alloc(Kind, 3),
            .bits = try .initEmpty(s, 100),
            .elsewhere = try kept.allocator().create(Leaf),
            .closed = try s.dupeSentinel(u8, "closed", 0),
            .allocator = s,
            .empty = source[3..3],
            .call = struct {
                fn call() bool {
                    return true;
                }
            }.call,
        };
        for (0..1000) |i| try whole.numbers.append(s, @intCast(i));
        whole.same_numbers = whole.numbers.items;
        for (0..50) |i| try whole.scopes.put(s, @intCast(i), @intCast(i * 2));
        whole.same_scopes = whole.scopes;
        try whole.words.put(s, try s.dupe(u8, "key"), try s.dupe(u8, "value"));
        whole.bits.set(77);
        const names = try s.alloc([]const u8, 2);
        names[0] = try s.dupe(u8, "inner");
        names[1] = source[12..18];
        const leaf = try s.create(Leaf);
        leaf.* = .{ .names = names };
        const outer = try s.create(Leaf);
        outer.* = .{ .names = names, .next = leaf };
        whole.kinds[0] = .none;
        whole.kinds[1] = .{ .word = names[0] };
        whole.kinds[2] = .{ .leaf = outer };
        whole.elsewhere.* = .{ .names = names, .next = whole.elsewhere };
        var relocation: Relocation = try .init(&step, kept.allocator());
        try relocation.text(&whole.source);
        try relocation.value(&whole);
    }
    const t = std.testing;
    try t.expectEqualStrings("let first = second;", whole.source);
    try t.expectEqualStrings("first", whole.name);
    try t.expectEqual(whole.source.ptr + 4, whole.name.ptr);
    try t.expectEqualStrings("static", whole.fixed);
    try t.expectEqual(1000, whole.numbers.items.len);
    try t.expectEqual(1000, whole.numbers.capacity);
    for (whole.numbers.items, 0..) |number, i| try t.expectEqual(i, number);
    try t.expectEqual(whole.numbers.items.ptr, whole.same_numbers.ptr);
    try t.expectEqual(50, whole.scopes.count());
    for (0..50) |i| try t.expectEqual(@as(u32, @intCast(i * 2)), whole.same_scopes.get(@intCast(i)).?);
    try t.expectEqual(whole.scopes.metadata, whole.same_scopes.metadata);
    try t.expectEqualStrings("value", whole.words.get("key").?);
    try t.expectEqualStrings("inner", whole.kinds[1].word);
    try t.expectEqual(whole.source.ptr + 12, whole.kinds[2].leaf.next.?.names[1].ptr);
    try t.expectEqual(whole.kinds[2].leaf.names.ptr, whole.kinds[2].leaf.next.?.names.ptr);
    try t.expect(whole.bits.isSet(77) and !whole.bits.isSet(76));
    try t.expectEqual(whole.kinds[2].leaf.names.ptr, whole.elsewhere.names.ptr);
    try t.expectEqual(whole.elsewhere, @constCast(whole.elsewhere.next.?));
    try t.expectEqualStrings("closed", whole.closed);
    try t.expectEqual(0, whole.closed[whole.closed.len]);
    try t.expect(whole.call());
    // Both lists and maps can grow in their new home.
    try whole.numbers.append(whole.allocator, 1);
    try whole.scopes.put(whole.allocator, 99, 1);
}

test "without memory for a copy the old arena is adopted and nothing is lost" {
    const a = std.testing.allocator;
    const Value = struct { names: std.ArrayList([]const u8), numbers: std.AutoHashMapUnmanaged(u32, []const u8) };
    var failed: usize = 0;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var kept = std.heap.ArenaAllocator.init(a);
        defer kept.deinit();
        var value: Value = .{ .names = .empty, .numbers = .empty };
        var failing = std.testing.FailingAllocator.init(kept.allocator(), .{ .fail_index = fail_index });
        const complete = blk: {
            var step = std.heap.ArenaAllocator.init(a);
            defer step.deinit();
            const s = step.allocator();
            for (0..5) |i| {
                const name = try std.fmt.allocPrint(s, "name {d}", .{i});
                try value.names.append(s, name);
                try value.numbers.put(s, @intCast(i), name);
            }
            var relocation: Relocation = try .init(&step, failing.allocator());
            relocation.value(&value) catch {
                adopt(&kept, &step);
                break :blk false;
            };
            break :blk true;
        };
        for (value.names.items, 0..) |name, i| {
            var buffer: [16]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buffer, "name {d}", .{i}), name);
            try std.testing.expectEqualStrings(name, value.numbers.get(@intCast(i)).?);
        }
        if (complete) break;
        failed += 1;
    }
    try std.testing.expect(failed >= 7);
}

test "an arena that adopted another one frees both" {
    const a = std.testing.allocator;
    var to = std.heap.ArenaAllocator.init(a);
    defer to.deinit();
    const text = blk: {
        var from = std.heap.ArenaAllocator.init(a);
        defer from.deinit();
        const text = try from.allocator().dupe(u8, "still here");
        _ = try from.allocator().alloc(u8, 100_000);
        _ = try to.allocator().alloc(u8, 10);
        adopt(&to, &from);
        break :blk text;
    };
    _ = try to.allocator().alloc(u8, 200_000);
    try std.testing.expectEqualStrings("still here", text);
}
