//! Modules are parsed and emitted by several workers that share one graph and one linker. Run
//! `node scripts/thread-sanitizer.mjs` after a change to anything that they can reach.
const std = @import("std");
const builtin = @import("builtin");
const Bundler = @import("../composition.zig").Bundler;
const BundleOptions = @import("../composition.zig").BundleOptions;
const test_helpers = @import("test_helpers.zig");

const leaves = if (builtin.sanitize_thread) 48 else 36;
const barrels = 6;
const users = if (builtin.sanitize_thread) 160 else 60;
/// The lock of the testing allocator would order the workers, and the sanitizer would see no race.
const gpa = if (builtin.sanitize_thread) std.heap.c_allocator else std.testing.allocator;

/// Every user reaches its imports through two barrels, so the workers resolve chains that no
/// earlier phase asked for.
fn writeProject(dir: std.Io.Dir, allocator: std.mem.Allocator) !void {
    const print = std.fmt.allocPrint;
    for (0..leaves) |i| {
        try test_helpers.writeFile(dir, try print(allocator, "leaf{d}.js", .{i}), try print(allocator,
            \\export const value{0d} = {0d}; export let live{0d} = 0;
            \\export function bump{0d}() {{ live{0d}++; }}
            \\/* @__NO_SIDE_EFFECTS__ */ export function pure{0d}() {{ return {{}}; }}
            \\export class Leaf{0d} {{ #name = '{0d}'; get name() {{ return this.#name; }} }}
            \\export default 'default{0d}';
        , .{i}));
    }
    var top: std.ArrayList(u8) = .empty;
    for (0..barrels) |b| {
        var barrel: std.ArrayList(u8) = .empty;
        var i = b;
        while (i < leaves) : (i += barrels) {
            try barrel.appendSlice(allocator, try print(allocator,
                \\export * from './leaf{0d}';
                \\export {{ default as named{0d}, value{0d} as other{0d} }} from './leaf{0d}';
                \\export * as space{0d} from './leaf{0d}';
                \\
            , .{i}));
        }
        try barrel.appendSlice(allocator, try print(allocator, "export * from './old{d}.cjs';\n", .{b}));
        try test_helpers.writeFile(dir, try print(allocator, "barrel{d}.js", .{b}), barrel.items);
        try test_helpers.writeFile(dir, try print(allocator, "old{d}.cjs", .{b}), try print(allocator, "exports.old{0d} = {0d}; exports.call{0d} = () => {0d};", .{b}));
        try top.appendSlice(allocator, try print(allocator, "export * from './barrel{d}';\n", .{b}));
    }
    try test_helpers.writeFile(dir, "top.js", top.items);
    var entry: std.ArrayList(u8) = .empty;
    for (0..users) |u| {
        const a = u % leaves;
        const b = (u * 7 + 3) % leaves;
        try test_helpers.writeFile(dir, try print(allocator, "user{d}.js", .{u}), try print(allocator,
            \\import {{ value{1d}, bump{1d}, live{1d}, pure{1d}, Leaf{2d}, named{2d}, other{2d}, space{1d} }} from './top';
            \\import * as all from './barrel{3d}';
            \\import {{ old{3d}, call{3d} }} from './old{3d}.cjs';
            \\pure{1d}(); pure{1d}(1);
            \\export function user{0d}() {{
            \\  bump{1d}();
            \\  return [value{1d}, live{1d} > 0, new Leaf{2d}().name, named{2d}, other{2d}, space{1d}.default,
            \\    Object.keys(all).length > 0, old{3d}, call{3d}()].join();
            \\}}
        , .{ u, a, b, u % barrels }));
        try entry.appendSlice(allocator, try print(allocator, "import {{ user{0d} }} from './user{0d}'; out.push(user{0d}());\n", .{u}));
    }
    try entry.appendSlice(allocator, "import('./later').then((m) => console.log([out.length, m.later()].join()));\n");
    try test_helpers.writeFile(dir, "later.js", "import { value3, space4 } from './top'; export const later = () => value3 + space4.value4;");
    try test_helpers.writeFile(dir, "main.js", try print(allocator, "const out = [];\n{s}", .{entry.items}));
}

fn build(options: []const *const fn (*BundleOptions) void) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, arena.allocator());
    const entry = try test_helpers.absPath(&tmp, "main.js");
    defer std.testing.allocator.free(entry);
    for (options) |set| {
        var chosen: BundleOptions = .{ .entry_points = &.{entry}, .tree_shaking = true, .scope_hoist = true };
        set(&chosen);
        var bundler = Bundler.init(gpa, chosen);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(gpa);
        try std.testing.expect(!result.hasErrors());
    }
}

const modes = struct {
    fn plain(_: *BundleOptions) void {}

    fn minified(options: *BundleOptions) void {
        options.minify_syntax = true;
        options.minify_identifiers = true;
        options.minify_whitespace = true;
    }

    fn split(options: *BundleOptions) void {
        options.code_splitting = true;
    }

    fn preserved(options: *BundleOptions) void {
        options.preserve_modules = true;
    }

    fn dev(options: *BundleOptions) void {
        options.dev_mode = true;
        options.collect_module_codes = true;
        options.tree_shaking = false;
    }

    fn native(options: *BundleOptions) void {
        dev(options);
        options.platform = .react_native;
        options.strict_execution_order = true;
        options.entry_error_guard = true;
    }
};

// Workers share the graph and the linker without writing to what others read.

test "workers that emit one file" {
    try build(&.{ modes.plain, modes.minified });
}

test "workers that emit several files" {
    try build(&.{ modes.split, modes.preserved });
}

test "workers that emit development modules" {
    try build(&.{ modes.dev, modes.native });
}
