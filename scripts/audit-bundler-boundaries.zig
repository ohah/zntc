//! Parse real Zig tokens so fixtures, comments and strings cannot be mistaken
//! for dependencies. Run from the repository root, also exercised by pre-push.
const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn among(name: []const u8, comptime values: []const []const u8) bool {
    for (values) |value| if (eq(name, value)) return true;
    return false;
}

fn starts(name: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, name, prefix);
}

const Rule = enum { host, cache, filesystem, application, lifecycle, analysis, domain, dynamic_import };

fn checkImport(file: []const u8, target: []const u8) ?Rule {
    if (starts(target, "../server/") or starts(target, "../app/") or starts(target, "../cli/") or starts(target, "../napi/") or
        starts(target, "../wasm/") or starts(target, "../../packages/") or among(target, &.{ "../main.zig", "../napi_entry.zig", "../server.zig" })) return .host;
    if (eq(file, "mod.zig")) return null;
    if (among(target, &.{ "disk_module_store.zig", "disk_cache.zig" }) and !among(file, &.{ "disk_module_store.zig", "adapters/module_cache.zig" })) return .cache;
    if (starts(target, "adapters/") and !eq(file, "bundler.zig")) return .host;
    if (among(target, &.{ "bundler.zig", "incremental.zig", "publication.zig", "application.zig" }) and
        !among(file, &.{ "bundler.zig", "incremental.zig", "publication.zig" })) return .application;
    if ((eq(file, "tree_shaker.zig") or starts(file, "tree_shaker/")) and eq(target, "linker.zig")) return .analysis;
    if ((eq(file, "linker.zig") or starts(file, "linker/")) and eq(target, "tree_shaker.zig")) return .analysis;
    if (among(file, &.{ "finalization.zig", "diagnostic_policy.zig", "symbol.zig", "types.zig" }) and
        among(target, &.{ "graph.zig", "chunk.zig", "emitter.zig", "linker.zig", "tree_shaker.zig", "fs.zig", "plugin.zig" })) return .domain;
    return null;
}

fn violation(a: Allocator, tree: *const Ast, file: []const u8, pos: u32) !?Rule {
    if (tree.tokenTag(pos) == .builtin and eq(tree.tokenSlice(pos), "@import")) {
        if (tree.tokenTag(pos + 2) != .string_literal or tree.tokenTag(pos + 3) != .r_paren) return .dynamic_import;
        const raw = try std.zig.string_literal.parseAlloc(a, tree.tokenSlice(pos + 2));
        if (!std.mem.endsWith(u8, raw, ".zig")) return null;
        const target = try std.fs.path.resolvePosix(a, &.{ std.fs.path.dirnamePosix(file) orelse ".", raw });
        return checkImport(file, target);
    }
    if (tree.tokenTag(pos) != .identifier or pos == 0 or tree.tokenTag(pos - 1) != .period) return null;
    const name = tree.tokenSlice(pos);
    if (!among(file, &.{ "fs.zig", "disk_cache.zig" }) and among(name, &.{ "cwd", "readFileAlloc", "readFileAllocOptions", "writeFileAbsolute", "openFile", "createFile", "openDir", "RealFS", "VirtualFS" })) return .filesystem;
    if (!eq(file, "application.zig") and among(name, &.{ "runBuildStart", "runBuildEnd", "runCloseBundle" })) return .lifecycle;
    if (eq(name, "tree_shaker") and !eq(file, "mod.zig")) return .analysis;
    return null;
}

// Mark helpers only reachable from tests. A helper also referenced from
// production is audited, as are new private declarations with no callers.
const Decl = struct {
    start: u32,
    end: u32,
    is_test: bool,
    public: bool,
    test_used: bool = false,
    prod_used: bool = false,
};

fn mark(tree: *const Ast, decls: []Decl, names: *const std.StringHashMapUnmanaged(usize), testing: bool) void {
    var changed = true;
    while (changed) {
        changed = false;
        for (decls) |decl| {
            if (if (testing) !decl.test_used else !decl.prod_used) continue;
            var i = decl.start;
            while (i <= decl.end) : (i += 1) {
                if (tree.tokenTag(i) != .identifier) continue;
                const other = names.get(tree.tokenSlice(i)) orelse continue;
                const flag = if (testing) &decls[other].test_used else &decls[other].prod_used;
                if (!flag.*) {
                    flag.* = true;
                    changed = true;
                }
            }
        }
    }
}

fn inspect(a: Allocator, file: []const u8, source: [:0]const u8, report: bool) !?Rule {
    const tree = try Ast.parse(a, source, .{});
    if (tree.errors.len != 0) {
        std.debug.print("Cannot parse {s}\n", .{file});
        return error.InvalidZig;
    }
    const decls = try a.alloc(Decl, tree.rootDecls().len);
    var names: std.StringHashMapUnmanaged(usize) = .empty;
    for (tree.rootDecls(), decls, 0..) |node, *decl, index| {
        const start = tree.firstToken(node);
        const is_test = tree.nodeTag(node) == .test_decl;
        decl.* = .{ .start = start, .end = tree.lastToken(node), .is_test = is_test, .test_used = is_test, .public = tree.tokenTag(start) == .keyword_pub };
        if (is_test) continue;
        const token = tree.nodeMainToken(node);
        switch (tree.tokenTag(token)) {
            .keyword_fn, .keyword_const, .keyword_var => if (tree.tokenTag(token + 1) == .identifier) {
                try names.put(a, tree.tokenSlice(token + 1), index);
            },
            else => {},
        }
    }
    mark(&tree, decls, &names, true);
    for (decls) |*decl| decl.prod_used = !decl.is_test and (decl.public or !decl.test_used);
    mark(&tree, decls, &names, false);
    var first: ?Rule = null;
    for (decls) |decl| {
        if (!decl.prod_used or decl.is_test) continue;
        var pos = decl.start;
        while (pos <= decl.end) : (pos += 1) {
            if (try violation(a, &tree, file, pos)) |rule| {
                if (!report) return rule;
                const line = std.mem.count(u8, source[0..tree.tokenStart(pos)], "\n") + 1;
                std.debug.print("src/bundler/{s}:{d} violates {s} boundary\n", .{ file, line, @tagName(rule) });
                first = first orelse rule;
            }
        }
    }
    return first;
}

fn verifyRules(a: Allocator) !void {
    const Probe = struct { []const u8, [:0]const u8, ?Rule };
    const probes = [_]Probe{
        .{ "graph/scan.zig", "const h = @import(\"../../server/mime.zig\");", .host },
        .{ "graph.zig", "const c = @import(\"./disk_module_store.zig\");", .cache },
        .{ "linker.zig", "const s = @import(\"tree_shaker.zig\");", .analysis },
        .{ "tree_shaker/pass.zig", "const l = @import(\"../linker.zig\");", .analysis },
        .{ "emitter/chunks.zig", "const o = @import(\"../bundler.zig\").OutputExports;", .application },
        .{ "symbol.zig", "const g = @import(\"graph.zig\");", .domain },
        .{ "graph.zig", "fn bad() void { x.runCloseBundle(); }", .lifecycle },
        .{ "graph.zig", "const Dir = std.Io.Dir; fn bad() void { _ = Dir.cwd(); }", .filesystem },
        .{ "graph.zig", "fn hidden() void { _ = Dir.cwd(); } test { hidden(); } pub fn run() void { hidden(); }", .filesystem },
        .{ "graph.zig", "fn helper() void { _ = Dir.cwd(); } test { helper(); }", null },
        .{ "graph.zig", "const fixture = \"Dir.cwd()\"; // x.runCloseBundle()\n", null },
        .{ "graph.zig", "const h = @import(\"../ser\" ++ \"ver/mime.zig\");", .dynamic_import },
        .{ "fs.zig", "fn read() void { _ = Dir.cwd(); }", null },
    };
    for (probes) |probe| {
        const actual = try inspect(a, probe[0], probe[1], false);
        if (probe[2] != actual) {
            std.debug.print("Boundary self-test failed for {s}: expected {any}, found {any}\n", .{ probe[1], probe[2], actual });
            return error.MissedBoundary;
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    try verifyRules(a);
    var dir = try std.Io.Dir.cwd().openDir(init.io, "src/bundler", .{ .iterate = true });
    defer dir.close(init.io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var failed = false;
    var count: usize = 0;
    while (try walker.next(init.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const file = try tmp.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, file, '\\', '/');
        if (std.mem.endsWith(u8, file, "_test.zig") or starts(file, "bundler_test/") or eq(file, "test_helpers.zig")) continue;
        const source = try dir.readFileAllocOptions(init.io, entry.path, tmp, .unlimited, .@"1", 0);
        if (try inspect(tmp, file, source, true) != null) failed = true;
        count += 1;
    }
    if (failed or count == 0) return error.BundlerBoundaryViolation;
    std.debug.print("Bundler boundary audit passed ({d} Zig files, 13 self-tests)\n", .{count});
}
