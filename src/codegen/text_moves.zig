//! Positions in generated text, and source mappings that follow when the text changes.

const std = @import("std");
const Mapping = @import("sourcemap.zig").Mapping;
const trailingColumn = @import("writer.zig").trailingColumn;

/// A place in generated text, counted like a source map does: lines from zero and
/// columns in UTF-16 units.
pub const TextPosition = struct {
    line: u32 = 0,
    column: u32 = 0,

    /// Where the next text starts once `text` is written here.
    pub fn after(self: TextPosition, text: []const u8) TextPosition {
        const lines: u32 = @intCast(std.mem.count(u8, text, "\n"));
        const column = trailingColumn(text);
        if (lines == 0) return .{ .line = self.line, .column = self.column + column };
        return .{ .line = self.line + lines, .column = column };
    }

    /// A mapping of a text that starts here.
    pub fn place(self: TextPosition, mapping: Mapping) Mapping {
        var placed = mapping;
        placed.generated_line += self.line;
        if (mapping.generated_line == 0) placed.generated_column += self.column;
        return placed;
    }

    fn isBefore(self: TextPosition, other: TextPosition) bool {
        return if (self.line == other.line) self.column < other.column else self.line < other.line;
    }
};

/// Places the mappings of a text that starts at `start`. The tab in front of each line
/// of an `indented` text counts to the first mapping of the line.
pub fn placeMappings(mappings: []Mapping, start: TextPosition, indented: bool) void {
    for (mappings) |*mapping| mapping.* = placeMapping(mapping.*, start, indented);
}

pub fn placeMapping(mapping: Mapping, start: TextPosition, indented: bool) Mapping {
    var placed = start.place(mapping);
    if (indented and placed.generated_column == 1) placed.generated_column = 0;
    return placed;
}

/// The end of a text that only grows. Every byte is read once.
pub const EndPosition = struct {
    position: TextPosition = .{},
    length: usize = 0,

    pub fn of(self: *EndPosition, text: []const u8) TextPosition {
        self.position = self.position.after(text[self.length..]);
        self.length = text.len;
        return self.position;
    }

    /// Append a text measured independently from line and column zero.
    pub fn advance(self: *EndPosition, len: usize, extent: TextPosition) void {
        self.length += len;
        self.position.line += extent.line;
        self.position.column = if (extent.line == 0) self.position.column + extent.column else extent.column;
    }
};

/// Replacements in one text, added from its start to its end.
pub const TextEdits = struct {
    const Edit = struct {
        start: TextPosition,
        end: TextPosition,
        new_start: TextPosition,
        new_end: TextPosition,
    };

    items: std.ArrayList(Edit) = .empty,
    /// The end of the last replacement: its offset, and its place before and after.
    offset: usize = 0,
    end: TextPosition = .{},
    new_end: TextPosition = .{},

    pub fn deinit(self: *TextEdits, allocator: std.mem.Allocator) void {
        self.items.deinit(allocator);
    }

    pub fn clear(self: *TextEdits) void {
        self.* = .{ .items = self.items };
        self.items.clearRetainingCapacity();
    }

    /// `length` bytes at `offset` of `text` become `replacement`.
    pub fn replace(self: *TextEdits, allocator: std.mem.Allocator, text: []const u8, offset: usize, length: usize, replacement: []const u8) !void {
        const kept = text[self.offset..offset];
        const start = self.end.after(kept);
        const new_start = self.new_end.after(kept);
        self.offset = offset + length;
        self.end = start.after(text[offset..self.offset]);
        self.new_end = new_start.after(replacement);
        try self.items.append(allocator, .{ .start = start, .end = self.end, .new_start = new_start, .new_end = self.new_end });
    }

    /// Where a mapping of the text points after the replacements, null when its text is gone.
    pub fn move(self: TextEdits, mapping: Mapping) ?Mapping {
        return self.movePoint(mapping, false);
    }

    /// The endpoints of a removed range coincide after deletion. In contrast
    /// to a source mapping, a range endpoint must survive the edit.
    pub fn moveBoundary(self: TextEdits, mapping: Mapping) Mapping {
        return self.movePoint(mapping, true).?;
    }

    fn movePoint(self: TextEdits, mapping: Mapping, comptime boundary: bool) ?Mapping {
        const place: TextPosition = .{ .line = mapping.generated_line, .column = mapping.generated_column };
        var low: usize = 0;
        var high = self.items.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (place.isBefore(self.items.items[middle].start)) high = middle else low = middle + 1;
        }
        if (low == 0) return mapping;
        const edit = self.items.items[low - 1];
        var moved = mapping;
        if (place.isBefore(edit.end)) {
            // The start of a replaced expression is still the start of the new one.
            if (!boundary and (edit.start.isBefore(place) or !edit.new_start.isBefore(edit.new_end))) return null;
            moved.generated_line = edit.new_start.line;
            moved.generated_column = edit.new_start.column;
            return moved;
        }
        moved.generated_line = edit.new_end.line + (place.line - edit.end.line);
        if (place.line == edit.end.line) moved.generated_column = edit.new_end.column + (place.column - edit.end.column);
        return moved;
    }

    pub fn moveAll(self: TextEdits, mappings: *std.ArrayList(Mapping)) void {
        if (self.items.items.len == 0) return;
        var kept: usize = 0;
        for (mappings.items) |mapping| {
            mappings.items[kept] = self.move(mapping) orelse continue;
            kept += 1;
        }
        mappings.shrinkRetainingCapacity(kept);
    }
};

/// The mappings of a text that changes step by step.
pub const MovedMappings = struct {
    allocator: std.mem.Allocator,
    /// The mappings of the text as it is now.
    items: []const Mapping = &.{},
    /// Private range ends that must survive deletion, independent of source maps.
    boundaries: []Mapping = &.{},
    copy: std.ArrayList(Mapping) = .empty,
    copied: bool = false,
    edits: TextEdits = .{},

    pub fn deinit(self: *MovedMappings) void {
        self.copy.deinit(self.allocator);
        self.edits.deinit(self.allocator);
    }

    /// Starts with the mappings of another text. They are never written to: they may
    /// belong to a cache.
    pub fn reset(self: *MovedMappings, mappings: []const Mapping) void {
        self.items = mappings;
        self.boundaries = &.{};
        self.copied = false;
        self.edits.clear();
    }

    /// Notes a replacement of the step that `apply` ends or `edits.clear` gives up.
    pub fn replace(self: *MovedMappings, text: []const u8, offset: usize, length: usize, replacement: []const u8) !void {
        try self.edits.replace(self.allocator, text, offset, length, replacement);
    }

    pub fn apply(self: *MovedMappings) !void {
        defer self.edits.clear();
        if (self.edits.items.items.len == 0) return;
        if (!self.copied) {
            self.copy.clearRetainingCapacity();
            try self.copy.appendSlice(self.allocator, self.items);
            self.copied = true;
        }
        self.edits.moveAll(&self.copy);
        for (self.boundaries) |*point| point.* = self.edits.moveBoundary(point.*);
        self.items = self.copy.items;
    }

    /// The first `length` bytes of `text` become `replacement`.
    pub fn replaceStart(self: *MovedMappings, text: []const u8, length: usize, replacement: []const u8) !void {
        if (length == 0 and replacement.len == 0) return;
        try self.replace(text, 0, length, replacement);
        try self.apply();
    }
};

// ============================================================
// Tests
// ============================================================

const testing = std.testing;

fn at(line: u32, column: u32) Mapping {
    return .{ .generated_line = line, .generated_column = column, .original_line = 0, .original_column = 0 };
}

fn expectPlace(line: u32, column: u32, mapping: ?Mapping) !void {
    try testing.expectEqual(line, mapping.?.generated_line);
    try testing.expectEqual(column, mapping.?.generated_column);
}

test "TextPosition: columns count UTF-16 units of the last line" {
    const start: TextPosition = .{ .line = 2, .column = 5 };
    try testing.expectEqual(TextPosition{ .line = 2, .column = 9 }, start.after("가😀b"));
    try testing.expectEqual(TextPosition{ .line = 4, .column = 1 }, start.after("a\nb\nc"));
    try expectPlace(2, 8, start.place(at(0, 3)));
    try expectPlace(3, 3, start.place(at(1, 3)));
}

test "placeMapping: the first mapping of an indented line includes the tab" {
    const start: TextPosition = .{ .line = 1, .column = 1 };
    try expectPlace(1, 0, placeMapping(at(0, 0), start, true));
    try expectPlace(1, 3, placeMapping(at(0, 2), start, true));
    try expectPlace(2, 0, placeMapping(at(1, 1), start, true));
    try expectPlace(2, 5, placeMapping(at(1, 5), start, true));
    try expectPlace(1, 1, placeMapping(at(0, 0), start, false));
}

test "EndPosition: follows a text that grows" {
    var end: EndPosition = .{};
    try testing.expectEqual(TextPosition{ .column = 2 }, end.of("ab"));
    try testing.expectEqual(TextPosition{ .line = 1, .column = 1 }, end.of("ab\nc"));
    try testing.expectEqual(TextPosition{ .line = 1, .column = 3 }, end.of("ab\ncde"));
}

test "EndPosition: measured module bodies alternate with generated text" {
    var end: EndPosition = .{};
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for ([_][]const u8{ "가😀", "two\nlines", "next", "x\n\n", "", "끝" }) |body| {
        try buf.appendSlice(testing.allocator, "();");
        _ = end.of(buf.items);
        try buf.appendSlice(testing.allocator, body);
        end.advance(body.len, (TextPosition{}).after(body));
        try testing.expectEqual((TextPosition{}).after(buf.items), end.of(buf.items));
    }
}

test "TextEdits: mappings follow several replacements on one line" {
    var edits: TextEdits = .{};
    defer edits.deinit(testing.allocator);
    const text = "f(import(\"./x\"),import(\"./x\"),z)\nnext";
    try edits.replace(testing.allocator, text, 10, 3, "./chunk.js");
    try edits.replace(testing.allocator, text, 24, 3, "y");
    try expectPlace(0, 2, edits.move(at(0, 2)));
    try expectPlace(0, 9, edits.move(at(0, 9)));
    try expectPlace(0, 23, edits.move(at(0, 16)));
    try expectPlace(0, 35, edits.move(at(0, 30)));
    try expectPlace(1, 2, edits.move(at(1, 2)));
}

test "TextEdits: a replaced expression keeps its start and loses its inside" {
    var edits: TextEdits = .{};
    defer edits.deinit(testing.allocator);
    const text = "a=import(\"./x\");b";
    try edits.replace(testing.allocator, text, 2, 13, "p.then(\n()=>q)");
    try expectPlace(0, 2, edits.move(at(0, 2)));
    try testing.expect(edits.move(at(0, 9)) == null);
    try expectPlace(1, 7, edits.move(at(0, 16)));
}

test "MovedMappings: a removed start takes its mappings along and leaves the originals" {
    var moved: MovedMappings = .{ .allocator = testing.allocator };
    defer moved.deinit();
    const originals = [_]Mapping{ at(0, 0), at(0, 13), at(1, 4) };
    moved.reset(&originals);
    try moved.replaceStart("\"use client\";a()\nb()", 13, "");
    try testing.expectEqual(@as(usize, 2), moved.items.len);
    try expectPlace(0, 0, moved.items[0]);
    try expectPlace(1, 4, moved.items[1]);
    try moved.replaceStart("a()\nb()", 0, "x;\n");
    try expectPlace(1, 0, moved.items[0]);
    try expectPlace(2, 4, moved.items[1]);
    try expectPlace(0, 13, originals[1]);
}
