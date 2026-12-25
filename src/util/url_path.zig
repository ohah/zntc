//! File names as parts of a URL. `packages/web/src/url.ts` and
//! `packages/core/bin/serve-access.mjs` do the same in JavaScript.

const std = @import("std");
const builtin = @import("builtin");

pub const Place = enum {
    /// A JavaScript string. Other names stay readable, the browser escapes them itself.
    script,
    /// HTML, CSS and comments, whose own syntax and character encoding matter as well.
    markup,
};

/// Escapes what would not be read as part of the name.
pub fn append(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8, place: Place) !void {
    for (name) |c| {
        const has_meaning = switch (c) {
            1...0x1f, 0x7f, '"', '#', '%', '?' => true,
            '\\' => builtin.os.tag != .windows,
            ' ', '&', '\'', '<', '>', ':', '^', '`', '{', '|', '}', 0x80...0xff => place == .markup,
            // Zero only occurs in the mark for a content hash that is not known yet.
            else => false,
        };
        if (has_meaning) {
            try out.print(allocator, "%{X:0>2}", .{c});
        } else {
            try out.append(allocator, if (c == '\\') '/' else c);
        }
    }
}

pub fn encode(allocator: std.mem.Allocator, name: []const u8, place: Place) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try append(&out, allocator, name, place);
    return out.toOwnedSlice(allocator);
}

/// The name that a path stands for, or null when it is malformed. An escaped separator or
/// zero byte stays as it is: no name has one, and it must not turn into a part of the path.
pub fn decode(allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(allocator, path.len);
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        const escaped = path[i] == '%';
        const c = if (escaped) hexByte(path[i + 1 ..]) orelse break else path[i];
        const length: usize = if (escaped) 3 else 1;
        if (escaped and (c == 0 or c == '/' or c == '\\')) {
            out.appendSliceAssumeCapacity(path[i..][0..length]);
        } else {
            out.appendAssumeCapacity(c);
        }
        i += length - 1;
    }
    if (i < path.len or !std.unicode.utf8ValidateSlice(out.items)) {
        out.deinit(allocator);
        return null;
    }
    return try out.toOwnedSlice(allocator);
}

/// The file that an address in a page or stylesheet names. A malformed address is a name.
pub fn fileName(allocator: std.mem.Allocator, address: []const u8) ![]u8 {
    return try decode(allocator, address) orelse try allocator.dupe(u8, address);
}

fn hexByte(digits: []const u8) ?u8 {
    if (digits.len < 2) return null;
    const high = std.fmt.charToDigit(digits[0], 16) catch return null;
    const low = std.fmt.charToDigit(digits[1], 16) catch return null;
    return high * 16 + low;
}

test "names survive a URL, and separators do not come out of one" {
    const t = std.testing;
    for ([_][]const u8{ "a b", "한글.png", "하", "100%.png", "a%20b", "a#b?c&d", "it's \"<x>\"", "[id].js", "x@2x.png", "" }) |name| {
        for ([_]Place{ .script, .markup }) |place| {
            const url = try encode(t.allocator, name, place);
            defer t.allocator.free(url);
            try t.expect(std.mem.indexOfAny(u8, url, "#?\"") == null);
            const back = (try decode(t.allocator, url)).?;
            defer t.allocator.free(back);
            try t.expectEqualStrings(name, back);
        }
    }
    const plain = "assets/[name]-1a.B_~@2x+(1),;=!$*.js";
    const same = try encode(t.allocator, plain, .markup);
    defer t.allocator.free(same);
    try t.expectEqualStrings(plain, same);

    for ([_][2][]const u8{ .{ "/a%2Fb", "/a%2Fb" }, .{ "/..%2f..%5cx%00", "/..%2f..%5cx%00" }, .{ "/%252e%252e", "/%2e%2e" }, .{ "/%2e%2E/", "/../" } }) |case| {
        const name = (try decode(t.allocator, case[0])).?;
        defer t.allocator.free(name);
        try t.expectEqualStrings(case[1], name);
    }
    // Cut off, not hexadecimal, not UTF-8, longer than needed, half of a character.
    for ([_][]const u8{ "/%", "/%4", "/%zz", "/%+1", "/%ff", "/%c0%ae%c0%ae/", "/%c0%af", "/%e0%80%af", "/%ed%a0%80", "/%ed%95" }) |path| {
        try t.expectEqual(null, try decode(t.allocator, path));
    }
}
