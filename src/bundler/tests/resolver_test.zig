const std = @import("std");
const resolver_mod = @import("../domain/dependency/resolver.zig");
const Resolver = resolver_mod.Resolver;
const DirEntryCache = resolver_mod.DirEntryCache;
const AliasEntry = resolver_mod.AliasEntry;
const ModuleType = @import("../domain/types.zig").ModuleType;
const isRelativeOrAbsolute = resolver_mod.isRelativeOrAbsolute;
const splitBareSpecifier = resolver_mod.splitBareSpecifier;

// ============================================================
// Tests
// ============================================================

test "isRelativeOrAbsolute" {
    try std.testing.expect(isRelativeOrAbsolute("./foo"));
    try std.testing.expect(isRelativeOrAbsolute("../foo"));
    try std.testing.expect(isRelativeOrAbsolute("/abs/path"));
    try std.testing.expect(!isRelativeOrAbsolute("react"));
    try std.testing.expect(!isRelativeOrAbsolute("@mui/material"));
    try std.testing.expect(!isRelativeOrAbsolute(""));
    // (#4603) relative 판정은 `Resolver.isRelativePath` 와 **같은 술어**여야 한다 —
    // 어긋나면 그 사이 지정자가 ts_paths 도 못 타고 source_dir 결합도 못 받아 bare 패키지로 오인된다.
    try std.testing.expect(isRelativeOrAbsolute(".\\foo"));
    try std.testing.expect(isRelativeOrAbsolute("..\\foo"));
    try std.testing.expect(!isRelativeOrAbsolute("..foo"));
    try std.testing.expect(!isRelativeOrAbsolute("...foo"));
}

/// 테스트용 헬퍼: tmpDir에 파일 생성 (부모 디렉토리 자동 생성)
fn createFile(dir: std.Io.Dir, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        dir.createDirPath(std.testing.io, parent) catch {};
    }
    const file = try dir.createFile(std.testing.io, path, .{});
    file.close(std.testing.io);
}

/// 테스트용 헬퍼: 경로 끝 부분 비교 (구분자 독립 — Windows `\` + Unix `/` 모두 처리).
fn pathEndsWith(path: []const u8, expected_suffix: []const u8) bool {
    if (path.len < expected_suffix.len) return false;
    const tail = path[path.len - expected_suffix.len ..];
    for (tail, expected_suffix) |a, b| {
        const na = if (a == '\\') @as(u8, '/') else a;
        const nb = if (b == '\\') @as(u8, '/') else b;
        if (na != nb) return false;
    }
    return true;
}

const writeFile = @import("test_helpers.zig").writeFile;

test "resolve: exact file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "foo.ts");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "./foo.ts");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "foo.ts"));
    try std.testing.expectEqual(ModuleType.ts, result.module_type);
}

test "resolve: extension search (.ts)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "bar.ts");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "./bar");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "bar.ts"));
}

test "resolve: simple nested dot-relative path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "nested/util.ts");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "./nested/util");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "nested/util.ts"));
}

test "resolve: normalized dot-relative path still supports parent segment" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "bar.ts");
    try createFile(tmp.dir, "nested/entry.ts");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "./nested/../bar");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "bar.ts"));
}

test "resolve: extension search (.tsx before .js)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "comp.tsx");
    try createFile(tmp.dir, "comp.js");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "./comp");
    defer std.testing.allocator.free(result.path);

    // .ts → .tsx → .js 순서이므로 .tsx가 먼저
    try std.testing.expect(pathEndsWith(result.path, "comp.tsx"));
}

test "resolve: TS extension mapping (.js → .ts)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "util.ts");
    // util.js는 없음. import './util.js' → ./util.ts로 해석

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "./util.js");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "util.ts"));
}

test "resolve: TS extension mapping (.jsx → .tsx)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "App.tsx");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "./App.jsx");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "App.tsx"));
}

test "resolve: directory index (./dir → ./dir/index.ts)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "components/index.ts");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "./components");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "components/index.ts"));
}

test "resolve: current directory dot specifier resolves index" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "feature/index.js");
    try createFile(tmp.dir, "feature/component.js");

    const feature_path = try tmp.dir.realPathFileAlloc(std.testing.io, "feature", std.testing.allocator);
    defer std.testing.allocator.free(feature_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, feature_path, ".");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "feature/index.js"));
}

test "resolve: directory index (.tsx)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "pages/index.tsx");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "./pages");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "pages/index.tsx"));
}

test "resolve: parent directory (../)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "shared.ts");
    try createFile(tmp.dir, "sub/entry.ts");

    const sub_path = try tmp.dir.realPathFileAlloc(std.testing.io, "sub", std.testing.allocator);
    defer std.testing.allocator.free(sub_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, sub_path, "../shared");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "shared.ts"));
}

test "resolve: module not found" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = resolver.resolve(std.testing.io, dir_path, "./nonexistent");
    try std.testing.expectError(error.ModuleNotFound, result);
}

test "resolve: bare specifier with main field" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "node_modules/my-lib/package.json", "{\"main\":\"./lib/index.js\"}");
    try createFile(tmp.dir, "node_modules/my-lib/lib/index.js");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "my-lib");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "my-lib/lib/index.js"));
}

test "resolve: a field of package.json may name a folder" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const Case = struct { package: []const u8, json: []const u8, files: []const []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .package = "plain", .json = "{\"main\":\"lib\"}", .files = &.{"lib/index.js"}, .expected = "plain/lib/index.js" },
        .{ .package = "dot", .json = "{\"main\":\"./lib\"}", .files = &.{"lib/index.json"}, .expected = "dot/lib/index.json" },
        .{ .package = "slash", .json = "{\"main\":\"lib/\"}", .files = &.{"lib/index.js"}, .expected = "slash/lib/index.js" },
        .{ .package = "own", .json = "{\"main\":\".\"}", .files = &.{"index.js"}, .expected = "own/index.js" },
        // A file with that name comes first, also with an extension.
        .{ .package = "file", .json = "{\"main\":\"lib\"}", .files = &.{ "lib.js", "lib/index.js" }, .expected = "file/lib.js" },
        // Without an index in the folder it is the one of the package.
        .{ .package = "empty", .json = "{\"main\":\"lib\"}", .files = &.{ "lib/other.js", "index.js" }, .expected = "empty/index.js" },
        .{ .package = "module", .json = "{\"module\":\"es\",\"main\":\"lib\"}", .files = &.{ "es/index.js", "lib/index.js" }, .expected = "module/es/index.js" },
    };
    for (cases) |case| {
        const dir = try std.fs.path.join(std.testing.allocator, &.{ "node_modules", case.package });
        defer std.testing.allocator.free(dir);
        const json = try std.fs.path.join(std.testing.allocator, &.{ dir, "package.json" });
        defer std.testing.allocator.free(json);
        try writeFile(tmp.dir, json, case.json);
        for (case.files) |name| {
            const path = try std.fs.path.join(std.testing.allocator, &.{ dir, name });
            defer std.testing.allocator.free(path);
            try createFile(tmp.dir, path);
        }
    }
    // The folder is no package of its own.
    try writeFile(tmp.dir, "node_modules/plain/lib/package.json", "{\"main\":\"other.js\"}");
    try createFile(tmp.dir, "node_modules/plain/lib/other.js");

    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var cache = DirEntryCache.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    defer cache.deinit();
    for ([_]?*DirEntryCache{ null, &cache }) |dir_cache| {
        for ([_][]const []const u8{ &.{}, &.{ "browser", "module", "main" } }) |fields| {
            var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
            resolver.dir_cache = dir_cache;
            resolver.main_fields = fields;
            for (cases) |case| {
                const result = try resolver.resolve(std.testing.io, root, case.package);
                defer std.testing.allocator.free(result.path);
                try std.testing.expect(pathEndsWith(result.path, case.expected));
                try std.testing.expectEqual(std.mem.eql(u8, case.package, "module"), result.is_module_field);
            }
        }
    }
}

test "resolve: a linked package may name its own folder" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "store/pkg/package.json", "{\"main\":\".\"}");
    try createFile(tmp.dir, "store/pkg/index.js");
    try tmp.dir.createDirPath(std.testing.io, "node_modules");
    try tmp.dir.symLink(std.testing.io, "../store/pkg", "node_modules/pkg", .{ .is_directory = true });

    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var cache = DirEntryCache.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    defer cache.deinit();
    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    resolver.dir_cache = &cache;
    const result = try resolver.resolve(std.testing.io, root, "pkg");
    defer std.testing.allocator.free(result.path);
    try std.testing.expect(pathEndsWith(result.path, "pkg/index.js"));
}

test "resolve: bare specifier with module field" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "node_modules/esm-pkg/package.json", "{\"module\":\"./esm/index.js\",\"main\":\"./cjs/index.js\"}");
    try createFile(tmp.dir, "node_modules/esm-pkg/esm/index.js");
    try createFile(tmp.dir, "node_modules/esm-pkg/cjs/index.js");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "esm-pkg");
    defer std.testing.allocator.free(result.path);

    // module 필드가 main보다 우선
    try std.testing.expect(pathEndsWith(result.path, "esm-pkg/esm/index.js"));
}

test "resolve: module wins over a main that only chooses between two files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    try writeFile(tmp.dir, "node_modules/probe/package.json",
        \\{"main":"./main.cjs","module":"./esm.js"}
    );
    try createFile(tmp.dir, "node_modules/probe/esm.js");
    try writeFile(tmp.dir, "node_modules/probe/main.cjs",
        \\module.exports=process.env.NODE_ENV==="production"?require("./prod.cjs"):require("./dev.cjs");
    );
    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, root, "probe");
    defer std.testing.allocator.free(result.path);
    try std.testing.expect(pathEndsWith(result.path, "probe/esm.js"));
    try std.testing.expect(result.is_module_field);
}

test "resolve: bare specifier with exports field" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "node_modules/exp-pkg/package.json", "{\"exports\":{\"import\":\"./esm.js\",\"require\":\"./cjs.js\"}}");
    try createFile(tmp.dir, "node_modules/exp-pkg/esm.js");
    try createFile(tmp.dir, "node_modules/exp-pkg/cjs.js");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "exp-pkg");
    defer std.testing.allocator.free(result.path);

    // 기본 conditions에 "import"가 포함되어 esm.js 선택
    try std.testing.expect(pathEndsWith(result.path, "exp-pkg/esm.js"));
}

test "resolve: bare specifier with index fallback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "node_modules/simple/package.json", "{\"name\":\"simple\"}");
    try createFile(tmp.dir, "node_modules/simple/index.js");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "simple");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "simple/index.js"));
}

test "resolve: trailing slash bare specifier uses package root" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "node_modules/buffer/package.json", "{\"main\":\"index.js\"}");
    try createFile(tmp.dir, "node_modules/buffer/index.js");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "buffer/");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "buffer/index.js"));
    try std.testing.expectEqual(ModuleType.js, result.module_type);
}

test "resolve: trailing slash bare specifier walks up to workspace root node_modules" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "node_modules/buffer/package.json", "{\"main\":\"index.js\"}");
    try createFile(tmp.dir, "node_modules/buffer/index.js");
    try createFile(tmp.dir, "packages/app/src/entry.ts");

    const source_path = try tmp.dir.realPathFileAlloc(std.testing.io, "packages/app/src", std.testing.allocator);
    defer std.testing.allocator.free(source_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, source_path, "buffer/");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "buffer/index.js"));
    try std.testing.expectEqual(ModuleType.js, result.module_type);
}

test "resolve: preserve_symlinks + resolve_symlink_siblings — pnpm 에서 link path identity 유지 + realpath sibling fallback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(std.testing.io, "node_modules", .default_dir);
    try writeFile(tmp.dir, "node_modules/react/package.json", "{\"main\":\"index.js\"}");
    try createFile(tmp.dir, "node_modules/react/index.js");

    try writeFile(tmp.dir, ".pnpm/ui@1_react@18/node_modules/ui/package.json", "{\"main\":\"dist/index.js\"}");
    try createFile(tmp.dir, ".pnpm/ui@1_react@18/node_modules/ui/dist/index.js");
    try writeFile(tmp.dir, ".pnpm/ui@1_react@18/node_modules/react/package.json", "{\"main\":\"index.js\"}");
    try createFile(tmp.dir, ".pnpm/ui@1_react@18/node_modules/react/index.js");
    try writeFile(tmp.dir, ".pnpm/ui@1_react@18/node_modules/code-push/package.json", "{\"main\":\"script/acquisition-sdk.js\"}");
    try createFile(tmp.dir, ".pnpm/ui@1_react@18/node_modules/code-push/script/acquisition-sdk.js");

    tmp.dir.symLink(std.testing.io, "../.pnpm/ui@1_react@18/node_modules/ui", "node_modules/ui", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };

    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var realpath_resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const real_ui = try realpath_resolver.resolve(std.testing.io, root, "ui");
    defer std.testing.allocator.free(real_ui.path);
    try std.testing.expect(std.mem.indexOf(u8, real_ui.path, ".pnpm") != null);

    const real_ui_dir = std.fs.path.dirname(real_ui.path).?;
    const peer_react = try realpath_resolver.resolve(std.testing.io, real_ui_dir, "react");
    defer std.testing.allocator.free(peer_react.path);
    try std.testing.expect(std.mem.indexOf(u8, peer_react.path, ".pnpm/ui@1_react@18/node_modules/react") != null);

    var logical_resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    logical_resolver.preserve_symlinks = true;
    logical_resolver.resolve_symlink_siblings = true;
    const logical_ui = try logical_resolver.resolve(std.testing.io, root, "ui");
    defer std.testing.allocator.free(logical_ui.path);
    defer if (logical_ui.resolve_dir) |dir| std.testing.allocator.free(dir);
    // preserve_symlinks=true → identity 는 link path. `.pnpm` 미포함, `node_modules/ui` 로 끝남.
    try std.testing.expect(std.mem.indexOf(u8, logical_ui.path, ".pnpm") == null);
    try std.testing.expect(pathEndsWith(logical_ui.path, "node_modules/ui/dist/index.js"));
    try std.testing.expect(logical_ui.resolve_dir == null);

    const logical_ui_dir = std.fs.path.dirname(logical_ui.path).?;
    // peer dependency dedupe: lookup root 는 link path → walk up 으로 root node_modules/react 도달.
    const root_react = try logical_resolver.resolve(std.testing.io, logical_ui_dir, "react");
    defer std.testing.allocator.free(root_react.path);
    try std.testing.expect(pathEndsWith(root_react.path, "node_modules/react/index.js"));
    try std.testing.expect(std.mem.indexOf(u8, root_react.path, ".pnpm/ui@1_react@18/node_modules/react") == null);

    // package-private dependency: logical 경로엔 없고 realpath sibling 에만 존재 →
    // resolve_symlink_siblings fallback 으로 `.pnpm/.../node_modules/code-push` 발견.
    const package_owned_dep = try logical_resolver.resolve(std.testing.io, logical_ui_dir, "code-push");
    defer std.testing.allocator.free(package_owned_dep.path);
    defer if (package_owned_dep.resolve_dir) |dir| std.testing.allocator.free(dir);
    try std.testing.expect(std.mem.indexOf(u8, package_owned_dep.path, ".pnpm/ui@1_react@18/node_modules/code-push") != null);

    const package_owned_subpath = try logical_resolver.resolve(std.testing.io, logical_ui_dir, "code-push/script/acquisition-sdk");
    defer std.testing.allocator.free(package_owned_subpath.path);
    defer if (package_owned_subpath.resolve_dir) |dir| std.testing.allocator.free(dir);
    try std.testing.expect(std.mem.indexOf(u8, package_owned_subpath.path, ".pnpm/ui@1_react@18/node_modules/code-push/script/acquisition-sdk.js") != null);
}

test "resolve: preserve_symlinks + resolve_symlink_siblings — 표준 pnpm package symlink identity canonicalize" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "apps/app/node_modules");
    try tmp.dir.createDirPath(std.testing.io, "node_modules/.pnpm/@webview-bridge+react-native@1/node_modules/@webview-bridge/react-native/src");
    try writeFile(tmp.dir, "node_modules/.pnpm/react-native-webview@13/node_modules/react-native-webview/package.json", "{\"main\":\"index.js\"}");
    try createFile(tmp.dir, "node_modules/.pnpm/react-native-webview@13/node_modules/react-native-webview/src/RNCWebViewNativeComponent.ts");

    tmp.dir.symLink(
        std.testing.io,
        "../../../node_modules/.pnpm/react-native-webview@13/node_modules/react-native-webview",
        "apps/app/node_modules/react-native-webview",
        .{ .is_directory = true },
    ) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };

    tmp.dir.symLink(
        std.testing.io,
        "../../react-native-webview@13/node_modules/react-native-webview",
        "node_modules/.pnpm/@webview-bridge+react-native@1/node_modules/react-native-webview",
        .{ .is_directory = true },
    ) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };

    const app_root = try tmp.dir.realPathFileAlloc(std.testing.io, "apps/app", std.testing.allocator);
    defer std.testing.allocator.free(app_root);
    const bridge_src = try tmp.dir.realPathFileAlloc(std.testing.io, "node_modules/.pnpm/@webview-bridge+react-native@1/node_modules/@webview-bridge/react-native/src", std.testing.allocator);
    defer std.testing.allocator.free(bridge_src);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    resolver.preserve_symlinks = true;
    resolver.resolve_symlink_siblings = true;

    const from_app = try resolver.resolve(std.testing.io, app_root, "react-native-webview/src/RNCWebViewNativeComponent");
    defer std.testing.allocator.free(from_app.path);
    defer if (from_app.resolve_dir) |dir| std.testing.allocator.free(dir);
    const from_bridge = try resolver.resolve(std.testing.io, bridge_src, "react-native-webview/src/RNCWebViewNativeComponent");
    defer std.testing.allocator.free(from_bridge.path);
    defer if (from_bridge.resolve_dir) |dir| std.testing.allocator.free(dir);

    try std.testing.expectEqualStrings(from_app.path, from_bridge.path);
    try std.testing.expect(std.mem.indexOf(u8, from_app.path, "node_modules/.pnpm/react-native-webview@13/node_modules/react-native-webview/src/RNCWebViewNativeComponent.ts") != null);
    try std.testing.expect(std.mem.indexOf(u8, from_app.path, "apps/app/node_modules/react-native-webview") == null);
    try std.testing.expect(std.mem.indexOf(u8, from_app.path, "@webview-bridge+react-native@1/node_modules/react-native-webview") == null);
}

test "resolve: preserve_symlinks sibling fallback beats global node_paths version" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "apps/app/node_modules/@scope");
    try writeFile(tmp.dir, "node_modules/.pnpm/pkg@1/node_modules/@scope/pkg/package.json", "{\"main\":\"dist/index.js\"}");
    try createFile(tmp.dir, "node_modules/.pnpm/pkg@1/node_modules/@scope/pkg/dist/index.js");
    try writeFile(tmp.dir, "node_modules/.pnpm/pkg@1/node_modules/dep/package.json", "{\"main\":\"index.js\"}");
    try createFile(tmp.dir, "node_modules/.pnpm/pkg@1/node_modules/dep/index.js");
    try writeFile(tmp.dir, "node_modules/.pnpm/node_modules/dep/package.json", "{\"main\":\"index.js\"}");
    try createFile(tmp.dir, "node_modules/.pnpm/node_modules/dep/index.js");

    tmp.dir.symLink(
        std.testing.io,
        "../../../../node_modules/.pnpm/pkg@1/node_modules/@scope/pkg",
        "apps/app/node_modules/@scope/pkg",
        .{ .is_directory = true },
    ) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };

    const app_root = try tmp.dir.realPathFileAlloc(std.testing.io, "apps/app", std.testing.allocator);
    defer std.testing.allocator.free(app_root);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const pnpm_global = try std.fs.path.resolve(std.testing.allocator, &.{ root, "node_modules/.pnpm/node_modules" });
    defer std.testing.allocator.free(pnpm_global);
    const node_paths = [_][]const u8{pnpm_global};

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    resolver.preserve_symlinks = true;
    resolver.resolve_symlink_siblings = true;
    resolver.node_paths = &node_paths;

    const pkg = try resolver.resolve(std.testing.io, app_root, "@scope/pkg");
    defer std.testing.allocator.free(pkg.path);
    defer if (pkg.resolve_dir) |dir| std.testing.allocator.free(dir);
    try std.testing.expect(std.mem.indexOf(u8, pkg.path, "node_modules/.pnpm/pkg@1/node_modules/@scope/pkg/dist/index.js") != null);
    try std.testing.expect(std.mem.indexOf(u8, pkg.path, "apps/app/node_modules/@scope/pkg/dist/index.js") == null);

    const pkg_dir = std.fs.path.dirname(pkg.path).?;
    const dep = try resolver.resolve(std.testing.io, pkg_dir, "dep");
    defer std.testing.allocator.free(dep.path);
    defer if (dep.resolve_dir) |dir| std.testing.allocator.free(dir);
    try std.testing.expect(std.mem.indexOf(u8, dep.path, ".pnpm/pkg@1/node_modules/dep/index.js") != null);
    try std.testing.expect(std.mem.indexOf(u8, dep.path, ".pnpm/node_modules/dep/index.js") == null);
}

test "resolve: global node_paths symlink records real resolve_dir before hoisted dependency" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "apps/app");
    try tmp.dir.createDirPath(std.testing.io, "node_modules/.pnpm/node_modules");
    try writeFile(tmp.dir, "node_modules/.pnpm/pkg@1/node_modules/pkg/package.json", "{\"main\":\"index.js\"}");
    try writeFile(tmp.dir, "node_modules/.pnpm/pkg@1/node_modules/pkg/index.js", "exports.value = require('dep').value;");
    try writeFile(tmp.dir, "node_modules/.pnpm/pkg@1/node_modules/dep/package.json", "{\"main\":\"index.js\"}");
    try writeFile(tmp.dir, "node_modules/.pnpm/pkg@1/node_modules/dep/index.js", "exports.value = 'local';");
    try writeFile(tmp.dir, "node_modules/.pnpm/node_modules/dep/package.json", "{\"main\":\"index.js\"}");
    try writeFile(tmp.dir, "node_modules/.pnpm/node_modules/dep/index.js", "exports.value = 'global';");

    tmp.dir.symLink(
        std.testing.io,
        "../pkg@1/node_modules/pkg",
        "node_modules/.pnpm/node_modules/pkg",
        .{ .is_directory = true },
    ) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };

    const app_root = try tmp.dir.realPathFileAlloc(std.testing.io, "apps/app", std.testing.allocator);
    defer std.testing.allocator.free(app_root);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const pnpm_global = try std.fs.path.resolve(std.testing.allocator, &.{ root, "node_modules/.pnpm/node_modules" });
    defer std.testing.allocator.free(pnpm_global);
    const node_paths = [_][]const u8{pnpm_global};

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    resolver.preserve_symlinks = true;
    resolver.resolve_symlink_siblings = true;
    resolver.node_paths = &node_paths;

    const pkg = try resolver.resolve(std.testing.io, app_root, "pkg");
    defer std.testing.allocator.free(pkg.path);
    defer if (pkg.resolve_dir) |dir| std.testing.allocator.free(dir);

    try std.testing.expect(std.mem.indexOf(u8, pkg.path, "node_modules/.pnpm/pkg@1/node_modules/pkg/index.js") != null);
    try std.testing.expect(std.mem.indexOf(u8, pkg.path, "node_modules/.pnpm/node_modules/pkg/index.js") == null);
    try std.testing.expect(pkg.resolve_dir == null);

    const dep_source_dir = pkg.resolve_dir orelse std.fs.path.dirname(pkg.path).?;
    const dep = try resolver.resolve(std.testing.io, dep_source_dir, "dep");
    defer std.testing.allocator.free(dep.path);
    defer if (dep.resolve_dir) |dir| std.testing.allocator.free(dir);

    try std.testing.expect(std.mem.indexOf(u8, dep.path, "node_modules/.pnpm/pkg@1/node_modules/dep/index.js") != null);
    try std.testing.expect(std.mem.indexOf(u8, dep.path, "node_modules/.pnpm/node_modules/dep/index.js") == null);
}

test "resolve: bare specifier walk up directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // node_modules는 루트에, 소스 파일은 src/deep/ 에
    try writeFile(tmp.dir, "node_modules/top-pkg/package.json", "{\"main\":\"./index.js\"}");
    try createFile(tmp.dir, "node_modules/top-pkg/index.js");
    try createFile(tmp.dir, "src/deep/entry.ts");

    const deep_path = try tmp.dir.realPathFileAlloc(std.testing.io, "src/deep", std.testing.allocator);
    defer std.testing.allocator.free(deep_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, deep_path, "top-pkg");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "top-pkg/index.js"));
}

test "resolve: bare specifier not found" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = resolver.resolve(std.testing.io, dir_path, "nonexistent-pkg");
    try std.testing.expectError(error.ModuleNotFound, result);
}

test "splitBareSpecifier" {
    const s1 = splitBareSpecifier("react");
    try std.testing.expectEqualStrings("react", s1.pkg_name);
    try std.testing.expectEqualStrings(".", s1.subpath);

    const s2 = splitBareSpecifier("react/jsx-runtime");
    try std.testing.expectEqualStrings("react", s2.pkg_name);
    try std.testing.expectEqualStrings("/jsx-runtime", s2.subpath);

    const s2_trailing = splitBareSpecifier("buffer/");
    try std.testing.expectEqualStrings("buffer", s2_trailing.pkg_name);
    try std.testing.expectEqualStrings(".", s2_trailing.subpath);

    const s3 = splitBareSpecifier("@mui/material");
    try std.testing.expectEqualStrings("@mui/material", s3.pkg_name);
    try std.testing.expectEqualStrings(".", s3.subpath);

    const s4 = splitBareSpecifier("@mui/material/Button");
    try std.testing.expectEqualStrings("@mui/material", s4.pkg_name);
    try std.testing.expectEqualStrings("/Button", s4.subpath);

    const s4_trailing = splitBareSpecifier("@mui/material/");
    try std.testing.expectEqualStrings("@mui/material", s4_trailing.pkg_name);
    try std.testing.expectEqualStrings(".", s4_trailing.subpath);
}

test "resolve: json module type" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "data.json");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "./data.json");
    defer std.testing.allocator.free(result.path);

    try std.testing.expectEqual(ModuleType.json, result.module_type);
}

test "resolve: css module type" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "style.css");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "./style.css");
    defer std.testing.allocator.free(result.path);

    try std.testing.expectEqual(ModuleType.css, result.module_type);
}

test "resolve: extension search priority (.ts > .tsx > .js)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "mod.ts");
    try createFile(tmp.dir, "mod.tsx");
    try createFile(tmp.dir, "mod.js");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "./mod");
    defer std.testing.allocator.free(result.path);

    // .ts가 가장 먼저
    try std.testing.expect(pathEndsWith(result.path, "mod.ts"));
}

test "resolve: exact .js file exists (no TS mapping)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "lib.js");
    try createFile(tmp.dir, "lib.ts");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "./lib.js");
    defer std.testing.allocator.free(result.path);

    // 정확한 .js가 있으면 TS 매핑하지 않음
    try std.testing.expect(pathEndsWith(result.path, "lib.js"));
}

test "resolve: subpath imports (#specifier)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "package.json",
        \\{"name":"my-app","imports":{"#utils":"./src/utils.js"}}
    );
    try createFile(tmp.dir, "src/utils.js");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = try resolver.resolve(std.testing.io, dir_path, "#utils");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "src/utils.js"));
}

test "resolve: subpath imports with conditions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "package.json",
        \\{"name":"my-app","imports":{"#dep":{"node":"./src/node.js","default":"./src/browser.js"}}}
    );
    try createFile(tmp.dir, "src/node.js");
    try createFile(tmp.dir, "src/browser.js");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    // 기본 conditions에 "browser"가 있으므로 browser.js 우선 (import > module > browser)
    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    resolver.conditions = &.{ "node", "import", "default" };
    const result = try resolver.resolve(std.testing.io, dir_path, "#dep");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "src/node.js"));
}

test "resolve: subpath imports not found" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "package.json",
        \\{"name":"my-app","imports":{"#foo":"./foo.js"}}
    );

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    const result = resolver.resolve(std.testing.io, dir_path, "#bar");
    try std.testing.expectError(error.ModuleNotFound, result);
}

// ============================================================
// applyAlias tests
// ============================================================

test "resolve.alias — exact match" {
    const aliases: []const AliasEntry = &.{
        .{ .from = "react", .to = "preact/compat" },
    };
    const result = try Resolver.applyAlias(std.testing.allocator, aliases, "react");
    defer std.testing.allocator.free(result.?);
    try std.testing.expectEqualStrings("preact/compat", result.?);
}

test "resolve.alias — prefix match" {
    const aliases: []const AliasEntry = &.{
        .{ .from = "react", .to = "preact/compat" },
    };
    const result = try Resolver.applyAlias(std.testing.allocator, aliases, "react/hooks");
    defer std.testing.allocator.free(result.?);
    try std.testing.expectEqualStrings("preact/compat/hooks", result.?);
}

test "resolve.alias — no match" {
    const aliases: []const AliasEntry = &.{
        .{ .from = "react", .to = "preact/compat" },
    };
    const result = try Resolver.applyAlias(std.testing.allocator, aliases, "vue");
    try std.testing.expectEqual(@as(?[]const u8, null), result);
}

test "resolve.alias — no match partial name" {
    // "react-dom"은 "react" alias에 매칭되지 않아야 함 (접두사 + '/' 만 매칭)
    const aliases: []const AliasEntry = &.{
        .{ .from = "react", .to = "preact/compat" },
    };
    const result = try Resolver.applyAlias(std.testing.allocator, aliases, "react-dom");
    try std.testing.expectEqual(@as(?[]const u8, null), result);
}

test "resolve.alias — exact=true 는 prefix match 를 건너뛴다 (wrapper 단일 파일 alias 보호)" {
    const aliases: []const AliasEntry = &.{
        .{ .from = "react-native-webview", .to = "/abs/wrapper.cjs", .exact = true },
    };
    // exact 매칭은 작동
    const exact = try Resolver.applyAlias(std.testing.allocator, aliases, "react-native-webview");
    defer std.testing.allocator.free(exact.?);
    try std.testing.expectEqualStrings("/abs/wrapper.cjs", exact.?);
    // prefix 매칭은 비활성 — subpath 가 원본 패키지로 resolve 되도록 alias 가 안 적용되어야 함
    const prefix = try Resolver.applyAlias(std.testing.allocator, aliases, "react-native-webview/lib/X");
    try std.testing.expectEqual(@as(?[]const u8, null), prefix);
}

test "resolve.alias — exact=false (default) 는 기존대로 prefix match 동작" {
    const aliases: []const AliasEntry = &.{
        .{ .from = "react", .to = "preact/compat" }, // exact 미명시 → false
    };
    // exact 도 작동
    const exact = try Resolver.applyAlias(std.testing.allocator, aliases, "react");
    defer std.testing.allocator.free(exact.?);
    try std.testing.expectEqualStrings("preact/compat", exact.?);
    // prefix 도 작동 (회귀 검증)
    const prefix = try Resolver.applyAlias(std.testing.allocator, aliases, "react/hooks");
    defer std.testing.allocator.free(prefix.?);
    try std.testing.expectEqualStrings("preact/compat/hooks", prefix.?);
}

test "resolve.alias — multiple entries first match wins" {
    const aliases: []const AliasEntry = &.{
        .{ .from = "react", .to = "preact/compat" },
        .{ .from = "react", .to = "inferno-compat" },
    };
    const result = try Resolver.applyAlias(std.testing.allocator, aliases, "react");
    defer std.testing.allocator.free(result.?);
    try std.testing.expectEqualStrings("preact/compat", result.?);
}

test "resolve.alias — symlink package root resolves package entry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "apps/app/src");
    try tmp.dir.createDirPath(std.testing.io, "apps/app/node_modules");
    try writeFile(tmp.dir, "node_modules/.pnpm/react@1/node_modules/react/package.json", "{\"main\":\"index.js\"}");
    try writeFile(tmp.dir, "node_modules/.pnpm/react@1/node_modules/react/index.js", "exports.version = 'test';\n");
    tmp.dir.symLink(
        std.testing.io,
        "../../../node_modules/.pnpm/react@1/node_modules/react",
        "apps/app/node_modules/react",
        .{ .is_directory = true },
    ) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };

    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const source_dir = try std.fs.path.join(std.testing.allocator, &.{ root, "apps/app/src" });
    defer std.testing.allocator.free(source_dir);
    const react_root = try std.fs.path.join(std.testing.allocator, &.{ root, "apps/app/node_modules/react" });
    defer std.testing.allocator.free(react_root);

    var cache = DirEntryCache.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    defer cache.deinit();

    const aliases: []const AliasEntry = &.{
        .{ .from = "react", .to = react_root },
    };
    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    resolver.dir_cache = &cache;
    resolver.preserve_symlinks = true;
    resolver.alias = aliases;

    const result = try resolver.resolve(std.testing.io, source_dir, "react");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "apps/app/node_modules/react/index.js"));
    try std.testing.expect(!pathEndsWith(result.path, "apps/app/node_modules/react"));
}

test "resolve.alias — package root keeps the subpaths its exports name" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "node_modules/rn/package.json",
        \\{"exports":{".":"./index.js","./Libraries/*":"./Libraries/*.js","./registry":"./src/registry.js","./hidden":null}}
    );
    for ([_][]const u8{ "index.js", "Libraries/View.js", "src/registry.js" }) |name| {
        const path = try std.fs.path.join(allocator, &.{ "node_modules/rn", name });
        defer allocator.free(path);
        try writeFile(tmp.dir, path, "");
    }
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const package = try std.fs.path.join(allocator, &.{ root, "node_modules/rn" });
    defer allocator.free(package);

    var cache = DirEntryCache.init(allocator, @import("test_helpers.zig").filesystem);
    defer cache.deinit();
    var resolver = Resolver.init(allocator, @import("test_helpers.zig").filesystem);
    resolver.dir_cache = &cache;
    resolver.alias = &.{.{ .from = "rn", .to = package }};

    for ([_][2][]const u8{ .{ "rn", "rn/index.js" }, .{ "rn/Libraries/View", "rn/Libraries/View.js" }, .{ "rn/registry", "rn/src/registry.js" } }) |case| {
        const result = try resolver.resolve(std.testing.io, root, case[0]);
        defer allocator.free(result.path);
        try std.testing.expect(pathEndsWith(result.path, case[1]));
    }
    for ([_][]const u8{ "rn/hidden", "rn/absent" }) |specifier|
        try std.testing.expectError(error.MappedTargetNotFound, resolver.resolve(std.testing.io, root, specifier));
}

test "resolve: 형제 파일이 동명 디렉토리 index 를 이긴다 (`./util` → util.ts)" {
    // `util.ts` 와 `util/index.ts` 가 함께 있으면 Node/TS 도, esbuild/rolldown 도
    // 파일을 먼저 고른다. 예전엔 `dirExists` 만 보고 디렉토리 index 를 먼저 시도해서
    // `util/index.ts` 가 이겼다 (pnpm symlink 용 carve-out 조건이 너무 넓었다).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try createFile(tmp.dir, "src/i.ts");
    try createFile(tmp.dir, "src/util.ts");
    try createFile(tmp.dir, "src/util/index.ts");

    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const source_dir = try std.fs.path.join(std.testing.allocator, &.{ root, "src" });
    defer std.testing.allocator.free(source_dir);

    var cache = DirEntryCache.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    defer cache.deinit();

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    resolver.dir_cache = &cache;

    const result = try resolver.resolve(std.testing.io, source_dir, "./util");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "src/util.ts"));
    try std.testing.expect(!pathEndsWith(result.path, "src/util/index.ts"));
}

test "resolve: 형제 파일이 없으면 디렉토리 index 로 간다 (`./util` → util/index.ts)" {
    // 위 테스트의 대조군 — 순서를 바꾼 변경이 디렉토리 index 자체를 죽이지 않았는지.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try createFile(tmp.dir, "src/i.ts");
    try createFile(tmp.dir, "src/util/index.ts");

    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const source_dir = try std.fs.path.join(std.testing.allocator, &.{ root, "src" });
    defer std.testing.allocator.free(source_dir);

    var cache = DirEntryCache.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    defer cache.deinit();

    var resolver = Resolver.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    resolver.dir_cache = &cache;

    const result = try resolver.resolve(std.testing.io, source_dir, "./util");
    defer std.testing.allocator.free(result.path);

    try std.testing.expect(pathEndsWith(result.path, "src/util/index.ts"));
}

// ============================================================
// DirEntryCache
// ============================================================

test "resolve: stylesheets the host has prepared are named beside their sources" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{
        "ws/app/a.scss",                       "ws/app/a.module.css",                 "ws/app/plain.css",
        "ws/app/both.scss",                    "ws/app/both.css",                     "ws/app/both.module.sass",
        "ws/app/late.scss",                    "ws/app/late.css",                     "ws/app/node_modules/p/c.scss",
        "ws/shared/b.scss",                    "ws/shared/raw.scss",
        // What the host has made of them.
                         "base/ws/app/a.css",
        "base/ws/app/a.css.js",                "base/ws/app/a.module.css.js",         "base/ws/app/plain.css",
        "base/ws/app/both.scss.css",           "base/ws/app/both.scss.css.js",        "base/ws/app/both.sass.module.css",
        "base/ws/app/both.sass.module.css.js", "base/ws/app/node_modules/p/c.css.js", "base/ws/shared/b.css.js",
    }) |path| try createFile(tmp.dir, path);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const app = try std.fs.path.join(allocator, &.{ root, "ws/app" });
    defer allocator.free(app);
    const base = try std.fs.path.join(allocator, &.{ root, "base" });
    defer allocator.free(base);
    const top = try std.mem.concat(allocator, u8, &.{ root, std.fs.path.sep_str });
    defer allocator.free(top);

    var missing: @import("../domain/dependency/input_set.zig").InputSet = .{ .allocator = allocator };
    defer missing.deinit();
    var resolver = Resolver.init(allocator, @import("test_helpers.zig").filesystem);
    resolver.prepared_styles = .{ .base = base, .top = top, .root = app, .plain_css = true };
    resolver.pending_inputs = &missing;
    const cases = [_]struct { from: []const u8, specifier: []const u8, script: []const u8, stylesheet: []const u8 }{
        .{ .from = "ws/app", .specifier = "./a.scss", .script = "/ws/app/a.css.js", .stylesheet = "/ws/app/a.css" },
        .{ .from = "ws/shared", .specifier = "../app/a.scss", .script = "/ws/app/a.css.js", .stylesheet = "/ws/app/a.css" },
        // There is no such file, only the CSS of the Sass file.
        .{ .from = "ws/app", .specifier = "./a.css", .script = "/ws/app/a.css", .stylesheet = "/ws/app/a.css" },
        .{ .from = "ws/app", .specifier = "./a.module.css", .script = "/ws/app/a.module.css.js", .stylesheet = "/ws/app/a.module.css" },
        .{ .from = "ws/app", .specifier = "./plain.css", .script = "/ws/app/plain.css", .stylesheet = "/ws/app/plain.css" },
        // Two stylesheets that differ in nothing but the extension.
        .{ .from = "ws/app", .specifier = "./both.scss", .script = "/ws/app/both.scss.css.js", .stylesheet = "/ws/app/both.scss.css" },
        .{ .from = "ws/app", .specifier = "./both.css", .script = "/ws/app/both.css", .stylesheet = "/ws/app/both.css" },
        .{ .from = "ws/app", .specifier = "./both.module.sass", .script = "/ws/app/both.sass.module.css.js", .stylesheet = "/ws/app/both.sass.module.css" },
        .{ .from = "ws/app", .specifier = "./node_modules/p/c.scss", .script = "/ws/app/node_modules/p/c.css.js", .stylesheet = "/ws/app/node_modules/p/c.css" },
        .{ .from = "ws/shared", .specifier = "./b.scss", .script = "/ws/shared/b.css.js", .stylesheet = "/ws/shared/b.css" },
        // Nobody has prepared these.
        .{ .from = "ws/shared", .specifier = "./raw.scss", .script = "/ws/shared/raw.scss", .stylesheet = "/ws/shared/raw.scss" },
        .{ .from = "ws/app", .specifier = "./late.scss", .script = "/ws/app/late.scss", .stylesheet = "/ws/app/late.scss" },
        .{ .from = "ws/app", .specifier = "./late.css", .script = "/ws/app/late.css", .stylesheet = "/ws/app/late.css" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |stylesheet| {
        resolver.url_kind = stylesheet;
        resolver.stylesheet_import = stylesheet;
        const from = try std.fs.path.join(allocator, &.{ root, case.from });
        defer allocator.free(from);
        const result = try resolver.resolve(std.testing.io, from, case.specifier);
        defer allocator.free(result.path);
        errdefer std.debug.print("{s} -> {s}\n", .{ case.specifier, result.path });
        const expected = try std.mem.concat(allocator, u8, &.{ root, if (stylesheet) case.stylesheet else case.script });
        defer allocator.free(expected);
        try std.testing.expect(pathEndsWith(result.path, expected));
    };

    // The build waits for the results of the app itself. Others have to be asked for.
    for ([_]struct { []const u8, bool }{
        .{ "ws/app/late.css.js", true },
        .{ "ws/app/late.css", true },
        .{ "ws/app/both.css", true },
        .{ "ws/shared/raw.css.js", false },
        .{ "ws/app/plain.css", false },
    }) |case| {
        const place = try std.fs.path.join(allocator, &.{ base, case[0] });
        defer allocator.free(place);
        errdefer std.debug.print("{s}\n", .{place});
        try std.testing.expectEqual(case[1], missing.contains(place));
    }

    // An address names the source itself.
    resolver.stylesheet_import = false;
    const address = try resolver.resolve(std.testing.io, app, "./a.scss");
    defer allocator.free(address.path);
    try std.testing.expect(pathEndsWith(address.path, "/ws/app/a.scss"));
}

test "prepared styles: every spelling of the app leads to one place" {
    const allocator = std.testing.allocator;
    const PreparedStyles = @import("../domain/types.zig").PreparedStyles;
    const sep = std.fs.path.sep_str;
    const styles: PreparedStyles = .{ .base = sep ++ "tmp" ++ sep ++ "x", .top = sep, .root = sep ++ "real" ++ sep ++ "app", .aliases = &.{sep ++ "link"} };
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ sep ++ "real" ++ sep ++ "app" ++ sep ++ "a.css", "real" ++ sep ++ "app" ++ sep ++ "a.css" },
        .{ sep ++ "link" ++ sep ++ "a.css", "real" ++ sep ++ "app" ++ sep ++ "a.css" },
        .{ sep ++ "linked" ++ sep ++ "a.css.js", "linked" ++ sep ++ "a.css.js" },
        .{ sep ++ "real" ++ sep ++ "app" ++ sep ++ "a.js", null },
        .{ sep ++ "real" ++ sep ++ "app" ++ sep ++ "a.scss", null },
    }) |case| {
        const place = try styles.place(allocator, case[0]);
        defer if (place) |path| allocator.free(path);
        if (case[1]) |expected| {
            try std.testing.expect(std.mem.startsWith(u8, place.?, styles.base ++ sep));
            try std.testing.expectEqualStrings(expected, place.?[styles.base.len + 1 ..]);
        } else try std.testing.expect(place == null);
    }
    try std.testing.expect(styles.owns(sep ++ "link" ++ sep ++ "a.css"));
    try std.testing.expect(!styles.owns(sep ++ "linked" ++ sep ++ "a.css"));
    try std.testing.expect(!styles.owns(sep ++ "real" ++ sep ++ "app" ++ sep ++ "node_modules" ++ sep ++ "p" ++ sep ++ "a.css"));
    try std.testing.expect(try (PreparedStyles{}).place(allocator, sep ++ "a.css") == null);
}

test "resolve: a failed lookup notes the names that would satisfy it" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "src/folder/data.txt");
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const from = try std.fs.path.join(allocator, &.{ root, "src" });
    defer allocator.free(from);

    var missing: @import("../domain/dependency/input_set.zig").InputSet = .{ .allocator = allocator };
    defer missing.deinit();
    var resolver = Resolver.init(allocator, @import("test_helpers.zig").filesystem);
    resolver.missing = &missing;
    for ([_][]const u8{ "./late", "./typed.js", "./folder", "pkg" }) |specifier| {
        try std.testing.expectError(error.ModuleNotFound, resolver.resolve(std.testing.io, from, specifier));
    }
    for ([_][]const u8{
        "src/late",     "src/late.ts",         "src/late.js",          "src/typed.js",
        "src/typed.ts", "src/folder/index.js", "src/node_modules/pkg",
    }) |name| {
        const path = try std.fs.path.join(allocator, &.{ root, name });
        defer allocator.free(path);
        errdefer std.debug.print("not noted: {s}\n", .{name});
        try std.testing.expect(missing.contains(path));
    }
    // It exists, so creating it cannot be what a build waits for.
    const folder = try std.fs.path.join(allocator, &.{ root, "src/folder" });
    defer allocator.free(folder);
    try std.testing.expect(!missing.contains(folder));
}

test "DirEntryCache: hasFile / hasDir / negative 캐시" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "a.ts");
    try createFile(tmp.dir, "sub/b.ts");

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);
    const sub_path = try std.fs.path.join(std.testing.allocator, &.{ dir_path, "sub" });
    defer std.testing.allocator.free(sub_path);
    const missing_path = try std.fs.path.join(std.testing.allocator, &.{ dir_path, "nope" });
    defer std.testing.allocator.free(missing_path);

    var cache = DirEntryCache.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    defer cache.deinit();

    // 첫 조회 → readdir, 두 번째 → 캐시 hit. 결과는 동일해야 한다.
    try std.testing.expect(cache.hasFile(std.testing.io, dir_path, "a.ts"));
    try std.testing.expect(cache.hasFile(std.testing.io, dir_path, "a.ts"));
    try std.testing.expect(!cache.hasFile(std.testing.io, dir_path, "missing.ts"));
    try std.testing.expect(cache.hasDir(std.testing.io, dir_path, "sub"));
    try std.testing.expect(!cache.hasDir(std.testing.io, dir_path, "a.ts")); // 파일은 dir 아님
    try std.testing.expect(cache.hasFile(std.testing.io, sub_path, "b.ts"));

    // 존재하지 않는 디렉토리 → negative 캐시 (반복 조회해도 일관)
    try std.testing.expect(!cache.hasFile(std.testing.io, missing_path, "x.ts"));
    try std.testing.expect(!cache.hasFile(std.testing.io, missing_path, "x.ts"));
    try std.testing.expect(!cache.dirExists(std.testing.io, missing_path));
    try std.testing.expect(cache.dirExists(std.testing.io, sub_path));
}

test "DirEntryCache: 동시 조회 — 같은 디렉토리에 여러 스레드" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "f0.ts", "f1.ts", "f2.ts", "f3.ts" }) |name| try createFile(tmp.dir, name);
    // 디렉토리도 여러 개 — cache 가 readdir 미스를 lock 밖에서 처리하는 경로를 동시에 친다.
    inline for (.{ "d0", "d1", "d2", "d3" }) |name| try tmp.dir.createDirPath(std.testing.io, name);

    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var cache = DirEntryCache.init(std.testing.allocator, @import("test_helpers.zig").filesystem);
    defer cache.deinit();

    const Worker = struct {
        fn run(c: *DirEntryCache, base: []const u8) void {
            var i: usize = 0;
            while (i < 200) : (i += 1) {
                _ = c.hasFile(std.testing.io, base, "f1.ts");
                _ = c.hasFile(std.testing.io, base, "missing.ts");
                _ = c.hasDir(std.testing.io, base, "d2");
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &cache, dir_path });
    for (threads) |t| t.join();

    // 경합 후에도 정답은 그대로.
    try std.testing.expect(cache.hasFile(std.testing.io, dir_path, "f1.ts"));
    try std.testing.expect(!cache.hasFile(std.testing.io, dir_path, "missing.ts"));
    try std.testing.expect(cache.hasDir(std.testing.io, dir_path, "d2"));
}

test "cached resolution follows file symlinks for exact, extension and directory index matches" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(tmp.dir, "target.ts");
    try tmp.dir.createDir(io, "sub", .default_dir);
    tmp.dir.symLink(io, "../target.ts", "sub/index.ts", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };

    const here = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(here);
    const target = try tmp.dir.realPathFileAlloc(io, "target.ts", a);
    defer a.free(target);
    const filesystem = @import("test_helpers.zig").filesystem;
    var dirs = DirEntryCache.init(a, filesystem);
    defer dirs.deinit();
    var paths = resolver_mod.RealpathCache.init(a, filesystem);
    defer paths.deinit();
    var resolver = Resolver.init(a, filesystem);
    resolver.dir_cache = &dirs;
    resolver.realpath_cache = &paths;
    for ([_][]const u8{ "./sub/index.ts", "./sub/index", "./sub" }) |specifier| {
        const result = try resolver.resolve(io, here, specifier);
        defer a.free(result.path);
        try std.testing.expectEqualStrings(target, result.path);
    }
}
