//! Saves in a running dev server: what a hot update reads again and what it sends.
const std = @import("std");
const Bundler = @import("../composition.zig").Bundler;
const BundleResult = @import("../composition.zig").BundleResult;
const IncrementalBundler = @import("../composition.zig").incremental.IncrementalBundler;
const test_helpers = @import("test_helpers.zig");
const writeFile = test_helpers.writeFile;
const absPath = test_helpers.absPath;

/// A React Native session: its modules are lowered to ES5 and linked with guarded calls,
/// and every save goes through `IncrementalBundler` as it does in the watch worker.
const Session = struct {
    tmp: *std.testing.TmpDir,
    ib: IncrementalBundler,

    /// `before_main` stands for the setup module that runs before every app. The runtime's
    /// own names belong to the first module, which no save in an app reads again.
    fn init(tmp: *std.testing.TmpDir, entry: []const []const u8, before_main: []const []const u8) Session {
        return .{ .tmp = tmp, .ib = IncrementalBundler.initWatch(std.testing.allocator, .{
            .entry_points = entry,
            .dev_mode = true,
            .collect_module_codes = true,
            .platform = .react_native,
            .format = .iife,
            .strict_execution_order = true,
            .configurable_exports = true,
            .entry_error_guard = true,
            .run_before_main = before_main,
        }, .live) };
    }

    fn start(self: *Session) !void {
        var result = try self.ib.build(std.testing.io, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        self.ib.settle(&result, true);
    }

    fn save(self: *Session, name: []const u8, source: []const u8) !BundleResult {
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(20), .awake) catch {};
        try writeFile(self.tmp.dir, name, source);
        const path = try absPath(self.tmp, name);
        defer std.testing.allocator.free(path);
        var changed: std.StringHashMapUnmanaged(void) = .empty;
        defer changed.deinit(std.testing.allocator);
        try changed.put(std.testing.allocator, path, {});
        var result = try self.ib.build(std.testing.io, .{ .changed_files = &changed, .changed_paths = &.{path} });
        errdefer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        return result;
    }

    /// The client receives `name`, and everything it receives is the code of a fresh build.
    fn expectFreshUpdate(self: *Session, result: *const BundleResult, name: []const u8) !void {
        const allocator = std.testing.allocator;
        const delivery = try self.ib.deliver(result, .{ .reparsed_only = true });
        defer delivery.deinit(allocator);
        const updates = delivery.updates orelse return error.UnexpectedReload;
        var options = self.ib.options;
        options.module_numbers = &self.ib.module_numbers;
        var fresh = Bundler.init(allocator, options);
        defer fresh.deinit();
        var expected = try fresh.bundle(std.testing.io);
        defer expected.deinit(allocator);
        var found = false;
        for (updates) |update| {
            if (std.mem.endsWith(u8, update.id, name)) found = true;
            const code = for (expected.module_dev_codes.?) |candidate| {
                if (std.mem.eql(u8, candidate.id, update.id)) break candidate.code;
            } else return error.UnknownUpdatedModule;
            // The last one also tells who imports the changed modules.
            try std.testing.expect(std.mem.startsWith(u8, update.code, code));
        }
        try std.testing.expect(found);
        self.ib.settle(result, true);
    }
};

fn writeSessionFiles(dir: std.Io.Dir) !void {
    try writeFile(dir, "index.js",
        \\import { label } from './label';
        \\import { steady } from './steady';
        \\import legacy from './legacy';
        \\import { Tally } from './tally';
        \\console.log(label(), steady([1]), legacy.c, new Tally().count());
    );
    try writeFile(dir, "core.js", "globalThis.core = true;");
    try writeFile(dir, "label.js", "export const label = () => 1;");
    try writeFile(dir, "steady.js",
        \\import { fn } from './fn';
        \\export const steady = (xs) => { class S { #v = 1; get() { return [...xs, this.#v, fn()]; } } return new S().get(); };
    );
    // The cycle makes linking check reads and write guarded calls into these modules.
    try writeFile(dir, "fn.js", "import { steady } from './steady';\nexport const fn = (...xs) => [...xs, typeof steady];");
    // Its only imports are the helpers that lowering adds.
    try writeFile(dir, "tally.js", "export class Tally { count() { return 1; } }");
    try writeFile(dir, "legacy.js", "module.exports = { c: 1 };");
}

test "saving one file leaves the modules it does not reach as they were" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSessionFiles(tmp.dir);
    const entry = try absPath(&tmp, "index.js");
    defer allocator.free(entry);
    const core = try absPath(&tmp, "core.js");
    defer allocator.free(core);
    var session = Session.init(&tmp, &.{entry}, &.{core});
    defer session.ib.deinit();
    try session.start();

    const State = struct { nodes: usize, scopes: usize, references: usize };
    var before: std.StringArrayHashMapUnmanaged(State) = .empty;
    defer before.deinit(allocator);
    const graph = &session.ib.persistent_graph.?;
    var modules = graph.modulesIterator();
    while (modules.next()) |module| {
        const semantic = module.semantic orelse continue;
        // The edited file and the module whose generated code names it are read again.
        if (std.mem.endsWith(u8, module.path, "label.js") or std.mem.endsWith(u8, module.path, "index.js")) continue;
        try before.put(allocator, module.path, .{
            .nodes = module.ast.?.nodes.items.len,
            .scopes = @intFromPtr(semantic.scopes.ptr),
            .references = @intFromPtr(semantic.references.ptr),
        });
    }
    // Three files of the program and the helpers that lowering imported.
    try std.testing.expect(before.count() > 3);
    // The first link added modules of its own, so names settle with the first save.
    var names: ?*const anyopaque = null;

    for ([_][]const u8{ "export const label = () => 2;", "export const label = () => 3;", "export const label = () => 4;" }) |source| {
        const hits = graph.topology_preserved_hits;
        var result = try session.save("label.js", source);
        defer result.deinit(allocator);
        try std.testing.expectEqual(hits + 1, graph.topology_preserved_hits);
        // A value-only edit keeps every name that linking chose.
        const current: *const anyopaque = session.ib.preserved_renames.?.fingerprint.ptr;
        if (names) |known| try std.testing.expectEqual(known, current);
        names = current;
        for (before.keys(), before.values()) |path, state| {
            const module = graph.getModule(graph.path_to_module.get(path).?).?;
            try std.testing.expectEqual(state.nodes, module.ast.?.nodes.items.len);
            try std.testing.expectEqual(state.scopes, @intFromPtr(module.semantic.?.scopes.ptr));
            try std.testing.expectEqual(state.references, @intFromPtr(module.semantic.?.references.ptr));
        }
        try session.expectFreshUpdate(&result, "label.js");
    }
}

test "an update holds the saved file, also when it comes after many others or brings a file along" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSessionFiles(tmp.dir);
    try writeFile(tmp.dir, "added.js", "export const added = () => 1;");
    const entry = try absPath(&tmp, "index.js");
    defer allocator.free(entry);
    var session = Session.init(&tmp, &.{entry}, &.{});
    defer session.ib.deinit();
    // The caches start over after every save, but not what the code calls modules.
    session.ib.rebuild_reset_interval = 1;
    try session.start();
    for ([_]struct { source: []const u8, updates: usize }{
        .{ .source = "export const label = () => 2;", .updates = 1 },
        .{ .source = "import { added } from './added'; export const label = () => added();", .updates = 2 },
        .{ .source = "export const label = () => 3;", .updates = 1 },
        .{ .source = "import { added } from './added'; export const label = () => added() + 1;", .updates = 2 },
    }) |case| {
        var result = try session.save("label.js", case.source);
        defer result.deinit(allocator);
        const delivery = try session.ib.deliver(&result, .{});
        defer delivery.deinit(allocator);
        const updates = delivery.updates orelse return error.UnexpectedReload;
        try std.testing.expectEqual(case.updates, updates.len);
        session.ib.settle(&result, true);
    }
}

test "a saved file reaches the client whatever its edit declares or imports" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSessionFiles(tmp.dir);
    const entry = try absPath(&tmp, "index.js");
    defer allocator.free(entry);
    const core = try absPath(&tmp, "core.js");
    defer allocator.free(core);
    var session = Session.init(&tmp, &.{entry}, &.{core});
    defer session.ib.deinit();
    try session.start();
    for ([_][]const u8{
        "export const label = () => { const steady_ns = 1; let local = [steady_ns]; return local[0]; };",
        "const __extend = 1, fn = 2, require_legacy = 3; export const label = () => __extend + fn + require_legacy;",
        // The same modules with one more edge between them: the graph is discovered again.
        "import { steady } from './steady';\nexport const label = () => steady([2]);",
        "export const label = () => 5;",
        "import legacy from './legacy';\nimport { fn as steady } from './fn';\nexport const label = () => legacy.c + steady();",
        "export const label = () => 6;",
    }) |source| {
        var result = try session.save("label.js", source);
        defer result.deinit(allocator);
        try session.expectFreshUpdate(&result, "label.js");
    }
}

// The runtime is written twice by hand, once to be read and once to be small.
test "both versions of the update runtime behave the same" {
    const rt = @import("../domain/emission/runtime/runtime_helpers.zig");
    const names = @import("../../runtime_helper_names.zig");
    const a = std.testing.allocator;
    const scenario = @embedFile("hmr_runtime_scenario.js");
    const marker = "/* RUNTIME */";
    const at = std.mem.indexOf(u8, scenario, marker).?;
    var printed: [2][]const u8 = undefined;
    for ([_]bool{ false, true }, &printed, 0..) |minify, *text, i| {
        errdefer for (printed[0..i]) |earlier| a.free(earlier);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(a);
        try source.appendSlice(a, scenario[0..at]);
        try rt.appendHmrRuntimeWithInternalNames(&source, a, minify, "__commonJS", "__esm", names.defaultEsmInteropRuntimeNames(false), .{});
        try source.appendSlice(a, scenario[at + marker.len ..]);
        try writeFile(tmp.dir, "page.cjs", source.items);
        const path = try absPath(&tmp, "page.cjs");
        defer a.free(path);
        const result = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", path } });
        defer a.free(result.stderr);
        errdefer a.free(result.stdout);
        try std.testing.expectEqualStrings("", result.stderr);
        text.* = result.stdout;
    }
    defer for (printed) |text| a.free(text);
    try std.testing.expectEqualStrings(printed[0], printed[1]);
    try std.testing.expect(std.mem.indexOf(u8, printed[0], "\neleven of ten\n-- numbers of another server\nguarded\nten\nnew eleven of ten\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, printed[0], "ready\nwaited w=w2,late=late\n"));
}

test "discovering the graph again adds nothing to a CommonJS module that is kept" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.js", "import legacy from './legacy';\nimport { steady } from './steady';\nconsole.log(legacy.c, steady());");
    try writeFile(tmp.dir, "steady.js", "export const steady = () => [0];");
    try writeFile(tmp.dir, "legacy.js",
        \\const own = { c: 1 };
        \\function read(name) { return own[name]; }
        \\module.exports = { get c() { return read('c'); } };
    );
    const entry = try absPath(&tmp, "index.js");
    defer allocator.free(entry);
    // A file nobody imports may be one that an import waits for. Without development mode
    // every save discovers the graph again.
    for ([_]struct { dev_mode: bool, saved: []const u8 }{
        .{ .dev_mode = true, .saved = "notes.txt" },
        .{ .dev_mode = false, .saved = "steady.js" },
    }) |case| {
        var session = Session.init(&tmp, &.{entry}, &.{});
        defer session.ib.deinit();
        session.ib.options.dev_mode = case.dev_mode;
        session.ib.options.collect_module_codes = case.dev_mode;
        try session.start();

        var held: usize = 0;
        for (0..6) |round| {
            const source = try std.fmt.allocPrint(allocator, "export const steady = () => [{d}];", .{round + 1});
            defer allocator.free(source);
            var result = try session.save(case.saved, source);
            defer result.deinit(allocator);
            session.ib.settle(&result, true);
            const graph = &session.ib.persistent_graph.?;
            var modules = graph.modulesIterator();
            const legacy = while (modules.next()) |module| {
                if (std.mem.endsWith(u8, module.path, "legacy.js")) break module;
            } else return error.MissingModule;
            const now = legacy.parse_arena.?.queryCapacity();
            if (round > 1) try std.testing.expectEqual(held, now);
            held = now;
        }
    }
}
