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

const Rule = enum { unclassified, host, cache, filesystem, application, lifecycle, incremental, watching, reporting, analysis, domain, dynamic_import, adapter, composition, tests };
const Layer = enum { domain, port, application, adapter, composition, facade, tests, host, compiler };
const bundler_root = "src/bundler/";
const source_roots = [_][]const u8{ "src", "packages/core/src", "packages/wasm/src" };

fn testPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, "_test.zig") or std.mem.indexOf(u8, path, "_test/") != null;
}

const File = struct {
    path: []const u8,
    name: []const u8,
    owner: Layer,

    fn classify(path: []const u8) ?File {
        // The app owns this policy, but it follows the same host isolation
        // rules as the bundler. The loader can only depend on the pure policy.
        if (among(path, &.{ "src/app/env/policy.zig", "src/app/html.zig" }))
            return .{ .path = path, .name = path, .owner = .domain };
        if (eq(path, "src/app/env/load.zig")) return .{ .path = path, .name = path, .owner = .application };
        if (starts(path, bundler_root)) {
            const name = path[bundler_root.len..];
            return .{ .path = path, .name = name, .owner = layer(name) orelse return null };
        }
        const owner: Layer = if (testPath(path))
            .tests
        else if (starts(path, "packages/") or starts(path, "src/cli/") or starts(path, "src/app/") or starts(path, "src/server/") or eq(path, "src/main.zig"))
            .host
        else
            .compiler;
        return .{ .path = path, .name = path, .owner = owner };
    }

    fn external(self: File) bool {
        return self.owner == .host or self.owner == .compiler;
    }

    // Compiler passes reached by a bundle must use the graph's diagnostic
    // sink too. Standalone host setup stays outside the passes.
    fn pass(self: File) bool {
        if (self.owner != .compiler) return false;
        return eq(self.path, "src/transpile.zig") or starts(self.path, "src/transformer/") or
            starts(self.path, "src/parser/") or starts(self.path, "src/lexer/") or
            starts(self.path, "src/semantic/") or starts(self.path, "src/codegen/");
    }

    fn isolated(self: File) bool {
        return self.core() or self.pass();
    }

    fn core(self: File) bool {
        return self.owner == .domain or self.owner == .application or self.owner == .port;
    }
};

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

fn checkImport(source: File, target: []const u8) ?Rule {
    const file = source.name;
    if (eq(file, "src/app/env/load.zig"))
        return if (eq(target, "src/app/env/policy.zig")) null else .host;
    // Escaping a file name for an address is as pure as finding the address.
    if (eq(file, "src/app/html.zig"))
        return if (among(target, &.{ "src/app/env/policy.zig", "src/util/url_path.zig" })) null else .host;
    if (eq(file, "src/app/env/policy.zig"))
        return if (eq(target, "src/parser/scan_results.zig")) null else .host;
    // Resolve from a common repository root. A trip through ../bundler must not
    // turn a forbidden internal dependency into an unrelated compiler import.
    if (!starts(target, bundler_root)) {
        if (source.isolated() and among(target, &.{ "src/env_flag.zig", "src/debug_log.zig" })) return .host;
        if (source.external()) {
            // Do not route a production dependency through an unaudited helper.
            if (testPath(target)) return .tests;
            for (source_roots) |root| {
                if (starts(target, root) and target.len > root.len and target[root.len] == '/') return null;
            }
            return .host;
        }
        if (!starts(target, "src/")) return .host;
        const sibling = target["src/".len..];
        const component = std.mem.sliceTo(sibling, '/');
        if (among(component, &.{ "server", "app", "cli", "napi", "wasm", "tests", "fixtures", "test262", "main.zig", "napi_entry.zig", "server.zig", "root.zig", "test_arena.zig", "test_fixtures.zig" }) or
            testPath(sibling)) return .host;
        return null;
    }
    const name = target[bundler_root.len..];
    const from = source.owner;
    const to = layer(name) orelse return .unclassified;
    if (to == .tests) return .tests;
    if (source.external()) {
        // The compiler shares syntax and semantic types with the domain.
        // Runtime hosts enter through the public API or implement a port.
        if (to == .facade or to == .port) return null;
        if (from == .compiler and to == .domain) return null;
        return switch (to) {
            .application => .application,
            .composition => .composition,
            .adapter => .adapter,
            else => .domain,
        };
    }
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

fn checkMember(source: File, name: []const u8) ?Rule {
    const file = source.name;
    if (!eq(file, "application/lifecycle.zig") and among(name, &.{ "runBuildStart", "runBuildEnd", "runCloseBundle" })) return .lifecycle;
    if (source.isolated() and among(name, &.{ "log", "getCpuCount", "env_flag", "debug", "debug_log", "initFromEnv", "captureEnviron", "initDiagnostics" })) return .host;
    if (source.external()) {
        // A facade re-export or a type alias must not give a host a second
        // owner for retained graphs, compiled modules, or rename snapshots.
        if (among(name, &.{
            "PersistentModuleStore", "CompiledOutputCache",         "ChunkEmitCache",           "PreservedRenames",
            "initWithResolveCache",  "initResolveCacheFromOptions", "initWithGraph",            "module_store",
            "compiled_cache",        "chunk_emit_cache",            "module_code_cache",        "preserve_topology",
            "reuse_renames",         "preserved_renames",           "rename_snapshot",          "rename_snapshot_invalidated",
            "persistent_graph",      "persistent_store",            "persistent_resolve_cache", "skip_bundle_output",
        })) return .incremental;
        if (source.owner == .host and eq(name, "ModuleGraph")) return .incremental;
        if (source.owner == .host and eq(name, "ResolveCache")) return .incremental;
        // What a consumer has, and so what it needs next, is decided by bundler.watch.
        if (source.owner == .host and among(name, &.{ "deliver", "settle", "undelivered", "full_reload", "last_paths" })) return .watching;
        // Waiting for files in one more place would be one more course of a watched build.
        if (source.owner == .host and eq(name, "waitForChanges") and
            !among(file, &.{ "src/server/file_watcher.zig", "src/server/tracked_file_set.zig", "src/server/change_feed.zig", "src/server/dev_watch.zig" })) return .watching;
        // Hosts choose a form of bundler.report. Only the bindings that hand
        // diagnostics over as objects may read them one by one.
        if (source.owner == .host and (among(name, &.{ "bundlerErrorCode", "docsUrl" }) or
            (eq(name, "getDiagnostics") and !among(file, &.{ "packages/core/src/napi/result.zig", "packages/core/src/napi/watch.zig" })))) return .reporting;
        if (!source.pass()) return null;
    }
    if (!diskAccess(file) and among(name, &.{ "posix", "process", "getenv" })) return .host;
    if (!diskAccess(file) and among(name, &.{
        "Dir",                  "File",                      "cwd",            "readFileAlloc",      "readFileAllocOptions", "writeFile",         "writeFileAbsolute", "createFileAtomic",  "openFile",            "openFileAbsolute",
        "createFile",           "createFileAbsolute",        "openDir",        "openDirAbsolute",    "createDir",            "createDirAbsolute", "createDirPath",     "createDirPathOpen", "createDirPathStatus", "deleteDir",
        "deleteDirAbsolute",    "deleteTree",                "deleteFile",     "deleteFileAbsolute", "copyFile",             "copyFileAbsolute",  "updateFile",        "accessAbsolute",    "realPathFile",        "realPathFileAlloc",
        "realPathFileAbsolute", "realPathFileAbsoluteAlloc", "renameAbsolute", "renamePreserve",     "readLink",             "readLinkAbsolute",  "hardLink",          "symLink",           "symLinkAbsolute",     "symLinkAtomic",
        "RealFS",               "VirtualFS",
    })) return .filesystem;
    if (eq(name, "tree_shaker") and !eq(file, "mod.zig")) return .analysis;
    return null;
}

fn importTarget(a: Allocator, file: File, raw: []u8) !?[]const u8 {
    if (!std.mem.endsWith(u8, raw, ".zig")) return null;
    std.mem.replaceScalar(u8, raw, '\\', '/');
    if (std.fs.path.isAbsolutePosix(raw) or std.fs.path.isAbsoluteWindows(raw)) return null;
    return try std.fs.path.resolvePosix(a, &.{ std.fs.path.dirnamePosix(file.path) orelse ".", raw });
}

fn violation(a: Allocator, tree: *const Ast, file: File, pos: u32) !?Rule {
    if (tree.tokenTag(pos) == .keyword_extern and (!file.external() or file.pass()) and !diskAccess(file.name)) {
        // An extern struct or union specifies layout, not a foreign symbol.
        switch (tree.tokenTag(pos + 1)) {
            .keyword_struct, .keyword_union => {},
            else => return .host,
        }
    }
    if (tree.tokenTag(pos) == .builtin) {
        const builtin = tree.tokenSlice(pos);
        if ((!file.external() or file.pass()) and !diskAccess(file.name)) {
            if (among(builtin, &.{ "@cImport", "@extern" })) return .host;
            if (eq(builtin, "@embedFile")) return .filesystem;
        }
        if (!eq(builtin, "@import")) return null;
        if (tree.tokenTag(pos + 2) != .string_literal or tree.tokenTag(pos + 3) != .r_paren) return .dynamic_import;
        const raw = try std.zig.string_literal.parseAlloc(a, tree.tokenSlice(pos + 2));
        if (among(raw, &.{ "std", "builtin" })) return null;
        if (file.external() and among(raw, &.{ "build_options", "napi_c", "zntc_lib" })) return null;
        const target = try importTarget(a, file, raw) orelse return .host;
        return checkImport(file, target);
    }
    // A second JSON string writer once forgot the control characters.
    if (file.owner == .host and tree.tokenTag(pos) == .string_literal and eq(tree.tokenSlice(pos), "\"\\\\\\\"\"")) return .reporting;
    if (tree.tokenTag(pos) != .identifier or pos == 0 or tree.tokenTag(pos - 1) != .period) return null;
    const name = try identifier(a, tree, pos);
    // The plugin bridge borrows the build's resolver for this.resolve().
    // It may name the type, but must never construct its own cache.
    if (eq(file.path, "packages/core/src/napi/plugin_bridge.zig")) {
        if (eq(name, "ResolveCache") and pos >= 5 and tree.tokenTag(pos - 5) == .keyword_const and
            eq(tree.tokenSlice(pos - 4), "ResolveCache") and tree.tokenTag(pos - 3) == .equal and
            tree.tokenTag(pos + 1) == .semicolon) return null;
        if (pos >= 2 and tree.tokenTag(pos - 2) == .identifier and eq(try identifier(a, tree, pos - 2), "ResolveCache") and
            eq(name, "init")) return .incremental;
    }
    // Keep assertions and safety checks. Taking the debug namespace by
    // alias would also expose print(), so only allow these specific members.
    if (file.isolated() and eq(name, "debug")) {
        // Optimization mode enum literals have no receiver.
        if (pos >= 2 and (tree.tokenTag(pos - 2) == .equal_equal or tree.tokenTag(pos - 2) == .bang_equal)) return null;
        if (tree.tokenTag(pos + 1) == .period and tree.tokenTag(pos + 2) == .identifier and
            among(try identifier(a, tree, pos + 2), &.{ "assert", "panic", "runtime_safety" })) return null;
        // BundleOptions.debug is a list of category names, not std.debug.
        if (file.owner == .application and pos >= 4 and eq(tree.tokenSlice(pos - 4), "self") and
            tree.tokenTag(pos - 3) == .period and eq(tree.tokenSlice(pos - 2), "options") and
            tree.tokenTag(pos + 1) == .r_paren) return null;
    }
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

// Follow file-local constants in static @field names and TsConfig aliases.
// Generic field iteration over e.g. visitor tables has no fixed member name.
const Constants = struct {
    const Binding = struct { start: u32, end: u32, container: ?Ast.Node.Index, init: Ast.Node.Index };
    const Value = union(enum) { unknown, string: []const u8, container: Ast.Node.Index, config_module, ts_config };
    a: Allocator,
    tree: *const Ast,
    file: File,
    indexed: bool = false,
    bindings: std.StringHashMapUnmanaged(std.ArrayList(Binding)) = .empty,

    fn index(self: *Constants) !void {
        const tree = self.tree;
        for (tree.nodes.items(.tag), 0..) |_, idx| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(idx));
            var buffer: [2]Ast.Node.Index = undefined;
            const container = tree.fullContainerDecl(&buffer, node);
            const members = if (container) |c| c.ast.members else tree.blockStatements(&buffer, node) orelse continue;
            for (members) |member| {
                const decl = tree.fullVarDecl(member) orelse continue;
                if (tree.tokenTag(decl.ast.mut_token) != .keyword_const) continue;
                const init = decl.ast.init_node.unwrap() orelse continue;
                const name = try identifier(self.a, tree, decl.ast.mut_token + 1);
                const slot = try self.bindings.getOrPut(self.a, name);
                if (!slot.found_existing) slot.value_ptr.* = .empty;
                // Container declarations may be used before their definition.
                try slot.value_ptr.append(self.a, .{
                    .start = if (container != null) tree.firstToken(node) else tree.lastToken(member) + 1,
                    .end = tree.lastToken(node),
                    .container = if (container != null) node else null,
                    .init = init,
                });
            }
        }
        self.indexed = true;
    }

    fn lookup(self: *Constants, pos: u32) !?Ast.Node.Index {
        if (!self.indexed) try self.index();
        const candidates = self.bindings.get(try identifier(self.a, self.tree, pos)) orelse return null;
        var best: ?Binding = null;
        for (candidates.items) |binding| {
            if (pos < binding.start or pos > binding.end) continue;
            if (best == null or binding.start > best.?.start) best = binding;
        }
        return if (best) |binding| binding.init else null;
    }

    fn resolveMember(self: *Constants, lhs: Ast.Node.Index, name: []const u8, remaining: *usize) std.zig.string_literal.ParseError!Value {
        const owner = try self.resolve(lhs, remaining);
        if (owner == .config_module and eq(name, "TsConfig")) return .ts_config;
        if (owner != .container) return .unknown;
        if (!self.indexed) try self.index();
        const candidates = self.bindings.get(name) orelse return .unknown;
        for (candidates.items) |binding| {
            if (binding.container == owner.container) return self.resolve(binding.init, remaining);
        }
        return .unknown;
    }

    fn resolve(self: *Constants, node: Ast.Node.Index, remaining: *usize) std.zig.string_literal.ParseError!Value {
        // Bound both cyclic aliases and repeated expansion via ++.
        if (remaining.* == 0) return .unknown;
        remaining.* -= 1;
        const tree = self.tree;
        const pos = tree.nodeMainToken(node);
        switch (tree.nodeTag(node)) {
            .identifier => return self.resolve(try self.lookup(pos) orelse return .unknown, remaining),
            .string_literal => return .{ .string = try std.zig.string_literal.parseAlloc(self.a, tree.tokenSlice(pos)) },
            .grouped_expression => return self.resolve(tree.nodeData(node).node_and_token[0], remaining),
            .@"comptime" => return self.resolve(tree.nodeData(node).node, remaining),
            .array_cat => {
                const left, const right = tree.nodeData(node).node_and_node;
                const prefix = try self.resolve(left, remaining);
                if (prefix != .string) return .unknown;
                const suffix = try self.resolve(right, remaining);
                if (suffix != .string) return .unknown;
                return .{ .string = try std.mem.concat(self.a, u8, &.{ prefix.string, suffix.string }) };
            },
            .field_access => {
                const lhs, const token = tree.nodeData(node).node_and_token;
                return self.resolveMember(lhs, try identifier(self.a, tree, token), remaining);
            },
            .builtin_call_two, .builtin_call_two_comma => {
                var buffer: [2]Ast.Node.Index = undefined;
                const args = tree.builtinCallParams(&buffer, node).?;
                if (eq(tree.tokenSlice(pos), "@import") and args.len == 1 and tree.nodeTag(args[0]) == .string_literal) {
                    const raw = try std.zig.string_literal.parseAlloc(self.a, tree.tokenSlice(tree.nodeMainToken(args[0])));
                    const target = try importTarget(self.a, self.file, raw) orelse return .unknown;
                    if (eq(target, "src/config.zig")) return .config_module;
                }
                if (eq(tree.tokenSlice(pos), "@field") and args.len == 2) {
                    const name = try self.resolve(args[1], remaining);
                    if (name == .string) return self.resolveMember(args[0], name.string, remaining);
                }
                if (eq(tree.tokenSlice(pos), "@as") and args.len == 2) return self.resolve(args[1], remaining);
            },
            else => {
                var buffer: [2]Ast.Node.Index = undefined;
                if (tree.fullContainerDecl(&buffer, node) != null) return .{ .container = node };
            },
        }
        return .unknown;
    }

    fn value(self: *Constants, node: Ast.Node.Index) !Value {
        var remaining: usize = 128;
        return self.resolve(node, &remaining);
    }

    // TsConfig.PathEntry and parseFromString are pure. A blanket ban on
    // .load would also reject legitimate atomic and module-cache reads.
    fn configRead(self: *Constants, lhs: Ast.Node.Index, name: []const u8) !bool {
        if (!self.file.isolated() or !among(name, &.{
            "load", "loadFromPath", "loadForBuild", "findTsconfigUpward", "findTsconfigTracking", "autodiscoverFromEntry",
        })) return false;
        return try self.value(lhs) == .ts_config;
    }
};

fn inspect(a: Allocator, path: []const u8, source: [:0]const u8, report: bool) !?Rule {
    const file = File.classify(path) orelse {
        if (report) std.debug.print("{s} violates unclassified boundary\n", .{path});
        return .unclassified;
    };
    if (file.owner == .tests) return null;
    const tree = try Ast.parse(a, source, .{});
    if (tree.errors.len != 0) {
        std.debug.print("Cannot parse {s}\n", .{path});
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
    var constants: Constants = .{ .a = a, .tree = &tree, .file = file };
    var fields: std.AutoHashMapUnmanaged(u32, Rule) = .empty;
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
        } else if (tag == .field_access and file.isolated()) {
            const lhs, const pos = tree.nodeData(node).node_and_token;
            if (try constants.configRead(lhs, try identifier(a, &tree, pos))) try fields.put(a, pos, .filesystem);
        } else if (tag == .builtin_call_two or tag == .builtin_call_two_comma) {
            const pos = tree.nodeMainToken(node);
            if (!eq(tree.tokenSlice(pos), "@field")) continue;
            var buffer: [2]Ast.Node.Index = undefined;
            const args = tree.builtinCallParams(&buffer, node).?;
            if (args.len != 2) continue;
            const member = try constants.value(args[1]);
            if (member != .string) continue;
            if (checkMember(file, member.string)) |rule| {
                try fields.put(a, pos, rule);
            } else if (try constants.configRead(args[0], member.string)) {
                try fields.put(a, pos, .filesystem);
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
            const rule_at_pos: ?Rule = if (fields.get(pos)) |rule| rule else try violation(a, &tree, file, pos);
            if (rule_at_pos) |rule| {
                if (!report) return rule;
                const line = std.mem.count(u8, source[0..tree.tokenStart(pos)], "\n") + 1;
                std.debug.print("{s}:{d} violates {s} boundary\n", .{ path, line, @tagName(rule) });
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
        .{ "domain/a.zig", "pub extern \"c\" fn getenv(name: [*:0]const u8) ?[*:0]u8;", .host },
        .{ "application/a.zig", "extern fn hidden() void;", .host },
        .{ "ports/a.zig", "extern var environ: [*:null]?[*:0]u8;", .host },
        .{ "domain/a.zig", "const T = extern struct { tag: u32, value: extern union { x: u32, y: f32 } };", null },
        .{ "domain/a.zig", "extern \"c\" fn getenv(name: [*:0]const u8) ?[*:0]u8; test { _ = getenv; }", null },
        .{ "adapters/filesystem/filesystem.zig", "extern \"zntc_fs\" fn readFile(ptr: u32, len: u32) u64;", null },
        .{ "domain/a.zig", "pub const read = @import(\"../../config.zig\").TsConfig.loadForBuild;", .filesystem },
        .{ "ports/a.zig", "const cfg = @import(\"../../util/../config.zig\"); const T = cfg.TsConfig; const f = T.load;", .filesystem },
        .{ "application/a.zig", "const T = @field(@import(\"../../config.zig\"), \"TsConfig\"); const method = \"loadFromPath\"; const read = @field(T, method);", .filesystem },
        .{ "domain/a.zig", "const T = @import(\"../../config.zig\").TsConfig; fn read() void { _ = (T).findTsconfigTracking; }", .filesystem },
        .{ "domain/a.zig", "const T = @import(\"../../config.zig\").TsConfig; const Path = T.PathEntry; const parse = T.parseFromString; test { _ = T.load; }", null },
        .{ "domain/a.zig", "fn read(cache: anytype) void { _ = cache.load(); _ = cache.loadForBuild(); }", null },
        .{ "src/cli/a.zig", "const read = @import(\"../config.zig\").TsConfig.loadForBuild;", null },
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
        .{ "domain/a.zig", "const read = profile.initFromEnv;", .host },
        .{ "application/a.zig", "const setup = host.initDiagnostics;", .host },
        .{ "ports/runtime.zig", "const setup = @field(host, \"captureEnviron\");", .host },
        .{ "domain/a.zig", "const t = @import(\"std\").Thread; const cpu = t.getCpuCount;", .host },
        .{ "application/a.zig", "const cpu = @field(std.Thread, (\"getCpu\" ++ \"Count\"));", .host },
        .{ "domain/a.zig", "const name = \"getCpuCount\"; pub const cpu = @field(@import(\"std\").Thread, name);", .host },
        .{ "domain/a.zig", "const cpu = @field(std.Thread, name); const name: []const u8 = \"get\" ++ part; const part = \"CpuCount\";", .host },
        .{ "application/a.zig", "fn f() void { const name = \"getCpuCount\"; _ = @field(std.Thread, @as([]const u8, @\"name\")); }", .host },
        .{ "ports/a.zig", "const P = struct { const f = @field(dir, method); const method = \"writeFile\"; };", .filesystem },
        .{ "domain/a.zig", "const Names = struct { const cpu = \"getCpuCount\"; }; pub const count = @field(std.Thread, Names.cpu);", .host },
        .{ "domain/a.zig", "const X = struct { const name = \"getCpuCount\"; }; const Y = struct { const name = \"safe\"; }; const f = @field(x, Y.name);", null },
        .{ "domain/a.zig", "const Lib = struct { const T = @import(\"../../config.zig\").TsConfig; }; const f = Lib.T.autodiscoverFromEntry;", .filesystem },
        .{ "application/a.zig", "const T = @import(\"../../config.zig\").TsConfig; const f = T.findTsconfigUpward;", .filesystem },
        .{ "domain/a.zig", "fn f() void { const name = \"safe\"; _ = @field(x, name); } test { const name = \"getCpuCount\"; _ = @field(std.Thread, name); }", null },
        .{ "domain/a.zig", "test { const name = \"safe\"; _ = @field(x, name); } fn f() void { const name = \"getCpuCount\"; _ = @field(std.Thread, name); }", .host },
        .{ "src/cli/watch.zig", "const method = \"initWithGraph\"; const ctor = @field(B, method);", .incremental },
        .{ "ports/a.zig", "const env = @import(\"../../util/../env_flag.zig\");", .host },
        .{ "domain/a.zig", "const flags = lib.@\"env_\\x66lag\";", .host },
        .{ "domain/a.zig", "const warn = std.log.warn;", .host },
        .{ "domain/a.zig", "const d = @import(\"../../debug_log.zig\");", .host },
        .{ "application/a.zig", "const d = lib.debug_log;", .host },
        .{ "application/a.zig", "const logger = @field(@import(\"std\"), \"l\\x6fg\",);", .host },
        .{ "application/a.zig", "const print = std.debug.print;", .host },
        .{ "domain/a.zig", "const d = std.debug; const write = d.print;", .host },
        .{ "domain/a.zig", "fn f() void { std.debug.assert(true); } test { std.debug.print(\"ok\", .{}); }", null },
        .{ "adapters/runtime.zig", "const flags = @import(\"../../env_flag.zig\"); const cpu = std.Thread.getCpuCount; const warn = std.log.warn;", null },
        .{ "src/main.zig", "const Store = @import(\"zntc_lib\").bundler.module_store.PersistentModuleStore;", .incremental },
        .{ "src/cli/bundle.zig", "fn f() void { if (session.full_reload) reload(); }", .watching },
        .{ "packages/core/src/napi/watch.zig", "fn f() void { session.settle(&result, true); }", .watching },
        .{ "packages/core/src/napi/watch.zig", "fn f() void { while (true) handle(watcher.waitForChanges(200)); }", .watching },
        .{ "src/server/change_feed.zig", "fn f() void { handle(tracked.waitForChanges(200)); }", null },
        .{ "src/bundler/application/watch.zig", "fn f() void { session.settle(&result, true); }", null },
        .{ "src/main.zig", "fn f() void { for (result.getDiagnostics()) |d| print(d.message); }", .reporting },
        .{ "src/server/dev_server.zig", "const code = lib.rich_diagnostic.bundlerErrorCode(d.code);", .reporting },
        .{ "src/server/events.zig", "fn f() void { w.writeAll(\"\\\\\\\"\"); }", .reporting },
        .{ "packages/core/src/napi/result.zig", "fn f() void { for (result.getDiagnostics()) |d| add(d); }", null },
        .{ "src/bundler/application/report.zig", "fn f() void { w.writeAll(code.docsUrl()); }", null },
        .{ "src/cli/watch.zig", "fn f() void { opts.preserve_topology = true; }", .incremental },
        .{ "src/cli/watch.zig", "const Store = @import(\"../bundler/domain/graph/module_store.zig\");", .domain },
        .{ "src/server/dev_server.zig", "const ctor = B.@\"initWith\\x47raph\";", .incremental },
        .{ "src/server/watch.zig", "const ctor = @field(B, \"initWith\" ++ \"ResolveCache\");", .incremental },
        .{ "src/server/watch.zig", "fn f() void { hooks.runBuildStart(); }", .lifecycle },
        .{ "src/server/watch.zig", "const src = @import(\"../bundler/domain/../application/incremental.zig\");", .application },
        .{ "packages/core/src/napi/watch.zig", "const cache = b.CompiledOutputCache.init(a);", .incremental },
        .{ "packages/core/src/napi/new.zig", "fn f() void { result.rename_snapshot = null; }", .incremental },
        .{ "packages/core/src/napi/new.zig", "const raw = @import(\"../../../../src/bundler/composition.zig\");", .composition },
        .{ "packages/wasm/src/wasm_bundler_entry.zig", "const raw = @import(\"../../../src/bundler/adapters/cache/module_cache.zig\");", .adapter },
        .{ "src/app/html.zig", "const p = @import(\"env/policy.zig\");", null },
        .{ "src/app/html.zig", "const p = @import(\"../util/url_path.zig\");", null },
        .{ "src/app/html.zig", "const p = @import(\"../util/mod.zig\");", .host },
        .{ "src/app/html.zig", "const p = @import(\"env/load.zig\");", .host },
        .{ "src/app/html.zig", "const cwd = std.Io.Dir.cwd;", .filesystem },
        .{ "src/app/env/load.zig", "const p = @import(\"../../bundler/mod.zig\");", .host },
        .{ "src/app/env/load.zig", "const p = @import(\"policy.zig\");", null },
        .{ "src/app/env/load.zig", "const p = @import(\"../env.zig\");", .host },
        .{ "src/app/env/load.zig", "const cwd = std.Io.Dir.cwd;", .filesystem },
        .{ "src/app/env/load.zig", "const shell = std.process.Environ;", .host },
        .{ "src/app/env/policy.zig", "const p = @import(\"load.zig\");", .host },
        .{ "src/app/env/policy.zig", "const cwd = std.Io.Dir.cwd;", .filesystem },
        .{ "src/app/env/policy.zig", "const shell = std.process.Environ;", .host },
        .{ "src/app/env/policy.zig", "const host = @import(\"../env.zig\");", .host },
        .{ "src/app/env/policy.zig", "const entry = @import(\"../../parser/scan_results.zig\").DefineEntry;", null },
        .{ "src/app/env.zig", "const cwd = std.Io.Dir.cwd;", null },
        .{ "src/app/mod.zig", "const disk = @import(\"../bundler/adapters/output/disk.zig\");", .adapter },
        .{ "src/app/mod.zig", "const disk = @import(\"../bundler/mod.zig\").DiskOutput;", null },
        .{ "src/app/build.zig", "const disk = @import(\"../bundler/adapters/output/disk.zig\");", .adapter },
        .{ "src/transformer/pass.zig", "const log = @import(\"../debug_log.zig\");", .host },
        .{ "src/parser/ast.zig", "const print = std.debug.print;", .host },
        .{ "src/codegen/pass.zig", "const flags = lib.env_flag;", .host },
        .{ "src/semantic/pass.zig", "const warn = std.log.warn;", .host },
        .{ "src/transpile.zig", "fn f() void { std.debug.assert(true); }", null },
        .{ "src/transpile.zig", "const r = std.Io.Dir.cwd;", .filesystem },
        .{ "src/transformer/pass.zig", "const path = @import(\"../config.zig\").TsConfig.loadFromPath;", .filesystem },
        .{ "src/transformer/pass.zig", "const env = @field(std.posix, \"getenv\");", .host },
        .{ "src/semantic/pass.zig", "const command = std.process.run;", .host },
        .{ "src/parser/ast.zig", "pub extern \"c\" fn getenv([*:0]const u8) ?[*:0]u8;", .host },
        .{ "src/codegen/pass.zig", "const input = @embedFile(\"data.txt\");", .filesystem },
        .{ "src/lexer/pass.zig", "const ffi = @cImport({});", .host },
        .{ "src/main.zig", "const command = std.process.run;", null },
        .{ "application/a.zig", "const t = runtime.traceForBuild(self.options.debug);", null },
        .{ "application/a.zig", "const t = runtime.traceForBuild(std.debug);", .host },
        .{ "src/transformer/pass.zig", "const x = @import(\"../bundler/domain/types.zig\");", null },
        .{ "src/transformer/pass.zig", "const ctor = b.initResolveCacheFromOptions;", .incremental },
        .{ "packages/core/src/napi/plugin_bridge.zig", "const ResolveCache = bundler_mod.ResolveCache; fn f(rc: *ResolveCache) void { _ = rc; }", null },
        .{ "packages/core/src/napi/plugin_bridge.zig", "const ResolveCache = b.ResolveCache; const rc = ResolveCache.init(a, .{});", .incremental },
        .{ "src/main.zig", "const bypass = @import(\"cli/watch_test.zig\");", .tests },
        .{ "src/main.zig", "const bypass = @import(\"../tools/watch.zig\");", .host },
        .{ "src/cli/watch.zig", "fn f() void { session.persistent_store.deinit(); }", .incremental },
        .{ "packages/core/src/napi/watch.zig", "const B = @import(\"zntc_lib\").bundler.IncrementalBundler; const worker = B.init;", null },
        .{ "src/main.zig", "test { _ = b.PersistentModuleStore; } const cwd = std.Io.Dir.cwd;", null },
    };
    for (probes) |probe| {
        const path = if (starts(probe[0], "src/") or starts(probe[0], "packages/")) probe[0] else try std.mem.concat(a, u8, &.{ bundler_root, probe[0] });
        const actual = try inspect(a, path, probe[1], false);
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
    var failed = false;
    var bundler: usize = 0;
    var hosts: usize = 0;
    var compiler: usize = 0;
    for (source_roots) |root| {
        var dir = try std.Io.Dir.cwd().openDir(init.io, root, .{ .iterate = true });
        defer dir.close(init.io);
        var walker = try dir.walk(a);
        defer walker.deinit();
        var count: usize = 0;
        while (try walker.next(init.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const tmp = scratch.allocator();
            const path = try std.mem.concat(tmp, u8, &.{ root, "/", entry.path });
            std.mem.replaceScalar(u8, path, '\\', '/');
            if (File.classify(path)) |file| switch (file.owner) {
                .tests => continue,
                .host => hosts += 1,
                .compiler => compiler += 1,
                else => if (starts(path, bundler_root)) {
                    bundler += 1;
                } else {
                    compiler += 1;
                },
            };
            const source = try dir.readFileAllocOptions(init.io, entry.path, tmp, .unlimited, .@"1", 0);
            if (try inspect(tmp, path, source, true) != null) failed = true;
            count += 1;
        }
        if (count == 0) return error.EmptySourceRoot;
    }
    if (failed or bundler == 0 or hosts == 0) return error.BundlerBoundaryViolation;
    std.debug.print("Bundler boundary audit passed ({d} bundler, {d} host, {d} compiler Zig files, {d} self-tests)\n", .{ bundler, hosts, compiler, self_tests });
}
