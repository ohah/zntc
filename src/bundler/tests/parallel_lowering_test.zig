//! Wrapped modules are lowered, and their statements are read, by several workers. Run this
//! file with `zig test -fsanitize-thread` after a change to anything that they can reach.
const std = @import("std");
const Bundler = @import("../composition.zig").Bundler;
const BundleOptions = @import("../composition.zig").BundleOptions;
const test_helpers = @import("test_helpers.zig");

const modules = 60;

/// Every module reads two others, one of them through a namespace, and a CommonJS file, and has
/// a function that only is strict because its file is a module. Another function can read a
/// variable too early, since all modules are in a circle: such a read asks for guarded calls in
/// the tree.
fn writeProject(dir: std.Io.Dir, allocator: std.mem.Allocator) !void {
    const print = std.fmt.allocPrint;
    var entry: std.ArrayList(u8) = .empty;
    for (0..modules) |i| {
        const left = (i + 1) % modules;
        const right = (i + 7) % modules;
        try test_helpers.writeFile(dir, try print(allocator, "m{d}.js", .{i}), try print(allocator,
            \\import {{ value{1d} as left, isStrict{1d} }} from './m{1d}';
            \\import * as right from './m{2d}';
            \\import {{ old{0d} }} from './old{0d}.cjs';
            \\export function early{0d}() {{ return value{0d}; }}
            \\export let value{0d} = {0d};
            \\export const read{0d} = () => [value{0d}++, left, right.value{2d}, old{0d}(), isStrict{1d}()].join();
            \\export function isStrict{0d}() {{ return this === undefined; }}
            \\export default function () {{ return read{0d}; }}
        , .{ i, left, right }));
        try test_helpers.writeFile(dir, try print(allocator, "old{d}.cjs", .{i}), try print(allocator,
            \\exports.unused{0d} = 1; exports.old{0d} = () => exports.own{0d} ?? {0d}; exports.other{0d} = require('./old{1d}.cjs');
        , .{ i, (i + 1) % modules }));
        try entry.appendSlice(allocator, try print(allocator, "import {{ read{0d} }} from './m{0d}'; console.log(read{0d}());\n", .{i}));
    }
    try test_helpers.writeFile(dir, "main.js", entry.items);
}

test "workers that lower wrapped modules write what one thread writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, arena.allocator());
    const entry = try test_helpers.absPath(&tmp, "main.js");
    defer std.testing.allocator.free(entry);
    for ([_]bool{ false, true }) |minify| {
        var outputs: [2][]const u8 = undefined;
        for (&outputs, [_]u32{ 1, 16 }) |*output, threads| {
            var bundler = Bundler.init(std.testing.allocator, .{
                .entry_points = &.{entry},
                .tree_shaking = true,
                .scope_hoist = true,
                .platform = .react_native,
                .strict_execution_order = true,
                .entry_error_guard = true,
                .minify_syntax = minify,
                .minify_identifiers = minify,
                .minify_whitespace = minify,
                .max_threads = threads,
            });
            defer bundler.deinit();
            const result = try bundler.bundle(std.testing.io);
            defer result.deinit(std.testing.allocator);
            try std.testing.expect(!result.hasErrors());
            output.* = try arena.allocator().dupe(u8, result.output);
        }
        // Calls that a pass puts into the tree have this name, those that are written as text a short one.
        try std.testing.expect(std.mem.indexOf(u8, outputs[0], "__zntc_guarded(") != null);
        try std.testing.expectEqualStrings(outputs[0], outputs[1]);
    }
}
