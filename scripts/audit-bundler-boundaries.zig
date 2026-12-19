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

const Rule = enum { unclassified, host, cache, filesystem, application, lifecycle, analysis, domain, dynamic_import, adapter, composition, tests };
const Layer = enum { domain, port, application, adapter, composition, facade, tests };

fn layer(file: []const u8) ?Layer {
    if (eq(file, "mod.zig")) return .facade;
    if (eq(file, "composition.zig")) return .composition;
    if (starts(file, "tests/")) return .tests;
    const owner: Layer = if (starts(file, "domain/"))
        .domain
    else if (starts(file, "ports/"))
        .port
    else if (starts(file, "application/"))
        .application
    else if (starts(file, "adapters/"))
        .adapter
    else
        return null;
    return if (std.mem.endsWith(u8, file, "_test.zig")) .tests else owner;
}

fn checkImport(file: []const u8, target: []const u8) ?Rule {
    // Resolve from a common repository root. A trip through ../bundler must not
    // turn a forbidden internal dependency into an unrelated compiler import.
    if (!starts(target, "src/bundler/")) {
        if (!starts(target, "src/")) return .host;
        const sibling = target["src/".len..];
        const component = std.mem.sliceTo(sibling, '/');
        if (among(component, &.{ "server", "app", "cli", "napi", "wasm", "tests", "fixtures", "test262", "main.zig", "napi_entry.zig", "server.zig", "root.zig", "test_arena.zig", "test_fixtures.zig" }) or
            std.mem.endsWith(u8, sibling, "_test.zig")) return .host;
        return null;
    }
    const name = target["src/bundler/".len..];
    const from = layer(file) orelse return .unclassified;
    const to = layer(name) orelse return .unclassified;
    if (to == .tests) return .tests;
    if (from == .facade) return null;
    if (to == .facade or to == .composition) return .composition;
    if (to == .application and from != .application and from != .composition) return .application;
    if (among(name, &.{ "adapters/cache/disk_module_store.zig", "adapters/cache/disk_cache.zig" }) and
        !among(file, &.{ "adapters/cache/disk_module_store.zig", "adapters/cache/module_cache.zig" })) return .cache;
    if (to == .adapter and from != .adapter and from != .composition) return .adapter;
    if ((starts(file, "domain/linking/") and starts(name, "domain/tree_shaking/")) or
        (starts(file, "domain/tree_shaking/") and starts(name, "domain/linking/"))) return .analysis;
    if ((starts(file, "domain/emission/") or starts(file, "domain/chunk/")) and eq(name, "domain/tree_shaking/tree_shaker.zig")) return .analysis;
    if (among(file, &.{ "domain/finalization.zig", "domain/diagnostic_policy.zig", "domain/symbol/symbol.zig", "domain/types.zig", "domain/phase.zig", "domain/analysis/wrapper_edge.zig" }) and
        (starts(name, "domain/emission/") or starts(name, "domain/linking/") or starts(name, "domain/chunk/") or
            starts(name, "domain/tree_shaking/") or eq(name, "domain/graph/graph.zig") or to == .port)) return .domain;
    return null;
}

fn identifier(a: Allocator, tree: *const Ast, pos: u32) ![]const u8 {
    const raw = tree.tokenSlice(pos);
    if (starts(raw, "@\"")) return std.zig.string_literal.parseAlloc(a, raw[1..]);
    return raw;
}

fn diskAccess(file: []const u8) bool {
    return among(file, &.{ "adapters/filesystem/filesystem.zig", "adapters/cache/disk_cache.zig", "adapters/output/disk.zig" });
}

fn checkMember(file: []const u8, name: []const u8) ?Rule {
    if (!diskAccess(file) and among(name, &.{ "posix", "process", "getenv" })) return .host;
    if (!diskAccess(file) and among(name, &.{
        "Dir",                  "File",                      "cwd",            "readFileAlloc",      "readFileAllocOptions", "writeFile",         "writeFileAbsolute", "createFileAtomic",  "openFile",            "openFileAbsolute",
        "createFile",           "createFileAbsolute",        "openDir",        "openDirAbsolute",    "createDir",            "createDirAbsolute", "createDirPath",     "createDirPathOpen", "createDirPathStatus", "deleteDir",
        "deleteDirAbsolute",    "deleteTree",                "deleteFile",     "deleteFileAbsolute", "copyFile",             "copyFileAbsolute",  "updateFile",        "accessAbsolute",    "realPathFile",        "realPathFileAlloc",
        "realPathFileAbsolute", "realPathFileAbsoluteAlloc", "renameAbsolute", "renamePreserve",     "readLink",             "readLinkAbsolute",  "hardLink",          "symLink",           "symLinkAbsolute",     "symLinkAtomic",
        "RealFS",               "VirtualFS",
    })) return .filesystem;
    if (!eq(file, "application/lifecycle.zig") and among(name, &.{ "runBuildStart", "runBuildEnd", "runCloseBundle" })) return .lifecycle;
    if (eq(name, "tree_shaker") and !eq(file, "mod.zig")) return .analysis;
    return null;
}

fn violation(a: Allocator, tree: *const Ast, file: []const u8, pos: u32) !?Rule {
    if (tree.tokenTag(pos) == .builtin) {
        const builtin = tree.tokenSlice(pos);
        if (!diskAccess(file) and among(builtin, &.{ "@cImport", "@extern" })) return .host;
        // A literal @field can access the same IO or lifecycle symbols as a
        // member expression. Preserve generic field iteration over visitors.
        if (eq(builtin, "@field")) {
            const end = tree.tokens.len;
            var at = pos + 2;
            var depth: usize = 1;
            while (at < end and depth != 0) : (at += 1) switch (tree.tokenTag(at)) {
                .l_paren => depth += 1,
                .r_paren => depth -= 1,
                .comma => if (depth == 1 and tree.tokenTag(at + 1) == .string_literal and tree.tokenTag(at + 2) == .r_paren) {
                    return checkMember(file, try std.zig.string_literal.parseAlloc(a, tree.tokenSlice(at + 1)));
                },
                else => {},
            };
        }
        if (eq(builtin, "@embedFile") and !diskAccess(file)) return .filesystem;
        if (!eq(builtin, "@import")) return null;
        if (tree.tokenTag(pos + 2) != .string_literal or tree.tokenTag(pos + 3) != .r_paren) return .dynamic_import;
        const raw = try std.zig.string_literal.parseAlloc(a, tree.tokenSlice(pos + 2));
        if (among(raw, &.{ "std", "builtin" })) return null;
        if (!std.mem.endsWith(u8, raw, ".zig")) return .host;
        std.mem.replaceScalar(u8, raw, '\\', '/');
        if (std.fs.path.isAbsolutePosix(raw) or std.fs.path.isAbsoluteWindows(raw)) return .host;
        const target = try std.fs.path.resolvePosix(a, &.{ "src/bundler", std.fs.path.dirnamePosix(file) orelse ".", raw });
        return checkImport(file, target);
    }
    if (tree.tokenTag(pos) != .identifier or pos == 0 or tree.tokenTag(pos - 1) != .period) return null;
    const name = try identifier(a, tree, pos);
    // A cwd option is data. Dir.cwd, its aliases and direct calls remain forbidden.
    if (eq(name, "cwd") and (tree.tokenTag(pos + 1) == .equal or
        (pos >= 2 and eq(tree.tokenSlice(pos - 2), "self") and tree.tokenTag(pos + 1) != .l_paren))) return null;
    return checkMember(file, name);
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

const TestEnds = std.AutoHashMapUnmanaged(u32, u32);

fn mark(a: Allocator, tree: *const Ast, decls: []Decl, names: *const std.StringHashMapUnmanaged(usize), tests: *const TestEnds, testing: bool) !void {
    var changed = true;
    while (changed) {
        changed = false;
        for (decls) |decl| {
            if (if (testing) !decl.test_used else !decl.prod_used) continue;
            var i = decl.start;
            while (i <= decl.end) : (i += 1) {
                if (!testing and tree.tokenTag(i) == .keyword_test) {
                    i = tests.get(i).?;
                    continue;
                }
                if (tree.tokenTag(i) != .identifier) continue;
                const other = names.get(try identifier(a, tree, i)) orelse continue;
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
    const owner = layer(file) orelse {
        if (report) std.debug.print("src/bundler/{s} violates unclassified boundary\n", .{file});
        return .unclassified;
    };
    if (owner == .tests) return null;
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
                try names.put(a, try identifier(a, &tree, token + 1), index);
            },
            else => {},
        }
    }
    // A pub struct may contain nested test blocks. Do not mark its test
    // references as production dependencies or skip the rest of the struct.
    var tests: TestEnds = .empty;
    var fields: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    for (tree.nodes.items(.tag), 0..) |tag, idx| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(idx));
        if (tag == .test_decl) {
            const start = tree.firstToken(node);
            const end = tree.lastToken(node);
            try tests.put(a, start, end);
            var i = start;
            while (i <= end) : (i += 1) {
                if (tree.tokenTag(i) != .identifier) continue;
                if (names.get(try identifier(a, &tree, i))) |other| decls[other].test_used = true;
            }
        } else if (tag == .builtin_call_two or tag == .builtin_call_two_comma) {
            const pos = tree.nodeMainToken(node);
            if (!eq(tree.tokenSlice(pos), "@field")) continue;
            var buffer: [2]Ast.Node.Index = undefined;
            const args = tree.builtinCallParams(&buffer, node).?;
            if (args.len == 2 and tree.nodeTag(args[1]) == .string_literal) {
                const raw = tree.tokenSlice(tree.nodeMainToken(args[1]));
                try fields.put(a, pos, try std.zig.string_literal.parseAlloc(a, raw));
            }
        }
    }
    try mark(a, &tree, decls, &names, &tests, true);
    for (decls) |*decl| decl.prod_used = !decl.is_test and (decl.public or !decl.test_used);
    try mark(a, &tree, decls, &names, &tests, false);
    var first: ?Rule = null;
    for (decls) |decl| {
        if (!decl.prod_used or decl.is_test) continue;
        var pos = decl.start;
        while (pos <= decl.end) : (pos += 1) {
            if (tree.tokenTag(pos) == .keyword_test) {
                pos = tests.get(pos).?;
                continue;
            }
            const rule_at_pos = if (tree.tokenTag(pos) == .builtin and fields.contains(pos))
                checkMember(file, fields.get(pos).?)
            else
                try violation(a, &tree, file, pos);
            if (rule_at_pos) |rule| {
                if (!report) return rule;
                const line = std.mem.count(u8, source[0..tree.tokenStart(pos)], "\n") + 1;
                std.debug.print("src/bundler/{s}:{d} violates {s} boundary\n", .{ file, line, @tagName(rule) });
                first = first orelse rule;
            }
        }
    }
    return first;
}

fn verifyRules(a: Allocator) !usize {
    const Probe = struct { []const u8, [:0]const u8, ?Rule };
    const probes = [_]Probe{
        .{ "domain/graph/scan.zig", "const h = @import(\"../../../server/mime.zig\");", .host },
        .{ "domain/graph/graph.zig", "const c = @import(\"../../adapters/cache/disk_module_store.zig\");", .cache },
        .{ "domain/linking/linker.zig", "const s = @import(\"../tree_shaking/tree_shaker.zig\");", .analysis },
        .{ "domain/tree_shaking/pass.zig", "const l = @import(\"../linking/linker.zig\");", .analysis },
        .{ "domain/emission/chunks.zig", "const o = @import(\"../../application/build.zig\").OutputExports;", .application },
        .{ "domain/symbol/symbol.zig", "const g = @import(\"../graph/graph.zig\");", .domain },
        .{ "domain/graph/graph.zig", "fn bad() void { x.runCloseBundle(); }", .lifecycle },
        .{ "domain/graph/graph.zig", "const Dir = std.Io.Dir; fn bad() void { _ = Dir.cwd(); }", .filesystem },
        .{ "domain/graph/graph.zig", "fn hidden() void { _ = Dir.cwd(); } test { hidden(); } pub fn run() void { hidden(); }", .filesystem },
        .{ "domain/graph/graph.zig", "fn helper() void { _ = Dir.cwd(); } test { helper(); }", null },
        .{ "domain/graph/graph.zig", "const fixture = \"Dir.cwd()\"; // x.runCloseBundle()\n", null },
        .{ "domain/graph/graph.zig", "const h = @import(\"../../../ser\" ++ \"ver/mime.zig\");", .dynamic_import },
        .{ "adapters/filesystem/filesystem.zig", "fn read() void { _ = Dir.cwd(); }", null },
        .{ "domain/linking/linker.zig", "pub const T = @import(\"../../mod.zig\").TreeShaker;", .composition },
        .{ "domain/tree_shaking/tree_shaker.zig", "pub const L = @import(\"../../mod.zig\").Linker;", .composition },
        .{ "domain/linking/pass/a.zig", "pub const T = @import(\"../../tree_shaking/import_records.zig\");", .analysis },
        .{ "domain/tree_shaking/a/b.zig", "pub const L = @import(\"../../linking/metadata.zig\");", .analysis },
        .{ "domain/analysis/wrapper_edge.zig", "pub const E = @import(\"../emission/emitter.zig\");", .domain },
        .{ "domain/graph/graph.zig", "fn f() void { _ = @import(\"std\").Io.Dir.@\"cwd\"(); }", .filesystem },
        .{ "ports/output.zig", "fn f(dir: anytype) void { dir.writeFile(); }", .filesystem },
        .{ "ports/filesystem.zig", "fn f(dir: anytype) void { dir.@\"write\\x46ile\"(); }", .filesystem },
        .{ "ports/filesystem.zig", "const f = @field(directory, \"writeFile\");", .filesystem },
        .{ "domain/a.zig", "const f = @embedFile(\"input.json\");", .filesystem },
        .{ "domain/a.zig", "const f = x.@\"cwd\";", .filesystem },
        .{ "domain/a.zig", "const f = x.@\"runBuildEnd\";", .lifecycle },
        .{ "application/lifecycle.zig", "fn f() void { x.runBuildStart(); }", null },
        .{ "application/build.zig", "const a = @import(\"../adapters/plugin/native.zig\");", .adapter },
        .{ "application/build.zig", "const a = @import(\"../mod.zig\");", .composition },
        .{ "application/build.zig", "const a = @import(\"../composition.zig\");", .composition },
        .{ "ports/output.zig", "const a = @import(\"../application/publication.zig\");", .application },
        .{ "ports/plugin.zig", "const a = @import(\"../adapters/plugin/native.zig\");", .adapter },
        .{ "ports/plugin.zig", "const a = @import(\"../../bundler/./domain/../mod.zig\");", .composition },
        .{ "ports/plugin.zig", "const a = @import(\"..\\\\composition.zig\");", .composition },
        .{ "ports/plugin.zig", "const a = @import(\"../tests/test_helpers.zig\");", .tests },
        .{ "ports/plugin.zig", "const a = @import(\"../domain/graph/cycles_test.zig\");", .tests },
        .{ "ports/plugin.zig", "const a = @import(\"../../root.zig\");", .host },
        .{ "ports/plugin.zig", "const a = @import(\"zntc_lib\");", .host },
        .{ "domain/a.zig", "const a = @import(\"/src/bundler/mod.zig\");", .host },
        .{ "domain/a.zig", "const a = @import(\"../../../packages/wasm/src/wasm_bundler_entry.zig\");", .host },
        .{ "domain/emission/runtime/tester.zig", "const a = @import(\"../../tree_shaking/tree_shaker.zig\");", .analysis },
        .{ "domain/chunk/chunk.zig", "const a = @import(\"../tree_shaking/tree_shaker.zig\");", .analysis },
        .{ "other/hidden.zig", "const value = 1;", .unclassified },
        .{ "hidden.zig", "", .unclassified },
        .{ "domain/graph/graph.zig", "const a = @import(\"../../unclassified.zig\");", .unclassified },
        .{ "domain/a.zig", "const a = @import(\"../ports/filesystem.zig\");", null },
        .{ "domain/a.zig", "fn f(fs: anytype) void { fs.readFile(); }", null },
        .{ "domain/a.zig", "const spawn = std.process.run;", .host },
        .{ "application/a.zig", "const read = std.posix.read;", .host },
        .{ "ports/a.zig", "const env = std.c.getenv;", .host },
        .{ "domain/a.zig", "const io = @cImport({ @cInclude(\"stdio.h\"); });", .host },
        .{ "domain/a.zig", "const dir = @field(@import(\"std\").Io, \"Dir\");", .filesystem },
        .{ "application/a.zig", "const f = @field(hooks, \"runCloseBundle\");", .lifecycle },
        .{ "ports/a.zig", "fn get(x: anytype, comptime field: []const u8) void { _ = @field(x, field); }", null },
        .{ "domain/a.zig", "pub const T = struct { test { helper(); } }; fn helper() void { _ = d.cwd(); }", null },
        .{ "domain/a.zig", "pub const T = struct { test { _ = d.cwd(); } pub fn run() void { d.writeFile(); } };", .filesystem },
        .{ "domain/a.zig", "fn hidden() void { d.writeFile(); } test { hidden(); } pub fn run() void { @\"hidden\"(); }", .filesystem },
        .{ "composition.zig", "const a = @import(\"adapters/plugin/native.zig\");", null },
        .{ "mod.zig", "const a = @import(\"composition.zig\");", null },
        .{ "domain/linking/analyze.zig", "const t = @import(\"../analysis/purity.zig\");", null },
        .{ "domain/tree_shaking/a.zig", "const t = @import(\"../analysis/heritage_authority.zig\");", null },
    };
    for (probes) |probe| {
        const actual = try inspect(a, probe[0], probe[1], false);
        if (probe[2] != actual) {
            std.debug.print("Boundary self-test failed for {s}: expected {any}, found {any}\n", .{ probe[1], probe[2], actual });
            return error.MissedBoundary;
        }
    }
    return probes.len;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const self_tests = try verifyRules(a);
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
        if (layer(file) == .tests) continue;
        const source = try dir.readFileAllocOptions(init.io, entry.path, tmp, .unlimited, .@"1", 0);
        if (try inspect(tmp, file, source, true) != null) failed = true;
        count += 1;
    }
    if (failed or count == 0) return error.BundlerBoundaryViolation;
    std.debug.print("Bundler boundary audit passed ({d} Zig files, {d} self-tests)\n", .{ count, self_tests });
}
