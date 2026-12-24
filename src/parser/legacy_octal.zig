//! 옛 8진수 표기(`017`, `"\101"`)와 `08` 을 같은 값의 요즘 표기로 바꾼다.
//!
//! 느슨한 모드에서만 쓸 수 있는 표기인데, 번들은 그런 파일을 strict 코드인 ES 모듈 안에 넣기도
//! 한다. 그대로 옮기면 번들 전체가 로드되지 않는다.

const std = @import("std");

/// `017` 은 `15`, `08.5` 는 `8.5`.
pub fn number(allocator: std.mem.Allocator, source: []const u8) ![]const u8 {
    if (std.fmt.parseInt(u128, source, 8)) |value| {
        return std.fmt.allocPrint(allocator, "{d}", .{value});
    } else |err| switch (err) {
        error.Overflow => return allocator.dupe(u8, source),
        error.InvalidCharacter => {}, // 8 이나 9 가 있으면 10진수다.
    }
    const digits = std.mem.trimStart(u8, source, "0");
    const starts_with_digit = digits.len > 0 and std.ascii.isDigit(digits[0]);
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ if (starts_with_digit) "" else "0", digits });
}

/// 따옴표까지 포함한 문자열 리터럴. `"\101"` 은 `"\x41"`, `"\8"` 은 `"8"`.
pub fn string(allocator: std.mem.Allocator, source: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < source.len) {
        if (source[i] != '\\' or i + 1 >= source.len) {
            try out.append(allocator, source[i]);
            i += 1;
            continue;
        }
        const first = source[i + 1];
        i += 2;
        switch (first) {
            '8', '9' => try out.append(allocator, first),
            '0'...'7' => {
                const longest: usize = if (first <= '3') 3 else 2;
                var value: u8 = first - '0';
                var length: usize = 1;
                while (length < longest and i < source.len and source[i] >= '0' and source[i] <= '7') : (length += 1) {
                    value = value * 8 + (source[i] - '0');
                    i += 1;
                }
                try out.print(allocator, "\\x{x:0>2}", .{value});
            },
            else => try out.appendSlice(allocator, &.{ '\\', first }),
        }
    }
    return out.toOwnedSlice(allocator);
}

test "legacy octal notation keeps its value" {
    const a = std.testing.allocator;
    const numbers = [_][2][]const u8{ .{ "017", "15" }, .{ "00", "0" }, .{ "08", "8" }, .{ "0089.5", "89.5" }, .{ "08e2", "8e2" }, .{ "01777777777777777777777", "18446744073709551615" } };
    for (numbers) |case| {
        const text = try number(a, case[0]);
        defer a.free(text);
        try std.testing.expectEqualStrings(case[1], text);
    }
    const strings = [_][2][]const u8{
        .{ "'\\101\\1012'", "'\\x41\\x412'" },
        .{ "\"\\08\"", "\"\\x008\"" },
        .{ "'\\477'", "'\\x277'" },
        .{ "'\\8\\n\\\\1'", "'8\\n\\\\1'" },
        .{ "'\\377é'", "'\\xffé'" },
    };
    for (strings) |case| {
        const text = try string(a, case[0]);
        defer a.free(text);
        try std.testing.expectEqualStrings(case[1], text);
    }
}
