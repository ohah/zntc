//! What the name of an output file says about its format.

const std = @import("std");

/// Node reads `.mjs` and `.cjs` in one way only, whatever package.json says. `Format` is an enum with
/// both; null when the name does not decide.
pub fn ofFile(comptime Format: type, name: []const u8) ?Format {
    if (std.mem.endsWith(u8, name, ".mjs")) return .esm;
    if (std.mem.endsWith(u8, name, ".cjs")) return .cjs;
    return null;
}

/// Why Node cannot run the file, or null when the format fits the name.
pub fn conflict(comptime Format: type, name: []const u8, format: Format) ?[]const u8 {
    const expected = ofFile(Format, name) orelse return null;
    if (expected == .cjs and format == .esm)
        return "The output is an ES module, but Node reads a .cjs file as CommonJS. Leave the format out, or use another extension";
    if (expected == .esm and format == .cjs)
        return "The output is CommonJS, but Node reads a .mjs file as an ES module. Leave the format out, or use another extension";
    return null;
}

test "only .mjs and .cjs decide the format" {
    const Format = enum { esm, cjs, iife };
    try std.testing.expectEqual(Format.esm, ofFile(Format, "dist/a.mjs").?);
    try std.testing.expectEqual(Format.cjs, ofFile(Format, ".cjs").?);
    try std.testing.expectEqual(null, ofFile(Format, "a.cjs.js"));
    try std.testing.expect(conflict(Format, "a.cjs", .esm) != null);
    try std.testing.expect(conflict(Format, "a.mjs", .cjs) != null);
    try std.testing.expectEqual(null, conflict(Format, "a.cjs", .iife));
    try std.testing.expectEqual(null, conflict(Format, "a.js", .cjs));
}
