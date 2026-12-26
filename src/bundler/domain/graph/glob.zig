//! `import.meta.glob(...)` 을 그 자리에서 객체 리터럴로 펼친다.
//!
//! 파싱 직후, 의미 분석 전에 AST 를 고친다. 뒤 단계에는 보통의 `import()` 와 import 선언만 보이므로
//! 매칭된 파일은 따로 다루지 않아도 그래프의 모듈이 되고, 청크로 나뉘고, 트리 셰이킹을 받는다.

const std = @import("std");
const fs = @import("../../ports/filesystem.zig");
const ast_mod = @import("../../../parser/ast.zig");
const ast_walk = @import("../../../parser/ast_walk.zig");
const Ast = ast_mod.Ast;
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Parser = @import("../../../parser/parser.zig").Parser;
const scan_results = @import("../../../parser/scan_results.zig");
const unescape = @import("../../../parser/import_specifier.zig").unescape;
const Span = @import("../../../lexer/token.zig").Span;
const isImportMetaGlob = @import("../dependency/import_scanner.zig").isImportMetaGlob;
const matchGlob = @import("../dependency/resolve_cache.zig").matchGlob;
const isIdentifierName = @import("../linking/identifier_name.zig").isIdentifierName;
const Module = @import("module.zig").Module;
const ModuleGraph = @import("graph.zig").ModuleGraph;

const Allocator = std.mem.Allocator;
const Error = Allocator.Error;

/// `parser` 가 방금 읽은 파일의 호출을 모두 펼친다. `arena` 는 모듈의 parse arena.
pub fn expandCalls(self: *ModuleGraph, io: std.Io, module: *Module, parser: *Parser, arena: Allocator) Error!void {
    const ast = &parser.ast;
    const root = ast.programIndex() orelse return;
    const program = ast.getNode(root);

    var calls: Calls = .{ .ast = ast, .arena = arena };
    try ast_walk.walkPreorderIterative(arena, ast, root, &calls, Calls.visit);
    if (calls.out_of_memory) return error.OutOfMemory;

    var expansion: Expansion = .{ .arena = arena, .parser = parser, .files = .{
        .filesystem = self.filesystem,
        .io = io,
        .arena = arena,
        .dir = module.sourceDir(),
        .root = if (self.project_root.len > 0) self.project_root else module.sourceDir(),
        .importer = module.diskPath(),
    } };
    for (calls.found.items) |call| {
        const problem = try expansion.expand(call) orelse continue;
        self.addDiag(.import_meta_glob_invalid, .@"error", module.path, ast.getNode(problem.node).span, .parse, problem.message, null);
    }
    module.glob_dirs = expansion.files.dirs.keys();
    try expansion.finish(program);
}

const Calls = struct {
    ast: *const Ast,
    arena: Allocator,
    found: std.ArrayList(NodeIndex) = .empty,
    out_of_memory: bool = false,

    fn visit(self: *Calls, index: NodeIndex, node: Node) ast_walk.WalkAction {
        if (!isImportMetaGlob(self.ast, node)) return .descend;
        self.found.append(self.arena, index) catch {
            self.out_of_memory = true;
            return .stop;
        };
        return .skip_children;
    }
};

const Problem = struct { node: NodeIndex, message: []const u8 };

const Options = struct {
    eager: bool = false,
    /// null 이면 네임스페이스 전체.
    import_name: ?[]const u8 = null,
    /// `?` 로 시작하거나 빈 문자열.
    query: []const u8 = "",
};

const Expansion = struct {
    arena: Allocator,
    parser: *Parser,
    files: Files,
    /// 지금 펼치는 호출의 자리. 만든 노드의 위치로 쓴다.
    span: Span = Span.EMPTY,
    declarations: std.ArrayList(NodeIndex) = .empty,
    static_records: std.ArrayList(scan_results.ScanImportRecord) = .empty,
    dynamic_records: std.ArrayList(scan_results.ScanImportRecord) = .empty,
    bindings: std.ArrayList(scan_results.ScanImportBinding) = .empty,
    local_prefix: []const u8 = "",

    /// 잘못 쓴 호출은 그대로 두고 이유를 돌려준다.
    fn expand(self: *Expansion, call: NodeIndex) Error!?Problem {
        const ast = &self.parser.ast;
        const node = ast.getNode(call);
        const arguments = ast.extra_data.items[ast.readExtra(node.data.extra, 1)..][0..ast.readExtra(node.data.extra, 2)];
        if (arguments.len == 0 or arguments.len > 2)
            return .{ .node = call, .message = "import.meta.glob() takes patterns and an optional options object" };

        self.span = node.span;
        var patterns: Patterns = .{};
        if (try self.readPatterns(self.unwrap(arguments[0]), &patterns)) |problem| return problem;
        var options: Options = .{};
        if (arguments.len == 2) if (try self.readOptions(self.unwrap(arguments[1]), &options)) |problem| return problem;

        var properties: std.ArrayList(NodeIndex) = .empty;
        for (try self.files.match(patterns)) |file| {
            const specifier = try std.mem.concat(self.arena, u8, &.{ file.specifier, options.query });
            const value = if (options.eager)
                try self.importNow(specifier, options.import_name)
            else
                try self.importLater(specifier, options.import_name);
            try properties.append(self.arena, try self.add(.object_property, .{
                .binary = .{ .left = try self.string(file.key), .right = value, .flags = 0 },
            }));
        }
        const list = try ast.addNodeList(properties.items);
        // The parent keeps its index of the call, so the object takes that slot.
        ast.nodes.items[@backingInt(call)] = .{ .tag = .object_expression, .span = node.span, .data = .{ .list = list } };
        return null;
    }

    /// 모든 호출을 펼친 뒤, 만든 import 를 파일에 넣는다.
    fn finish(self: *Expansion, program: Node) Error!void {
        const parser = self.parser;
        const ast = &parser.ast;
        const added: u32 = @intCast(self.static_records.items.len);
        var list = program.data.list;
        if (added > 0) {
            // 쓴 자리와 무관하게 파일의 다른 import 보다 먼저 평가한다. 지시문은 맨 앞에 있어야 한다.
            const statements = ast.extra_data.items[list.start..][0..list.len];
            var prologue: usize = 0;
            while (prologue < statements.len) : (prologue += 1) {
                const tag = ast.getNode(@fromBackingInt(statements[prologue])).tag;
                if (tag != .hashbang and tag != .directive) break;
            }
            var all: std.ArrayList(NodeIndex) = .empty;
            for (statements[0..prologue]) |raw| try all.append(self.arena, @fromBackingInt(raw));
            try all.appendSlice(self.arena, self.declarations.items);
            for (statements[prologue..]) |raw| try all.append(self.arena, @fromBackingInt(raw));
            list = try ast.addNodeList(all.items);

            for (parser.scan_import_bindings.items) |*binding| binding.import_record_index += added;
            for (parser.scan_export_bindings.items) |*binding| {
                if (binding.import_record_index) |*index| index.* += added;
            }
            try parser.scan_import_records.insertSlice(parser.allocator, 0, self.static_records.items);
            try parser.scan_import_bindings.appendSlice(parser.allocator, self.bindings.items);
            parser.scan_result.has_esm_syntax = true;
        }
        try parser.scan_import_records.appendSlice(parser.allocator, self.dynamic_records.items);
        // Every reader takes the last node for the root.
        _ = try ast.addNode(.{ .tag = .program, .span = program.span, .data = .{ .list = list } });
    }

    // ------------------------------------------------------------ 인자

    /// 괄호와 타입 표기(`as const` 등)를 벗긴다.
    fn unwrap(self: *const Expansion, raw: u32) NodeIndex {
        var index: NodeIndex = @fromBackingInt(raw);
        while (!index.isNone()) {
            const node = self.parser.ast.getNode(index);
            if (node.tag != .parenthesized_expression and !Node.Tag.isTransparentTypeWrapper(node.tag)) break;
            index = node.data.unary.operand;
        }
        return index;
    }

    fn literal(self: *const Expansion, index: NodeIndex) ?[]const u8 {
        if (index.isNone()) return null;
        const node = self.parser.ast.getNode(index);
        if (node.tag != .string_literal) return null;
        return unescape(self.arena, Ast.stripStringQuotes(self.parser.ast.getText(node.span)));
    }

    fn readPatterns(self: *Expansion, argument: NodeIndex, out: *Patterns) Error!?Problem {
        const ast = &self.parser.ast;
        const node = ast.getNode(argument);
        if (node.tag != .array_expression) return self.readPattern(argument, out);
        for (0..node.data.list.len) |i| {
            const element = self.unwrap(ast.extra_data.items[node.data.list.start + i]);
            if (try self.readPattern(if (element.isNone()) argument else element, out)) |problem| return problem;
        }
        return null;
    }

    fn readPattern(self: *Expansion, index: NodeIndex, out: *Patterns) Error!?Problem {
        const text = self.literal(index) orelse
            return .{ .node = index, .message = "import.meta.glob() patterns must be string literals" };
        const message = try self.files.addPattern(out, text) orelse return null;
        return .{ .node = index, .message = message };
    }

    fn readOptions(self: *Expansion, argument: NodeIndex, out: *Options) Error!?Problem {
        const ast = &self.parser.ast;
        const node = ast.getNode(argument);
        if (node.tag != .object_expression)
            return .{ .node = argument, .message = "import.meta.glob() options must be an object literal" };
        for (0..node.data.list.len) |i| {
            const index: NodeIndex = @fromBackingInt(ast.extra_data.items[node.data.list.start + i]);
            const name, const value = self.property(index) orelse
                return .{ .node = index, .message = "import.meta.glob() options must be written out" };
            if (std.mem.eql(u8, name, "eager")) {
                if (ast.getNode(value).tag != .boolean_literal) return .{ .node = value, .message = "import.meta.glob() option 'eager' must be true or false" };
                out.eager = std.mem.eql(u8, ast.getText(ast.getNode(value).span), "true");
            } else if (std.mem.eql(u8, name, "import")) {
                const text = self.literal(value) orelse return .{ .node = value, .message = "import.meta.glob() option 'import' must be a string literal" };
                out.import_name = if (std.mem.eql(u8, text, "*")) null else text;
            } else if (std.mem.eql(u8, name, "query")) {
                out.query = try self.readQuery(value) orelse
                    return .{ .node = value, .message = "import.meta.glob() option 'query' must be a string or an object of literals" };
            } else return .{ .node = index, .message = "import.meta.glob() only has the options 'eager', 'import' and 'query'" };
        }
        return null;
    }

    fn property(self: *const Expansion, index: NodeIndex) ?struct { []const u8, NodeIndex } {
        const ast = &self.parser.ast;
        const node = ast.getNode(index);
        if (node.tag != .object_property or node.data.binary.left.isNone()) return null;
        const key = ast.getNode(node.data.binary.left);
        const value = self.unwrap(@backingInt(node.data.binary.right));
        if (value.isNone()) return null;
        return switch (key.tag) {
            .string_literal => .{ self.literal(node.data.binary.left).?, value },
            .identifier_reference, .binding_identifier => .{ ast.getText(key.span), value },
            else => null,
        };
    }

    fn readQuery(self: *const Expansion, value: NodeIndex) Error!?[]const u8 {
        const ast = &self.parser.ast;
        if (self.literal(value)) |text| {
            if (text.len == 0 or text[0] == '?') return text;
            return try std.mem.concat(self.arena, u8, &.{ "?", text });
        }
        const node = ast.getNode(value);
        if (node.tag != .object_expression) return null;
        var query: std.ArrayList(u8) = .empty;
        for (0..node.data.list.len) |i| {
            const name, const part = self.property(@fromBackingInt(ast.extra_data.items[node.data.list.start + i])) orelse return null;
            const text = self.literal(part) orelse switch (ast.getNode(part).tag) {
                .numeric_literal, .boolean_literal => ast.getText(ast.getNode(part).span),
                else => return null,
            };
            try query.print(self.arena, "{c}{s}={s}", .{ @as(u8, if (i == 0) '?' else '&'), name, text });
        }
        return query.items;
    }

    // ------------------------------------------------------------ 노드

    /// `() => import("./a.js")`, 이름을 고르면 `.then((m) => m["name"])` 이 붙는다.
    fn importLater(self: *Expansion, specifier: []const u8, name: ?[]const u8) Error!NodeIndex {
        const import = try self.add(.import_expression, .{ .binary = .{ .left = try self.string(specifier), .right = .none, .flags = 0 } });
        try self.dynamic_records.append(self.arena, .{
            .specifier = specifier,
            .kind = .dynamic_import,
            .span = self.span,
            .call_node = import,
        });
        const wanted = name orelse return self.arrow(&.{}, import);
        const parameter = try self.leaf(.binding_identifier, "m");
        const picked = try self.member(.computed_member_expression, try self.leaf(.identifier_reference, "m"), try self.string(wanted));
        const callback = try self.arrow(&.{parameter}, picked);
        const then = try self.member(.static_member_expression, import, try self.leaf(.identifier_reference, "then"));
        const ast = &self.parser.ast;
        const arguments = try ast.addNodeList(&.{callback});
        return self.arrow(&.{}, try self.add(.call_expression, .{
            .extra = try ast.addExtras(&.{ @backingInt(then), arguments.start, arguments.len, 0 }),
        }));
    }

    /// import 선언을 만들고 그 지역 이름을 읽는 식을 돌려준다.
    fn importNow(self: *Expansion, specifier: []const u8, name: ?[]const u8) Error!NodeIndex {
        const ast = &self.parser.ast;
        const local = try self.localName();
        const binding: struct { scan_results.ImportBindingKind, NodeIndex, NodeIndex } = if (name) |wanted| blk: {
            if (std.mem.eql(u8, wanted, "default")) {
                const node = try self.leaf(.import_default_specifier, local);
                break :blk .{ .default, node, node };
            }
            const imported = if (isIdentifierName(wanted)) try self.leaf(.identifier_reference, wanted) else try self.string(wanted);
            const node = try self.leaf(.identifier_reference, local);
            break :blk .{ .named, try self.add(.import_specifier, .{ .binary = .{ .left = imported, .right = node, .flags = 0 } }), node };
        } else blk: {
            const node = try self.leaf(.import_namespace_specifier, local);
            break :blk .{ .namespace, node, node };
        };
        const kind, const specifier_node, const local_node = binding;

        const source = try self.string(specifier);
        const specifiers = try ast.addNodeList(&.{specifier_node});
        const declaration = try ast.addNode(.{
            .tag = .import_declaration,
            // No text of its own: a range would claim the code it covers.
            .span = Span.EMPTY,
            .data = .{ .extra = try ast.addExtras(&.{ specifiers.start, specifiers.len, @backingInt(source), 0, 0, 0 }) },
        });
        try self.declarations.append(self.arena, declaration);
        try self.bindings.append(self.arena, .{
            .kind = kind,
            .local_name = local,
            .imported_name = name orelse "*",
            .local_span = ast.getNode(local_node).span,
            .local_symbol_node_index = @backingInt(local_node),
            .local_declaration_node_index = @backingInt(declaration),
            .import_record_index = @intCast(self.static_records.items.len),
        });
        try self.static_records.append(self.arena, .{
            .specifier = specifier,
            .kind = .static_import,
            .span = ast.getNode(source).span,
            .source_node = source,
        });
        return self.leaf(.identifier_reference, local);
    }

    /// 소스 어디에도 없는 이름.
    fn localName(self: *Expansion) Error![]const u8 {
        if (self.local_prefix.len == 0) {
            self.local_prefix = "__glob";
            while (std.mem.indexOf(u8, self.parser.ast.source, self.local_prefix) != null)
                self.local_prefix = try std.mem.concat(self.arena, u8, &.{ "_", self.local_prefix });
        }
        return std.fmt.allocPrint(self.arena, "{s}{d}", .{ self.local_prefix, self.static_records.items.len });
    }

    fn add(self: *Expansion, tag: Node.Tag, data: Node.Data) Error!NodeIndex {
        return self.parser.ast.addNode(.{ .tag = tag, .span = self.span, .data = data });
    }

    fn leaf(self: *Expansion, tag: Node.Tag, text: []const u8) Error!NodeIndex {
        // Later passes tell two imports of one file apart by where their text is.
        const span = try self.parser.ast.addUniqueString(text);
        return self.parser.ast.addNode(.{ .tag = tag, .span = span, .data = .{ .string_ref = span } });
    }

    fn string(self: *Expansion, value: []const u8) Error!NodeIndex {
        return self.leaf(.string_literal, try std.json.Stringify.valueAlloc(self.arena, value, .{}));
    }

    fn member(self: *Expansion, tag: Node.Tag, object: NodeIndex, name: NodeIndex) Error!NodeIndex {
        return self.add(tag, .{ .extra = try self.parser.ast.addExtras(&.{ @backingInt(object), @backingInt(name), 0 }) });
    }

    fn arrow(self: *Expansion, parameters: []const NodeIndex, body: NodeIndex) Error!NodeIndex {
        const ast = &self.parser.ast;
        const list = try ast.addFormalParameters(try ast.addNodeList(parameters), self.span);
        return self.add(.arrow_function_expression, .{ .extra = try ast.addExtras(&.{ @backingInt(list), @backingInt(body), 0 }) });
    }
};

// ---------------------------------------------------------------- 파일 찾기

const Pattern = struct {
    /// 패턴 문자가 나오기 전까지의 폴더.
    base: []const u8,
    /// `base` 아래의 경로와 맞춰 볼 나머지.
    rest: []const u8,

    /// 이 깊이의 폴더 안에 맞는 파일이 있을 수 있는지.
    fn reaches(self: Pattern, depth: usize) bool {
        return std.mem.indexOf(u8, self.rest, "**") != null or depth < std.mem.countScalar(u8, self.rest, '/');
    }

    fn namesHidden(self: Pattern) bool {
        return self.rest[0] == '.' or std.mem.indexOf(u8, self.rest, "/.") != null;
    }
};

const Patterns = struct {
    wanted: std.ArrayList(Pattern) = .empty,
    unwanted: std.ArrayList(Pattern) = .empty,
    /// 모든 패턴이 `./` 나 `../` 로 시작하면 키도 상대 경로다.
    all_relative: bool = true,
};

const File = struct {
    key: []const u8,
    /// import 하는 파일에서 본 경로.
    specifier: []const u8,
};

const Files = struct {
    filesystem: fs.FileSystem,
    io: std.Io,
    arena: Allocator,
    dir: []const u8,
    root: []const u8,
    importer: []const u8,
    /// 목록을 읽은 폴더. 파일이 새로 생기면 결과가 달라진다.
    dirs: std.StringArrayHashMapUnmanaged(void) = .empty,

    /// 쓸 수 없는 패턴이면 이유를 돌려준다.
    fn addPattern(self: *const Files, out: *Patterns, text: []const u8) Error!?[]const u8 {
        const negated = text.len > 0 and text[0] == '!';
        const glob = if (negated) text[1..] else text;
        if (std.mem.indexOfAny(u8, glob, "[]()\\") != null)
            return "import.meta.glob() patterns only support *, **, ? and {a,b}";
        const anywhere = std.mem.startsWith(u8, glob, "**");
        const relative = std.mem.startsWith(u8, glob, "./") or std.mem.startsWith(u8, glob, "../");
        const rooted = std.mem.startsWith(u8, glob, "/");
        if (!anywhere and !relative and !rooted)
            return "import.meta.glob() patterns must start with './', '../' or '/'";

        var base: []const u8 = if (relative) self.dir else if (negated and anywhere) "/" else self.root;
        var rest = if (rooted) glob[1..] else glob;
        while (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
            if (std.mem.indexOfAny(u8, rest[0..slash], "*?{") != null) break;
            base = try std.fs.path.resolve(self.arena, &.{ base, rest[0..slash] });
            rest = rest[slash + 1 ..];
        }
        if (rest.len == 0) return "import.meta.glob() patterns must name files";
        try (if (negated) &out.unwanted else &out.wanted).append(self.arena, .{ .base = base, .rest = rest });
        if (!negated and !relative) out.all_relative = false;
        return null;
    }

    fn match(self: *Files, patterns: Patterns) Error![]File {
        var paths: std.StringArrayHashMapUnmanaged(void) = .empty;
        var links: std.StringHashMapUnmanaged(void) = .empty;
        for (patterns.wanted.items) |pattern| try self.search(pattern, pattern.base, 0, patterns.unwanted.items, &paths, &links);
        std.mem.sortUnstable([]const u8, paths.keys(), {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        const files = try self.arena.alloc(File, paths.count());
        for (files, paths.keys()) |*file, path| {
            const below = try self.relativePath(self.dir, path);
            file.specifier = if (std.mem.startsWith(u8, below, "../")) below else try std.mem.concat(self.arena, u8, &.{ "./", below });
            file.key = if (patterns.all_relative) file.specifier else try std.mem.concat(self.arena, u8, &.{ "/", try self.relativePath(self.root, path) });
        }
        return files;
    }

    fn search(
        self: *Files,
        pattern: Pattern,
        dir: []const u8,
        depth: usize,
        unwanted: []const Pattern,
        paths: *std.StringArrayHashMapUnmanaged(void),
        links: *std.StringHashMapUnmanaged(void),
    ) Error!void {
        try self.dirs.put(self.arena, dir, {});
        const entries = self.filesystem.listDir(self.io, self.arena, dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        next: for (entries) |entry| {
            if (entry.name[0] == '.' and !pattern.namesHidden()) continue;
            const path = try std.fs.path.join(self.arena, &.{ dir, entry.name });
            var kind = entry.kind;
            if (kind == .symlink) {
                const target = self.filesystem.statFile(self.io, path) catch continue;
                kind = if (target.is_dir) .directory else .file;
                // 자기 위를 가리키는 링크로 끝없이 내려가지 않게, 링크로 가는 폴더는 한 번만 읽는다.
                if (kind == .directory) {
                    const real = self.filesystem.realpath(self.io, self.arena, path) catch continue;
                    if ((try links.getOrPut(self.arena, real)).found_existing) continue;
                }
            }
            switch (kind) {
                .directory => if (pattern.reaches(depth) and !std.mem.eql(u8, entry.name, "node_modules"))
                    try self.search(pattern, path, depth + 1, unwanted, paths, links),
                .file => {
                    if (!try self.matches(pattern, path) or std.mem.eql(u8, path, self.importer)) continue;
                    for (unwanted) |other| if (try self.matches(other, path)) continue :next;
                    try paths.put(self.arena, path, {});
                },
                else => {},
            }
        }
    }

    fn matches(self: *const Files, pattern: Pattern, path: []const u8) Error!bool {
        const below = try self.relativePath(pattern.base, path);
        return !std.mem.startsWith(u8, below, "../") and matchGlob(pattern.rest, below);
    }

    fn relativePath(self: *const Files, from: []const u8, to: []const u8) Error![]const u8 {
        const path = try std.fs.path.relative(self.arena, "", null, from, to);
        if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
        return path;
    }
};

const test_helpers = @import("../../tests/test_helpers.zig");

test "import.meta.glob patterns select files and their keys" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{
        "src/main.ts",              "src/pages/PageB.tsx",  "src/pages/PageA.tsx",        "src/pages/Other.css", "src/pages/deep/PageC.tsx",
        "src/pages/PageA.test.tsx", "src/pages/.PageD.tsx", "src/node_modules/PageE.tsx", "lib/PageF.tsx",
    }) |path| try test_helpers.writeFile(tmp.dir, path, "");
    const root = try test_helpers.absPath(&tmp, ".");
    defer std.testing.allocator.free(root);

    const cases = [_]struct { patterns: []const []const u8, keys: []const u8, specifiers: ?[]const u8 = null }{
        .{ .patterns = &.{"./pages/Page*.tsx"}, .keys = "./pages/PageA.test.tsx ./pages/PageA.tsx ./pages/PageB.tsx" },
        .{ .patterns = &.{ "./pages/*.tsx", "!./pages/*.test.tsx" }, .keys = "./pages/PageA.tsx ./pages/PageB.tsx" },
        .{ .patterns = &.{ "./**/*.tsx", "!**/*.test.tsx" }, .keys = "./pages/PageA.tsx ./pages/PageB.tsx ./pages/deep/PageC.tsx" },
        .{ .patterns = &.{ "./pages/{Other,PageB}.*", "./pages/PageB.tsx" }, .keys = "./pages/Other.css ./pages/PageB.tsx" },
        .{ .patterns = &.{"./pages/.*.tsx"}, .keys = "./pages/.PageD.tsx" },
        .{ .patterns = &.{"./*"}, .keys = "" },
        .{ .patterns = &.{"../lib/*"}, .keys = "../lib/PageF.tsx" },
        .{ .patterns = &.{"/src/pages/PageB.tsx"}, .keys = "/src/pages/PageB.tsx", .specifiers = "./pages/PageB.tsx" },
        .{ .patterns = &.{"./missing/*"}, .keys = "" },
    };
    for (cases) |case| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const dir = try std.fs.path.join(arena, &.{ root, "src" });
        var files: Files = .{
            .filesystem = test_helpers.filesystem,
            .io = std.testing.io,
            .arena = arena,
            .dir = dir,
            .root = root,
            .importer = try std.fs.path.join(arena, &.{ dir, "main.ts" }),
        };
        var patterns: Patterns = .{};
        for (case.patterns) |text| try std.testing.expectEqual(null, try files.addPattern(&patterns, text));
        var keys: std.ArrayList([]const u8) = .empty;
        var specifiers: std.ArrayList([]const u8) = .empty;
        for (try files.match(patterns)) |found| {
            try keys.append(arena, found.key);
            try specifiers.append(arena, found.specifier);
        }
        try std.testing.expectEqualStrings(case.keys, try std.mem.join(arena, " ", keys.items));
        try std.testing.expectEqualStrings(case.specifiers orelse case.keys, try std.mem.join(arena, " ", specifiers.items));
        // A folder is watched even when nothing in it matches yet.
        try std.testing.expect(files.dirs.count() > 0);
    }
}
