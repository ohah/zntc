const std = @import("std");
const Files = @import("page_outputs.zig").Files;
const File = @import("../emission/output_file.zig").OutputFile;
const testing = std.testing;

fn decodeOwned(a: std.mem.Allocator, contents: []const u8) !void {
    const result = try Files.decode(contents, a);
    defer result.deinit(a);
    const out = result.chunks[0];
    try testing.expectEqualStrings("entry.js", out.path);
    try testing.expectEqualStrings("export {}", out.contents);
    try testing.expectEqualStrings("a.ts", out.module_ids[0]);
    try testing.expectEqualStrings("b.js", out.imports[0]);
    try testing.expectEqualStrings("a.css", out.stylesheets[0]);
    try testing.expectEqualStrings("default", out.exports[0]);
    try testing.expectEqualStrings("a.ts", out.public_entry_facade.?.source_path);
    try testing.expectEqualStrings("{}", out.sourcemap.?);
    try testing.expectEqualStrings("", out.legal_text.?);
    try testing.expectEqualStrings("\x00\xff", result.assets.?[0].contents);
    try testing.expect(result.assets.?[0].sourcemap == null);
}

test "page files restore separately owned chunks, metadata and binary assets" {
    var chunks = [_]File{.{
        .path = "entry.js",
        .contents = "export {}",
        .module_ids = &.{"a.ts"},
        .imports = &.{"b.js"},
        .stylesheets = &.{"a.css"},
        .exports = &.{"default"},
        .sourcemap = "{}",
        .legal_text = "",
        .public_entry_facade = .{ .source_path = "a.ts", .module_index = .none, .implementation_chunk = .none },
    }};
    var assets = [_]File{.{ .path = "img.png", .contents = "\x00\xff", .kind = .asset }};
    const files: Files = .{ .chunks = &chunks, .assets = &assets };
    const a = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try files.writeTo(&out.writer);
    const bytes = out.written();
    try testing.checkAllAllocationFailures(a, decodeOwned, .{bytes});
    for (0..bytes.len) |i| try testing.expectError(error.InvalidData, Files.decode(bytes[0..i], a));
    @memset(bytes[0..4], 0xfe);
    try testing.expectError(error.InvalidData, Files.decode(bytes, a));
}

test "page files cannot publish outside the output directory" {
    const a = testing.allocator;
    var chunks = [_]File{.{ .path = "sub/../../escape.js", .contents = "" }};
    const files: Files = .{ .chunks = &chunks, .assets = null };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try files.writeTo(&out.writer);
    const bytes = out.written();
    try testing.expectError(error.InvalidData, Files.decode(bytes, a));
}
