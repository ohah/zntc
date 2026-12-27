//! Input contributions for a build that requested a metafile. The collector
//! lives in the build's scratch arena. Outputs carry only their index in it.
const std = @import("std");
const moves = @import("../../../codegen/text_moves.zig");
const Mapping = @import("../../../codegen/sourcemap.zig").Mapping;
const utf16Units = @import("../../../codegen/writer.zig").utf16Units;
const ModuleIndex = @import("../types.zig").ModuleIndex;

pub const Report = struct {
    arena: std.mem.Allocator,
    files: std.ArrayList(*Contributions) = .empty,
    single: ?*Contributions = null,
    bodies: []?*Body = &.{},

    /// One slot per wrapped module, assigned before parallel codegen. A
    /// worker writes only its own slot and never touches the shared arena.
    pub fn prepare(self: *Report, graph: *const @import("../graph/graph.zig").ModuleGraph) !void {
        self.bodies = try self.arena.alloc(?*Body, graph.moduleCount());
        @memset(self.bodies, null);
        var it = graph.modulesIterator();
        while (it.next()) |m| {
            if (m.wrap_kind == .none) continue;
            const slot = try self.arena.create(Body);
            slot.* = .{};
            self.bodies[m.index.toUsize()] = slot;
        }
    }

    pub fn body(self: *const Report, module: ModuleIndex) ?*Body {
        if (module.toUsize() >= self.bodies.len) return null;
        return self.bodies[module.toUsize()];
    }

    pub fn start(self: *const Report, module: ModuleIndex) ?*Body {
        const slot = self.body(module) orelse return null;
        slot.* = .{ .active = true };
        return slot;
    }

    pub fn add(self: *Report, entry: ?u32) !*Contributions {
        const file = try self.arena.create(Contributions);
        file.* = .{ .arena = self.arena, .index = @intCast(self.files.items.len), .entry = if (entry) |e| .fromUsize(e) else null };
        try self.files.append(self.arena, file);
        return file;
    }

    pub fn get(self: *const Report, index: ?u32) ?*Contributions {
        return self.files.items[index orelse return null];
    }
};

fn origin(module: ModuleIndex) Mapping {
    return .{ .generated_line = 0, .generated_column = 0, .source_index = module.toU32(), .original_line = 0, .original_column = 0 };
}

/// ESM factories can separate hoisted declarations, directives, functions
/// and statements. CJS factories use just one of these four ranges.
pub const Body = struct {
    active: bool = false,
    storage: [8]Mapping = undefined,
    count: usize = 0,

    pub fn add(self: *Body, module: ModuleIndex, text: []const u8, length: usize) void {
        if (length == 0) return;
        const at = text.len - length;
        const begin = (moves.TextPosition{}).after(text[0..at]);
        self.storage[self.count] = begin.place(origin(module));
        // Indented codegen leaves a tab after the final newline for
        // the following statement, which belongs to the enclosing factory.
        const end = if (std.mem.endsWith(u8, text[at..], "\n\t")) text.len - 1 else text.len;
        self.storage[self.count + 1] = begin.after(text[at..end]).place(origin(module));
        self.count += 2;
    }

    pub fn marks(self: *Body) []Mapping {
        return self.storage[0..self.count];
    }
};

/// Two positions per piece of module code, regardless of its size. They
/// follow the same edits as the source map without turning source maps on.
pub const Contributions = struct {
    arena: std.mem.Allocator,
    index: u32,
    entry: ?ModuleIndex,
    extra_exports: std.ArrayList([]const u8) = .empty,
    cursor: moves.EndPosition = .{},
    boundaries: std.ArrayList(Mapping) = .empty,

    pub fn addExport(self: *Contributions, key: []const u8) !void {
        try self.extra_exports.append(self.arena, try self.arena.dupe(u8, key));
    }

    pub fn record(self: *Contributions, module: ModuleIndex, text: []const u8, from: usize) !void {
        if (from == text.len) return;
        const start = self.cursor.of(text[0..from]);
        const end = self.cursor.of(text);
        try self.boundaries.appendSlice(self.arena, &.{ start.place(origin(module)), end.place(origin(module)) });
    }

    pub fn recordModule(self: *Contributions, module: ModuleIndex, text: []const u8, from: usize, body: ?*Body) !void {
        if (body) |parts| if (parts.active) {
            const start = self.cursor.of(text[0..from]);
            for (parts.marks()) |point| try self.boundaries.append(self.arena, start.place(point));
            return;
        };
        try self.record(module, text, from);
    }

    pub fn prepend(self: *Contributions, start: moves.TextPosition, trimmed: u32) void {
        for (self.boundaries.items) |*mark| {
            if (mark.generated_line == 0) mark.generated_column -|= trimmed;
            mark.* = start.place(mark.*);
        }
    }

    /// Arbitrary plugin output has no attribution. A banner/footer around
    /// unchanged module text preserves every existing range.
    pub fn render(self: *Contributions, input: []const u8, output: []const u8) void {
        const prefix = std.mem.indexOf(u8, output, input) orelse {
            self.boundaries.clearRetainingCapacity();
            return;
        };
        self.prepend((moves.TextPosition{}).after(output[0..prefix]), 0);
    }

    pub fn rewrite(self: *Contributions, edits: moves.TextEdits) void {
        if (edits.items.items.len == 0) return;
        for (self.boundaries.items) |*mark| mark.* = edits.moveBoundary(mark.*);
    }

    pub fn wrap(self: *Contributions, breaks: []const @import("line_wrap.zig").WrapBreak) void {
        if (breaks.len != 0) @import("line_wrap.zig").adjustSortedMappings(self.boundaries.items, breaks);
    }

    pub const Sizes = std.AutoArrayHashMapUnmanaged(ModuleIndex, usize);

    /// The positions use UTF-16 columns. Read the final UTF-8 bytes once
    /// in order, after escape, placeholder and line-limit changes.
    pub fn sizes(self: *const Contributions, contents: []const u8) !Sizes {
        var result: Sizes = .empty;
        var cursor: usize = 0;
        var line: u32 = 0;
        var column: u32 = 0;
        var start: usize = 0;
        for (self.boundaries.items, 0..) |mark, i| {
            while (cursor < contents.len and (line < mark.generated_line or (line == mark.generated_line and column < mark.generated_column))) {
                const byte = contents[cursor];
                cursor += 1;
                if (byte == '\n') {
                    line += 1;
                    column = 0;
                } else {
                    column += utf16Units(byte);
                    while (cursor < contents.len and contents[cursor] & 0xc0 == 0x80) cursor += 1;
                }
            }
            if (i % 2 == 0) {
                start = cursor;
            } else {
                const item = try result.getOrPutValue(self.arena, .fromUsize(mark.source_index), 0);
                item.value_ptr.* += cursor - start;
            }
        }
        return result;
    }
};
