//! Licence comments of an output file (`--legal-comments`).

const std = @import("std");
const types = @import("../types.zig");
const Module = @import("../graph/module.zig").Module;
const css_scanner = @import("../dependency/css_scanner.zig");

/// The comments of one file in output order, each text once.
pub const List = struct {
    arena: std.heap.ArenaAllocator,
    texts: std.StringArrayHashMapUnmanaged(void) = .empty,

    pub fn init(allocator: std.mem.Allocator) List {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *List) void {
        self.arena.deinit();
    }

    pub fn addModule(self: *List, module: *const Module) !void {
        for (module.legal_comments) |comment| {
            try self.texts.put(self.arena.allocator(), module.source[comment.start..comment.end], {});
        }
    }

    /// Takes the comments out of a finished stylesheet.
    pub fn takeFromCss(self: *List, css: *std.ArrayListUnmanaged(u8)) !void {
        try self.takeFromCssTracked(css, null);
    }

    pub fn takeFromCssTracked(self: *List, css: *std.ArrayListUnmanaged(u8), edits: ?*@import("../../../codegen/text_moves.zig").TextEdits) !void {
        const a = self.arena.allocator();
        var kept: usize = 0;
        var from: usize = 0;
        var comments: css_scanner.LegalComments = .{ .source = css.items };
        while (comments.next()) |comment| {
            if (!self.texts.contains(comment.text)) try self.texts.put(a, try a.dupe(u8, comment.text), {});
            // Record the edit before compacting the buffer. All offsets
            // passed to TextEdits refer to the unmodified stylesheet.
            const before = if (comment.start > from) css.items[comment.start - 1] else if (kept == 0) '\n' else css.items[kept - 1];
            var end = comment.start + comment.text.len;
            var replacement: []const u8 = "";
            if (end < css.items.len) {
                const after = css.items[end];
                if (before == '\n' and after == '\n') {
                    // The comment had a line of its own.
                    end += 1;
                } else if (std.mem.indexOfScalar(u8, " \t\r\n{};", before) == null and std.mem.indexOfScalar(u8, " \t\r\n{};", after) == null) {
                    // What it kept apart must not become one word.
                    replacement = "/**/";
                }
            }
            if (edits) |e| try e.replace(a, css.items, comment.start, end - comment.start, replacement);
            std.mem.copyForwards(u8, css.items[kept..], css.items[from..comment.start]);
            kept += comment.start - from;
            @memcpy(css.items[kept..][0..replacement.len], replacement);
            kept += replacement.len;
            from = end;
        }
        std.mem.copyForwards(u8, css.items[kept..], css.items[from..]);
        css.items.len = kept + css.items.len - from;
    }

    /// Ends the file as `mode` asks. Returns the text of the separate file, if any.
    pub fn finish(self: *const List, allocator: std.mem.Allocator, output: *std.ArrayListUnmanaged(u8), mode: types.LegalComments) !?[]const u8 {
        if (self.texts.count() == 0) return null;
        switch (mode) {
            .default, .none, .@"inline" => return null,
            .eof => {
                try output.append(allocator, '\n');
                try self.write(allocator, output);
                return null;
            },
            .linked, .external => {
                var separate: std.ArrayListUnmanaged(u8) = .empty;
                errdefer separate.deinit(allocator);
                try self.write(allocator, &separate);
                return try separate.toOwnedSlice(allocator);
            },
        }
    }

    fn write(self: *const List, allocator: std.mem.Allocator, output: *std.ArrayListUnmanaged(u8)) !void {
        for (self.texts.keys()) |text| {
            try output.appendSlice(allocator, text);
            try output.append(allocator, '\n');
        }
    }
};

/// Name of the separate file that belongs to `path`.
pub fn separatePath(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}.LEGAL.txt", .{path});
}

/// `linked`: says in the file at `path` where its comments went.
pub fn appendLink(allocator: std.mem.Allocator, output: *std.ArrayListUnmanaged(u8), path: []const u8) !void {
    try output.print(allocator, "\n/*! For license information please see {s}.LEGAL.txt */\n", .{std.fs.path.basename(path)});
}

fn expectCss(source: []const u8, expected: []const u8, comments: []const []const u8) !void {
    const a = std.testing.allocator;
    var css: std.ArrayListUnmanaged(u8) = .empty;
    defer css.deinit(a);
    try css.appendSlice(a, source);
    var list = List.init(a);
    defer list.deinit();
    try list.takeFromCss(&css);
    try std.testing.expectEqualStrings(expected, css.items);
    try std.testing.expectEqual(comments.len, list.texts.count());
    for (comments, list.texts.keys()) |a_comment, found| try std.testing.expectEqualStrings(a_comment, found);
}

test "licence comments are taken out of a stylesheet" {
    try expectCss("/*! a */\n.x{color:red}\n/*! b */\n/* c */\n/*! a */\n", ".x{color:red}\n/* c */\n", &.{ "/*! a */", "/*! b */" });
    try expectCss("a/*! x */b{}/** @license */", "a/**/b{}", &.{ "/*! x */", "/** @license */" });
    try expectCss(".a{color:red;/*! x */}", ".a{color:red;}", &.{"/*! x */"});
    // Text that only looks like one.
    const other = ".a{content:\"/*! a */\";background:url(/*!b*/c.png)}.b\\/*! d */{}";
    try expectCss(other, ".a{content:\"/*! a */\";background:url(/*!b*/c.png)}.b\\/*! d */{}", &.{});
    try expectCss("/*! unclosed", "", &.{"/*! unclosed"});
}
