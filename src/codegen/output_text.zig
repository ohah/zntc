//! `--ascii-only` and `--quotes=single` for finished JavaScript. They are applied to
//! the whole text, because much of an output file does not come from a module.

const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const Parser = @import("../parser/parser.zig").Parser;
const Scanner = @import("../lexer/scanner.zig").Scanner;
const unicode = @import("../lexer/unicode.zig");
const TextEdits = @import("text_moves.zig").TextEdits;

pub const Options = struct {
    ascii_only: bool = false,
    single_quotes: bool = false,
    /// The target reads `\u{...}`. Without it no escape exists for a name with a
    /// character above U+FFFF, which is left as it is.
    brace_escapes: bool = true,

    fn applyTo(self: Options, text: []const u8) bool {
        if (self.single_quotes and std.mem.indexOfScalar(u8, text, '"') != null) return true;
        if (!self.ascii_only) return false;
        for (text) |c| if (c >= 0x80) return true;
        return false;
    }
};

pub const Result = struct {
    text: []const u8,
    /// Moves the mappings of the whole old text.
    edits: TextEdits,
};

const Kind = enum { string, template, regexp, jsx, region_comment, verbatim };
const Token = struct {
    start: u32,
    end: u32,
    kind: Kind,

    fn before(_: void, a: Token, b: Token) bool {
        return a.start < b.start;
    }
};

/// Rewrites `text` from `start` on and returns that part, or null if nothing changes.
/// The result lives in `arena`.
pub fn rewrite(arena: std.mem.Allocator, text: []const u8, start: usize, options: Options) error{ OutOfMemory, UnreadableOutput }!?Result {
    if (!options.applyTo(text[start..])) return null;
    var out: Writer = .{ .arena = arena, .options = options, .source = text, .copied = start };
    try out.text.ensureTotalCapacity(arena, text.len - start + (text.len - start) / 8);
    var at = start;
    for (try tokens(arena, text[start..])) |token| {
        const token_start = start + token.start;
        // An arrow function's parameters are first read as an expression.
        if (token_start < at) continue;
        try out.characters(at, token_start, .name);
        at = start + token.end;
        switch (token.kind) {
            .verbatim => {},
            .jsx => try out.characters(token_start, at, .entity),
            .region_comment => try out.characters(token_start, at, .unit),
            .string, .template, .regexp => try out.literal(token_start, at, token.kind),
        }
    }
    try out.characters(at, text.len, .name);
    try out.text.appendSlice(arena, text[out.copied..]);
    return .{ .text = out.text.items, .edits = out.edits };
}

/// Everything in which a character is not part of a name, in source order.
fn tokens(arena: std.mem.Allocator, text: []const u8) ![]const Token {
    var scanner = Scanner.init(arena, text) catch return error.OutOfMemory;
    var parser = Parser.init(arena, &scanner);
    parser.is_module = true;
    parser.is_unambiguous = true;
    parser.is_jsx = true;
    parser.source_mode = .js_strict;
    scanner.is_module = true;
    _ = parser.parse() catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.UnreadableOutput;
    if (parser.errors.items.len != 0) return error.UnreadableOutput;
    const ast = &parser.ast;

    // A tag can see how its template is written.
    var tagged: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var quoted_attributes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (ast.nodes.items) |node| switch (node.tag) {
        .tagged_template_expression => {
            const template = ast.readExtraNode(node.data.extra, 1);
            try tagged.put(arena, @backingInt(template), {});
            if (template.isNone() or ast.getNode(template).tag != .template_literal) continue;
            var parts = ast.iterateExtraList(ast.getNode(template).data.list);
            while (parts.next()) |part| try tagged.put(arena, @backingInt(part), {});
        },
        .jsx_attribute => if (node.data.binary.flags & ast_mod.JsxAttributeFlags.quoted != 0)
            try quoted_attributes.put(arena, @backingInt(node.data.binary.right), {}),
        else => {},
    };

    var found: std.ArrayListUnmanaged(Token) = .empty;
    for (ast.nodes.items, 0..) |node, index| {
        const kind: Kind = switch (node.tag) {
            .string_literal => if (quoted_attributes.contains(@intCast(index))) .jsx else .string,
            .directive => .string,
            .template_literal => blk: {
                if (node.data.list.len != 0) continue;
                break :blk if (tagged.contains(@intCast(index))) .verbatim else .template;
            },
            .template_element => if (tagged.contains(@intCast(index))) .verbatim else .template,
            .regexp_literal => .regexp,
            .jsx_text => .jsx,
            // JSX names have no escapes.
            .jsx_identifier => .verbatim,
            else => continue,
        };
        if (node.span.start & ast_mod.Ast.STRING_TABLE_BIT != 0 or node.span.start == node.span.end) continue;
        try found.append(arena, .{ .start = node.span.start, .end = node.span.end, .kind = kind });
    }
    for (scanner.comments.items) |comment| {
        const ours = std.mem.startsWith(u8, text[comment.start..comment.end], "//#region ");
        try found.append(arena, .{ .start = comment.start, .end = comment.end, .kind = if (ours) .region_comment else .verbatim });
    }
    std.mem.sort(Token, found.items, {}, Token.before);
    return found.items;
}

const Writer = struct {
    arena: std.mem.Allocator,
    options: Options,
    source: []const u8,
    /// The end of what `text` has of `source`.
    copied: usize,
    text: std.ArrayListUnmanaged(u8) = .empty,
    edits: TextEdits = .{},

    fn replace(self: *Writer, start: usize, end: usize, new: []const u8) !void {
        try self.text.appendSlice(self.arena, self.source[self.copied..start]);
        try self.text.appendSlice(self.arena, new);
        self.copied = end;
        try self.edits.replace(self.arena, self.source, start, end - start, new);
    }

    const Escape = enum { name, entity, unit };

    /// Escapes what is not ASCII between `start` and `end`.
    fn characters(self: *Writer, start: usize, end: usize, escape: Escape) !void {
        if (!self.options.ascii_only) return;
        var i = start;
        while (i < end) {
            if (self.source[i] < 0x80) {
                i += 1;
                continue;
            }
            const decoded = unicode.decodeUtf8(self.source[i..end]);
            const at = i;
            i += @max(decoded.len, 1);
            if (decoded.len < 2) continue;
            if (escape == .name and (!unicode.isIdentifierContinue(decoded.codepoint) or
                (decoded.codepoint > 0xFFFF and !self.options.brace_escapes))) continue;
            try self.character(at, i, decoded.codepoint, escape);
        }
    }

    fn character(self: *Writer, start: usize, end: usize, codepoint: u21, escape: Escape) !void {
        var buffer: [16]u8 = undefined;
        const new = (switch (escape) {
            .entity => std.fmt.bufPrint(&buffer, "&#x{X};", .{codepoint}),
            .name, .unit => if (codepoint <= 0xFFFF)
                std.fmt.bufPrint(&buffer, "\\u{x:0>4}", .{codepoint})
            else if (escape == .name)
                std.fmt.bufPrint(&buffer, "\\u{{{x}}}", .{codepoint})
            else
                std.fmt.bufPrint(&buffer, "\\u{x:0>4}\\u{x:0>4}", .{
                    0xD800 + ((codepoint - 0x10000) >> 10),
                    0xDC00 + ((codepoint - 0x10000) & 0x3FF),
                }),
        }) catch unreachable;
        try self.replace(start, end, new);
    }

    fn literal(self: *Writer, start: usize, end: usize, kind: Kind) !void {
        const requote = kind == .string and self.options.single_quotes and self.source[start] == '"';
        if (requote) try self.replace(start, start + 1, "'");
        var i = start + @intFromBool(requote);
        const content_end = end - @intFromBool(requote);
        while (i < content_end) {
            const at = i;
            const escaped = self.source[i] == '\\' and i + 1 < content_end;
            i += @intFromBool(escaped);
            const c = self.source[i];
            if (c >= 0x80 and self.options.ascii_only) {
                const decoded = unicode.decodeUtf8(self.source[i..content_end]);
                i += @max(decoded.len, 1);
                if (decoded.len < 2) continue;
                // Behind a backslash such a character stands for itself, and a line
                // break for nothing.
                if (escaped and (decoded.codepoint == 0x2028 or decoded.codepoint == 0x2029))
                    try self.replace(at, i, "")
                else
                    try self.character(at, i, decoded.codepoint, .unit);
                continue;
            }
            i += 1;
            if (!requote) continue;
            if (escaped and c == '"') try self.replace(at, i, "\"");
            if (!escaped and c == '\'') try self.replace(at, i, "\\'");
        }
        if (requote) try self.replace(content_end, end, "'");
    }
};
