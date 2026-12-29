//! 문자열 이스케이프 유틸리티 — JSON/JS 문자열 리터럴 공통
//!
//! 사용:
//!   const escaped = try escapeToOwned(alloc, input);
//!   defer alloc.free(escaped);
//!
//!   var buf: std.ArrayList(u8) = .empty;
//!   try appendEscaped(&buf, alloc, input);

const std = @import("std");

inline fn needsEscape(c: u8) bool {
    return c < 0x20 or c == '"' or c == '\\';
}

/// JSON uses two bytes for the common escapes and six for other controls.
inline fn escapeByte(c: u8, hex: *[6]u8) []const u8 {
    return switch (c) {
        '"' => "\\\"",
        '\\' => "\\\\",
        '\n' => "\\n",
        '\r' => "\\r",
        '\t' => "\\t",
        else => blk: {
            hex[4] = "01"[c >> 4];
            hex[5] = "0123456789abcdef"[c & 0xf];
            break :blk hex;
        },
    };
}

// On little-endian targets each set bit corresponds to one byte in source
// order. Other targets and those without a full vector use the scalar loop.
const vector_scan = @import("builtin").cpu.arch.endian() == .little and (std.simd.suggestVectorLength(u8) orelse 0) >= 16;
const Bytes = @Vector(16, u8);

inline fn escapeMask(bytes: Bytes) u16 {
    const special = (bytes < @as(Bytes, @splat(0x20))) |
        (bytes == @as(Bytes, @splat('"'))) |
        (bytes == @as(Bytes, @splat('\\')));
    if (!@reduce(.Or, special)) return 0;
    return @bitCast(special);
}

/// buf에 이스케이프된 문자열을 append한다 (따옴표 미포함).
/// JSON/JS 문자열 리터럴 내부에 사용.
pub fn appendEscaped(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, input: []const u8) !void {
    var i: usize = 0;
    var start: usize = 0;
    var hex = "\\u0000".*;
    // Consume every escape in each full block once. Leave runs of plain
    // text intact across block boundaries so they need only a single copy.
    while (vector_scan and input.len - i >= 16) : (i += 16) {
        var mask = escapeMask(input[i..][0..16].*);
        while (mask != 0) : (mask &= mask - 1) {
            const at = i + @ctz(mask);
            const replacement = escapeByte(input[at], &hex);
            try appendRun(buf, alloc, input[start..at], replacement);
            start = at + 1;
        }
    }
    for (input[i..], i..) |c, at| {
        if (!needsEscape(c)) continue;
        try appendRun(buf, alloc, input[start..at], escapeByte(c, &hex));
        start = at + 1;
    }
    if (start < input.len) try buf.appendSlice(alloc, input[start..]);
}

inline fn appendRun(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, plain: []const u8, replacement: []const u8) !void {
    const needed = std.math.add(usize, plain.len, replacement.len) catch return error.OutOfMemory;
    try buf.ensureUnusedCapacity(alloc, needed);
    if (plain.len != 0) buf.appendSliceAssumeCapacity(plain);
    if (replacement.len == 2)
        buf.appendSliceAssumeCapacity(replacement[0..2])
    else
        buf.appendSliceAssumeCapacity(replacement[0..6]);
}

/// 따옴표까지 포함한 JSON 문자열.
pub fn appendJsonString(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, input: []const u8) !void {
    // Short names usually need no escapes. Reserve both quotes with the name.
    if (input.len < 16) {
        for (input) |c| {
            if (needsEscape(c)) break;
        } else {
            try buf.ensureUnusedCapacity(alloc, input.len + 2);
            buf.appendAssumeCapacity('"');
            buf.appendSliceAssumeCapacity(input);
            buf.appendAssumeCapacity('"');
            return;
        }
    }
    try buf.append(alloc, '"');
    try appendEscaped(buf, alloc, input);
    try buf.append(alloc, '"');
}

/// As `appendEscaped`, for a writer.
pub fn writeEscaped(w: *std.Io.Writer, input: []const u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    var hex = "\\u0000".*;
    for (input, 0..) |c, i| {
        if (!needsEscape(c)) continue;
        try w.writeAll(input[start..i]);
        try w.writeAll(escapeByte(c, &hex));
        start = i + 1;
    }
    if (start < input.len) try w.writeAll(input[start..]);
}

pub fn writeJsonString(w: *std.Io.Writer, input: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    try writeEscaped(w, input);
    try w.writeByte('"');
}

test "JSON strings escape every control character and keep the rest" {
    const a = std.testing.allocator;
    var all: [256]u8 = undefined;
    for (&all, 0..) |*c, i| c.* = @intCast(i);
    // Bytes above ASCII are only valid as UTF-8, which passes through unchanged.
    for ([_][]const u8{ "", "plain", "\"", "a\"b\\c\nd\re\tf", "\x00\x08\x0c\x1f 한글 \u{2028}", all[0..128] }) |input| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        try appendJsonString(&buf, a, input);
        for (buf.items) |c| try std.testing.expect(c >= 0x20);
        const parsed = try std.json.parseFromSlice([]const u8, a, buf.items, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(input, parsed.value);

        var aw: std.Io.Writer.Allocating = .init(a);
        defer aw.deinit();
        try writeJsonString(&aw.writer, input);
        try std.testing.expectEqualStrings(buf.items, aw.writer.buffered());
    }
}

/// 이스케이프된 문자열을 새로 할당하여 반환한다 (따옴표 미포함).
/// caller가 free해야 한다.
pub fn escapeToOwned(alloc: std.mem.Allocator, input: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    try appendEscaped(&buf, alloc, input);
    return buf.toOwnedSlice(alloc);
}

test "buffered escape matches scalar writer for every byte, lane and short tail" {
    const a = std.testing.allocator;
    var buffered: std.ArrayList(u8) = .empty;
    defer buffered.deinit(a);
    var text: [80]u8 = undefined;
    var storage: [512]u8 = undefined;
    for (0..16) |offset| {
        for (0..65) |len| {
            const input = text[offset..][0..len];
            // Vary alignment and tail length independently. Exercise dense
            // runs of controls, ordinary text and bytes with the high bit set.
            for (input, 0..) |*c, i| c.* = @truncate(i * 13 + offset * 16 + len);
            if (len >= 33) {
                input[15] = '"';
                input[16] = '\\';
                input[31] = '\n';
                input[32] = 0x1f;
            }
            var expected = std.Io.Writer.fixed(&storage);
            try writeEscaped(&expected, input);
            buffered.clearRetainingCapacity();
            try buffered.append(a, '!');
            try appendEscaped(&buffered, a, input);
            try std.testing.expectEqual('!', buffered.items[0]);
            try std.testing.expectEqualStrings(expected.buffered(), buffered.items[1..]);

            expected = std.Io.Writer.fixed(&storage);
            try writeJsonString(&expected, input);
            buffered.clearRetainingCapacity();
            try appendJsonString(&buffered, a, input);
            try std.testing.expectEqualStrings(expected.buffered(), buffered.items);
        }
    }
}

test "JSON escapes keep UTF-8 split across blocks and encode adjacent controls exactly" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    const prefix = "123456789012345";
    const input = prefix ++ "한🙂\x00\x08\x0c\x1f\"\\\n\r\t" ++ prefix;
    const escaped = prefix ++ "한🙂\\u0000\\u0008\\u000c\\u001f\\\"\\\\\\n\\r\\t" ++ prefix;
    try appendJsonString(&buf, a, input);
    try std.testing.expectEqualStrings("\"" ++ escaped ++ "\"", buf.items);
    const owned = try escapeToOwned(a, input);
    defer a.free(owned);
    try std.testing.expectEqualStrings(escaped, owned);
}

test "escapeToOwned frees intermediate storage if an allocation fails" {
    const Check = struct {
        fn run(a: std.mem.Allocator) !void {
            const text = comptime @import("repeat.zig").bytes("123456789012345\x00\n\"", 40);
            const result = try escapeToOwned(a, &text);
            defer a.free(result);
            try std.testing.expectEqual(25 * 40, result.len);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

pub const DecodeError = error{
    InvalidStringLiteral,
    InvalidEscape,
} || std.mem.Allocator.Error;

/// JS string literal (양 끝 따옴표 포함) 의 escape 를 모두 디코드해 owned UTF-8 로 반환.
/// `\xHH`, `\uHHHH`, `\u{H...}`, `\n \t \r \b \f \v \0`, `\\ \" \' \``,
/// line continuation 처리.
/// 에러: `error.InvalidStringLiteral` (따옴표 누락/불일치), `error.InvalidEscape`
/// (불완전 hex escape, surrogate, legacy octal 등).
pub fn decodeJsStringLiteral(alloc: std.mem.Allocator, raw_with_quotes: []const u8) DecodeError![]u8 {
    if (raw_with_quotes.len < 2) return error.InvalidStringLiteral;
    const quote = raw_with_quotes[0];
    if ((quote != '"' and quote != '\'' and quote != '`') or
        raw_with_quotes[raw_with_quotes.len - 1] != quote)
        return error.InvalidStringLiteral;

    const body = raw_with_quotes[1 .. raw_with_quotes.len - 1];
    // 99% 의 export name 은 escape 가 없어 byte-wise 디코드 루프가 무의미하다 — dupe 한 번이면 끝.
    if (std.mem.indexOfScalar(u8, body, '\\') == null) return alloc.dupe(u8, body);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < body.len) {
        const c = body[i];
        if (c != '\\') {
            try out.append(alloc, c);
            i += 1;
            continue;
        }
        if (i + 1 >= body.len) return error.InvalidEscape;
        const esc = body[i + 1];
        switch (esc) {
            'b' => {
                try out.append(alloc, 0x08);
                i += 2;
            },
            't' => {
                try out.append(alloc, 0x09);
                i += 2;
            },
            'n' => {
                try out.append(alloc, 0x0A);
                i += 2;
            },
            'v' => {
                try out.append(alloc, 0x0B);
                i += 2;
            },
            'f' => {
                try out.append(alloc, 0x0C);
                i += 2;
            },
            'r' => {
                try out.append(alloc, 0x0D);
                i += 2;
            },
            '"', '\'', '\\', '`' => {
                try out.append(alloc, esc);
                i += 2;
            },
            '0' => {
                // legacy octal (`\0` 뒤에 0-9 가 오면 octal escape) 는 거부.
                if (i + 2 < body.len and body[i + 2] >= '0' and body[i + 2] <= '9') {
                    return error.InvalidEscape;
                }
                try out.append(alloc, 0);
                i += 2;
            },
            '\n' => i += 2, // LF line continuation
            '\r' => {
                i += 2;
                if (i < body.len and body[i] == '\n') i += 1; // CRLF
            },
            'x' => {
                if (i + 4 > body.len) return error.InvalidEscape;
                const hi = std.fmt.charToDigit(body[i + 2], 16) catch return error.InvalidEscape;
                const lo = std.fmt.charToDigit(body[i + 3], 16) catch return error.InvalidEscape;
                try out.append(alloc, @intCast(hi * 16 + lo));
                i += 4;
            },
            'u' => {
                const cp = decodeUnicodeHexEscape(body, &i) orelse return error.InvalidEscape;
                try appendCodepoint(&out, alloc, cp);
            },
            else => {
                try out.append(alloc, esc);
                i += 2;
            },
        }
    }

    return out.toOwnedSlice(alloc);
}

/// `raw[pos.*]` 가 `'\\'`, `raw[pos.*+1]` 이 `'u'` 라고 가정하고 `\uXXXX`
/// (정확히 4-hex) 또는 `\u{H...}` (가변 hex, 비어있지 않음) 를 디코드한다.
/// 성공 시 codepoint 반환 + pos 를 다음 위치로 진행. 실패 시 null + pos 변경 안 함.
/// surrogate (U+D800–U+DFFF) 거부 / BMP 제한 등 추가 정책은 호출자가 결정.
pub fn decodeUnicodeHexEscape(raw: []const u8, pos: *usize) ?u32 {
    var p = pos.*;
    if (p + 1 >= raw.len) return null;
    if (raw[p] != '\\' or raw[p + 1] != 'u') return null;
    p += 2;
    if (p >= raw.len) return null;

    var cp: u32 = 0;
    if (raw[p] == '{') {
        p += 1;
        var any = false;
        while (p < raw.len and raw[p] != '}') : (p += 1) {
            const d = std.fmt.charToDigit(raw[p], 16) catch return null;
            cp = cp * 16 + @as(u32, d);
            if (cp > 0x10FFFF) return null;
            any = true;
        }
        if (p >= raw.len or !any) return null;
        p += 1; // skip }
    } else {
        if (p + 4 > raw.len) return null;
        var k: usize = 0;
        while (k < 4) : (k += 1) {
            const d = std.fmt.charToDigit(raw[p + k], 16) catch return null;
            cp = cp * 16 + @as(u32, d);
        }
        p += 4;
    }

    pos.* = p;
    return cp;
}

fn appendCodepoint(out: *std.ArrayList(u8), alloc: std.mem.Allocator, cp: u32) DecodeError!void {
    if (cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return error.InvalidEscape;
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(@intCast(cp), &buf) catch return error.InvalidEscape;
    try out.appendSlice(alloc, buf[0..len]);
}

test "decodeUnicodeHexEscape" {
    // 4-hex form
    {
        var p: usize = 0;
        try std.testing.expectEqual(@as(?u32, 0x0066), decodeUnicodeHexEscape("\\u0066", &p));
        try std.testing.expectEqual(@as(usize, 6), p);
    }
    // 가변 \u{...}
    {
        var p: usize = 0;
        try std.testing.expectEqual(@as(?u32, 0x1F600), decodeUnicodeHexEscape("\\u{1F600}", &p));
        try std.testing.expectEqual(@as(usize, 9), p);
    }
    // pos 가 0 이 아닌 경우 (mid-string)
    {
        var p: usize = 1;
        try std.testing.expectEqual(@as(?u32, 0x0041), decodeUnicodeHexEscape("X\\u0041Y", &p));
        try std.testing.expectEqual(@as(usize, 7), p);
    }
    // 부족한 hex digit (4-hex 미달)
    {
        var p: usize = 0;
        try std.testing.expectEqual(@as(?u32, null), decodeUnicodeHexEscape("\\u00", &p));
        try std.testing.expectEqual(@as(usize, 0), p);
    }
    // 빈 `\u{}`
    {
        var p: usize = 0;
        try std.testing.expectEqual(@as(?u32, null), decodeUnicodeHexEscape("\\u{}", &p));
    }
    // `}` 누락
    {
        var p: usize = 0;
        try std.testing.expectEqual(@as(?u32, null), decodeUnicodeHexEscape("\\u{1F600", &p));
    }
    // 0x10FFFF 초과
    {
        var p: usize = 0;
        try std.testing.expectEqual(@as(?u32, null), decodeUnicodeHexEscape("\\u{110000}", &p));
    }
    // raw[pos] 가 `\u` 아님
    {
        var p: usize = 0;
        try std.testing.expectEqual(@as(?u32, null), decodeUnicodeHexEscape("foo", &p));
    }
    // hex 가 아닌 문자
    {
        var p: usize = 0;
        try std.testing.expectEqual(@as(?u32, null), decodeUnicodeHexEscape("\\uZZZZ", &p));
    }
}

test "decodeJsStringLiteral basic" {
    const a = std.testing.allocator;

    {
        const got = try decodeJsStringLiteral(a, "\"used\"");
        defer a.free(got);
        try std.testing.expectEqualStrings("used", got);
    }
    {
        const got = try decodeJsStringLiteral(a, "\"u\\x73ed\"");
        defer a.free(got);
        try std.testing.expectEqualStrings("used", got);
    }
    {
        const got = try decodeJsStringLiteral(a, "\"\\u0066oo\"");
        defer a.free(got);
        try std.testing.expectEqualStrings("foo", got);
    }
    {
        const got = try decodeJsStringLiteral(a, "\"\\u{1F600}\"");
        defer a.free(got);
        try std.testing.expectEqualSlices(u8, "\xF0\x9F\x98\x80", got);
    }
    {
        const got = try decodeJsStringLiteral(a, "\"a\\nb\\tc\"");
        defer a.free(got);
        try std.testing.expectEqualStrings("a\nb\tc", got);
    }
    {
        try std.testing.expectError(error.InvalidEscape, decodeJsStringLiteral(a, "\"\\x\""));
        try std.testing.expectError(error.InvalidEscape, decodeJsStringLiteral(a, "\"\\xZZ\""));
        try std.testing.expectError(error.InvalidEscape, decodeJsStringLiteral(a, "\"\\u{}\""));
        try std.testing.expectError(error.InvalidStringLiteral, decodeJsStringLiteral(a, ""));
    }
}
