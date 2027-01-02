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

/// Pages that are loaded on demand, each in a chunk of its own. They share leaves, a CommonJS file and
/// namespaces, and use the same names for different things.
fn writePages(dir: std.Io.Dir, allocator: std.mem.Allocator, pages: usize) !void {
    const print = std.fmt.allocPrint;
    try writeProject(dir, allocator);
    var routes: std.ArrayList(u8) = .empty;
    for (0..pages) |p| {
        const a = p % leaves;
        const b = (p * 5 + 2) % leaves;
        try test_helpers.writeFile(dir, try print(allocator, "part{d}.js", .{p}), try print(allocator,
            \\import {{ value{1d} as value, live{1d} }} from './top';
            \\const title = 'part{0d}', state = {{ title, value }};
            \\export function render(title) {{ const state = title + live{1d}; return [state, value].join(); }}
            \\export default state;
        , .{ p, b }));
        try test_helpers.writeFile(dir, try print(allocator, "page{d}.js", .{p}), try print(allocator,
            \\import * as all from './barrel{2d}';
            \\import old, {{ old{2d} }} from './old{2d}.cjs';
            \\import state, {{ render }} from './part{0d}';
            \\import {{ Leaf{1d}, space{1d}, named{1d} as title }} from './top';
            \\const value = old{2d} + {0d};
            \\export {{ render as view{0d}, title }};
            \\export default () => [render(title), value, new Leaf{1d}().name, space{1d}.default, state.title, Object.keys(all).length, old.call{2d}()].join();
        , .{ p, a, p % barrels }));
        try routes.appendSlice(allocator, try print(allocator, "  () => import('./page{d}'),\n", .{p}));
    }
    try test_helpers.writeFile(dir, "routes.js", try print(allocator, "import './main';\nexport const routes = [\n{s}];\nfor (const load of routes) load().then((page) => console.log(page.default()));\n", .{routes.items}));
}

fn expectSameFiles(expected: []const @import("../domain/emission/emitter.zig").OutputFile, actual: @TypeOf(expected)) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |a, b| {
        try std.testing.expectEqualStrings(a.path, b.path);
        try std.testing.expectEqualStrings(a.contents, b.contents);
        try std.testing.expectEqual(a.module_ids.len, b.module_ids.len);
        for (a.module_ids, b.module_ids) |x, y| try std.testing.expectEqualStrings(x, y);
        try std.testing.expectEqual(a.exports.len, b.exports.len);
        for (a.exports, b.exports) |x, y| try std.testing.expectEqualStrings(x, y);
    }
}

test "workers that emit whole chunks write what one thread writes" {
    const pages = 24;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePages(tmp.dir, arena.allocator(), pages);
    const entry = try test_helpers.absPath(&tmp, "routes.js");
    defer std.testing.allocator.free(entry);

    const from_threads = &@import("../domain/emission/chunks.zig").chunks_from_threads;
    for ([_]bool{ false, true }) |minify| for ([_]bool{ false, true }) |sourcemap| {
        var options: BundleOptions = .{ .entry_points = &.{entry}, .tree_shaking = true, .scope_hoist = true, .code_splitting = true };
        if (minify) modes.minified(&options);
        options.sourcemap.enable = sourcemap;
        options.max_threads = 1;
        const before = from_threads.load(.monotonic);
        var one = Bundler.init(gpa, options);
        defer one.deinit();
        const expected = try one.bundle(std.testing.io);
        defer expected.deinit(gpa);
        try std.testing.expect(!expected.hasErrors());
        try std.testing.expectEqual(before, from_threads.load(.monotonic));

        for ([_]u32{ 2, 8 }) |threads| {
            options.max_threads = threads;
            var several = Bundler.init(gpa, options);
            defer several.deinit();
            const actual = try several.bundle(std.testing.io);
            defer actual.deinit(gpa);
            try std.testing.expect(!actual.hasErrors());
            try expectSameFiles(expected.outputs.?, actual.outputs.?);
        }
        // Writing everything again on one thread would give the same files.
        try std.testing.expect(from_threads.load(.monotonic) - before >= 2 * pages);
    };
}

/// Files for everything that the linker and the tree shaker find out about one file at a time: constants
/// behind others, defaults that are only another name, functions that read `this` of a namespace, calls
/// without effects, names of external and CommonJS modules, and files that nothing needs.
fn writeLinks(dir: std.Io.Dir, allocator: std.mem.Allocator, files: usize, broken: bool) !void {
    const print = std.fmt.allocPrint;
    var barrel: std.ArrayList(u8) = .empty;
    var entry: std.ArrayList(u8) = .empty;
    for (0..files) |i| {
        try test_helpers.writeFile(dir, try print(allocator, "unit{d}.js", .{i}), if (i == 0)
            "export const size0 = 1, debug0 = false; const local = () => size0; export default local;"
        else
            try print(allocator,
                \\import previous, {{ size{1d}, debug{1d} }} from './unit{1d}';
                \\export const size{0d} = size{1d} + 1, debug{0d} = debug{1d};
                \\import {{ debug0 as off }} from './unit0';
                \\if (off) console.log('never{0d}');
                \\if (debug{1d}) console.log('debug{0d}');
                \\const local = () => [size{0d}, previous()].length;
                \\export default local;
            , .{ i, i - 1 }));
        try test_helpers.writeFile(dir, try print(allocator, "tools{d}.js", .{i}), try print(allocator,
            \\export function own() {{ return this.other(); }}
            \\export function other() {{ return 'tool{0d}'; }}
            \\export function unused() {{ return 'unused{0d}'; }}
            \\export const make = () => () => 'made{0d}';
        , .{i}));
        try test_helpers.writeFile(dir, try print(allocator, "old{d}.cjs", .{i}), try print(allocator, "exports.one = {d}; exports.two = 2;", .{i}));
        try test_helpers.writeFile(dir, try print(allocator, "idle{d}.js", .{i}), try print(allocator,
            \\import './quiet{0d}';
            \\export const idle{0d} = 'nobody{0d}';
        , .{i}));
        try test_helpers.writeFile(dir, try print(allocator, "quiet{d}.js", .{i}), if (i % 3 == 0)
            try print(allocator, "console.log('effect{d}');", .{i})
        else
            try print(allocator, "const quiet{0d} = {{ a: [{0d}] }};", .{i}));
        try test_helpers.writeFile(dir, try print(allocator, "use{d}.js", .{i}), try print(allocator,
            \\import {{ tools{0d}, size{0d} as size, shared, idle{0d}, outer{0d} }} from './barrel';
            \\import * as all from './tools{0d}';
            \\import * as old from './old{0d}.cjs';
            \\import {{ make }} from './tools{0d}';
            \\import unit from './unit{0d}';
            \\/* @__NO_SIDE_EFFECTS__ */ export function plain() {{ return {{}}; }}
            \\const closure = make(), unusedCall = plain();
            \\export const use{0d} = () => [tools{0d}.own(), all.other(), size, shared, old.one, closure(), unit(), outer{0d}].join();
        , .{i}));
        try barrel.appendSlice(allocator, try print(allocator,
            \\export * as tools{0d} from './tools{0d}';
            \\export * from './unit{0d}';
            \\export * from './idle{0d}';
            \\export * from './use{0d}';
            \\export {{ name{0d} as outer{0d} }} from 'outside';
            \\
        , .{i}));
        try entry.appendSlice(allocator, try print(allocator, "import {{ use{0d} }} from './barrel'; console.log(use{0d}());\n", .{i}));
    }
    try barrel.appendSlice(allocator, "export * from './left'; export * from './right';\n");
    try test_helpers.writeFile(dir, "left.js", "export { shared } from './tools'; export const both = 1;");
    try test_helpers.writeFile(dir, "right.js", "export { shared } from './tools'; export const both = 2;");
    try test_helpers.writeFile(dir, "tools.js", "export let shared = 'shared'; export const change = () => { shared += '!'; };");
    try test_helpers.writeFile(dir, "barrel.js", barrel.items);
    if (broken) for (0..files) |i| {
        const name = if (i % 2 == 0) "both" else try print(allocator, "missing{d}", .{i});
        try test_helpers.writeFile(dir, try print(allocator, "broken{d}.js", .{i}), try print(allocator, "import {{ {s} }} from './barrel'; console.log({s});", .{ name, name }));
        try entry.appendSlice(allocator, try print(allocator, "import './broken{d}';\n", .{i}));
    };
    try test_helpers.writeFile(dir, "main.js", entry.items);
}

test "workers that link and shake files find what one thread finds" {
    const files = if (builtin.sanitize_thread) 60 else 24;
    for ([_]bool{ false, true }) |broken| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeLinks(tmp.dir, arena.allocator(), files, broken);
        const entry = try test_helpers.absPath(&tmp, "main.js");
        defer std.testing.allocator.free(entry);
        for ([_]bool{ false, true }) |minify| {
            var options: BundleOptions = .{ .entry_points = &.{entry}, .tree_shaking = true, .scope_hoist = true, .external = &.{"outside"} };
            if (minify) modes.minified(&options);
            options.max_threads = 1;
            var one = Bundler.init(gpa, options);
            defer one.deinit();
            const expected = try one.bundle(std.testing.io);
            defer expected.deinit(gpa);
            try std.testing.expectEqual(broken, expected.hasErrors());
            if (!broken) {
                // What the files are made for does happen. `own` can reach `unused` through `this`.
                for ([_][]const u8{ "tool1", "unused1", "made1", "name1", "shared" }) |kept| try std.testing.expect(std.mem.indexOf(u8, expected.output, kept) != null);
                try std.testing.expect(std.mem.indexOf(u8, expected.output, "nobody1") == null);
                if (minify) try std.testing.expect(std.mem.indexOf(u8, expected.output, "never") == null);
            }
            for ([_]u32{ 2, 8 }) |threads| {
                options.max_threads = threads;
                var several = Bundler.init(gpa, options);
                defer several.deinit();
                const actual = try several.bundle(std.testing.io);
                defer actual.deinit(gpa);
                try std.testing.expectEqualStrings(expected.output, actual.output);
                const messages = expected.diagnostics orelse continue;
                try std.testing.expectEqual(messages.len, actual.diagnostics.?.len);
                for (messages, actual.diagnostics.?) |a, b| {
                    try std.testing.expectEqualStrings(a.message, b.message);
                    try std.testing.expectEqualStrings(a.file_path, b.file_path);
                }
            }
        }
    }
}
