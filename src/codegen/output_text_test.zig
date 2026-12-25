const std = @import("std");
const output_text = @import("output_text.zig");
const Mapping = @import("sourcemap.zig").Mapping;

/// Runs `source` and its rewritten form, which has to print the same.
fn expectSame(source: []const u8, options: output_text.Options, expected_stdout: []const u8) !void {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const result = (try output_text.rewrite(arena.allocator(), source, 0, options)).?;
    if (options.ascii_only) for (result.text) |c| try std.testing.expect(c < 0x80);
    if (options.single_quotes) try std.testing.expect(std.mem.indexOf(u8, result.text, "=\"") == null);
    for ([_][]const u8{ source, result.text }) |code| {
        const run = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", code } });
        defer a.free(run.stdout);
        defer a.free(run.stderr);
        if (run.stderr.len != 0) std.debug.print("{s}\n{s}\n", .{ code, run.stderr });
        try std.testing.expectEqualStrings(expected_stdout, run.stdout);
    }
}

fn expectText(source: []const u8, options: output_text.Options, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try output_text.rewrite(arena.allocator(), source, 0, options);
    try std.testing.expectEqualStrings(expected, if (result) |r| r.text else source);
}

const ascii: output_text.Options = .{ .ascii_only = true };
const single: output_text.Options = .{ .single_quotes = true };

test "ASCII output means the same as the source" {
    try expectSame(
        \\const 이름="값😀",o={키:1,"키2":2,메서드(){return this.키}};
        \\class 클래스{#비공개=5;get 값(){return this.#비공개}}
        \\console.log(이름,o.키,o["키2"],o.메서드(),new 클래스().값,`끝${이름}😀`);
    , ascii, "값😀 1 2 1 5 끝값😀😀\n");
    try expectSame("const 𠮷=1;console.log(𠮷,{𠮷}.𠮷,'𠮷'.length);", ascii, "1 1 2\n");
}

test "ASCII output of an escaped character keeps its meaning" {
    try expectSame("console.log('\\한\\\\é'.length,'a\\\u{2028}b',`\\한\u{2028}`.length,/^\\한$/.test('한'));", ascii, "3 ab 2 true\n");
}

test "ASCII output of regular expressions" {
    try expectSame(
        \\console.log(/^[가-힣]+😀\/é$/u.test("한글😀/é"),/^😀$/.test("😀"),/^[😀]$/u.test("😀"),"가가".match(/(?<이름>가)\k<이름>/).groups.이름);
    , ascii, "true true true 가\n");
}

test "a tag sees the text of its template, which stays as it is" {
    try expectText("String.raw`한${\"한\"}글`;`한`;", ascii, "String.raw`한${\"\\ud55c\"}글`;`\\ud55c`;");
}

test "JSX text and attributes use entities" {
    try expectText("x=<div title=\"é\">한😀{\"é\"}</div>;", ascii, "x=<div title=\"&#xE9;\">&#xD55C;&#x1F600;{\"\\u00e9\"}</div>;");
}

test "comments stay, except for the names of the files" {
    try expectText("//#region 한.js\n/*! é */f(\"é\");", ascii, "//#region \\ud55c.js\n/*! é */f(\"\\u00e9\");");
}

test "a name that the target cannot escape stays" {
    try expectText("𠮷(é);", .{ .ascii_only = true, .brace_escapes = false }, "𠮷(\\u00e9);");
}

test "single quotes mean the same as double ones" {
    try expectSame(
        \\const s="it's",t="\"q\"",u="a\\",v=`"${"x"}"`,r=/"'/.test("\"'");console.log(s,t,u,v,r,"한");
    , single, "it's \"q\" a\\ \"x\" true 한\n");
    try expectText("import a from\"./a.js\";\"use strict\";export{a as\"b c\"};", single, "import a from'./a.js';'use strict';export{a as'b c'};");
    try expectText("x=<a b=\"c\">\"d\"</a>;", single, "x=<a b=\"c\">\"d\"</a>;");
}

test "a script stays a script" {
    try expectText("with(o)f(\"é\",010);", ascii, "with(o)f(\"\\u00e9\",010);");
}

test "text that is not JavaScript is reported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.UnreadableOutput, output_text.rewrite(arena.allocator(), "f(\"é\"", 0, ascii));
}

test "mappings move with the text behind a change" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const banner = "/* é */\n";
    const result = (try output_text.rewrite(arena.allocator(), banner ++ "a;\nf(\"é\",b,\"😀\",c);d;\ne;", banner.len, ascii)).?;
    var mappings: std.ArrayList(Mapping) = .empty;
    defer mappings.deinit(a);
    // The banner, a, "é", b, c, d and e.
    for ([_][2]u32{ .{ 0, 5 }, .{ 1, 0 }, .{ 2, 2 }, .{ 2, 6 }, .{ 2, 13 }, .{ 2, 16 }, .{ 3, 0 } }) |at|
        try mappings.append(a, .{ .generated_line = at[0], .generated_column = at[1], .original_line = 0, .original_column = 0 });
    result.edits.moveAll(&mappings);
    try std.testing.expectEqual(7, mappings.items.len);
    try std.testing.expectEqual(5, mappings.items[0].generated_column);
    var lines = std.mem.splitScalar(u8, result.text, '\n');
    for ([_][]const u8{ "a;", "\"\\u00e9\"", "b,", "c)", "d;", "e;" }, mappings.items[1..]) |text, mapping| {
        lines.reset();
        for (1..mapping.generated_line) |_| _ = lines.next();
        try std.testing.expect(std.mem.startsWith(u8, lines.next().?[mapping.generated_column..], text));
    }
}
