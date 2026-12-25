const std = @import("std");
const config_mod = @import("config.zig");
const TsConfig = config_mod.TsConfig;
const stripJsonComments = config_mod.stripJsonComments;

test "stripJsonComments - single line comments" {
    const allocator = std.testing.allocator;
    const input =
        \\{
        \\  // This is a comment
        \\  "key": "value"
        \\}
    ;
    const result = try stripJsonComments(allocator, input);
    defer allocator.free(result);

    // 주석이 공백으로 대체되었는지 확인
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("value", parsed.value.object.get("key").?.string);
}

test "stripJsonComments - multi line comments" {
    const allocator = std.testing.allocator;
    const input =
        \\{
        \\  /* multi
        \\     line
        \\     comment */
        \\  "key": "value"
        \\}
    ;
    const result = try stripJsonComments(allocator, input);
    defer allocator.free(result);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("value", parsed.value.object.get("key").?.string);
}

test "stripJsonComments - comments inside strings are preserved" {
    const allocator = std.testing.allocator;
    const input =
        \\{
        \\  "key": "// not a comment",
        \\  "key2": "/* also not */"
        \\}
    ;
    const result = try stripJsonComments(allocator, input);
    defer allocator.free(result);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("// not a comment", parsed.value.object.get("key").?.string);
    try std.testing.expectEqualStrings("/* also not */", parsed.value.object.get("key2").?.string);
}

test "stripJsonComments - trailing comma" {
    const allocator = std.testing.allocator;
    const input =
        \\{
        \\  "a": 1,
        \\  "b": 2,
        \\}
    ;
    const result = try stripJsonComments(allocator, input);
    defer allocator.free(result);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("a").?.integer == 1);
    try std.testing.expect(parsed.value.object.get("b").?.integer == 2);
}

test "TsConfig.load - missing file returns defaults" {
    const allocator = std.testing.allocator;
    // 존재하지 않는 디렉토리를 지정하면 기본값이 반환된다
    var config = try TsConfig.load(allocator, std.testing.io, "/tmp/zntc_test_nonexistent_dir_12345");
    defer config.deinit();

    try std.testing.expect(config.target == null);
    try std.testing.expect(config.module == null);
    try std.testing.expect(config.jsx == null);
    try std.testing.expectEqualStrings("React.createElement", config.jsx_factory);
    try std.testing.expectEqualStrings("React.Fragment", config.jsx_fragment_factory);
    try std.testing.expect(config.out_dir == null);
    try std.testing.expect(config.root_dir == null);
    try std.testing.expect(config.source_map == false);
    try std.testing.expect(config.declaration == false);
    try std.testing.expect(config.strict == false);
    try std.testing.expect(config.experimental_decorators == false);
    try std.testing.expect(config.emit_decorator_metadata == false);
    try std.testing.expect(config.verbatim_module_syntax == false);
}

test "TsConfig.load - parse compilerOptions" {
    const allocator = std.testing.allocator;

    // 임시 디렉토리에 테스트용 tsconfig.json 생성
    const tmp_dir = "/tmp/zntc_test_config_parse";
    std.Io.Dir.cwd().createDirPath(std.testing.io, tmp_dir) catch {}; // 이미 존재하면 무시
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {}; // cleanup 실패 무시

    const tsconfig_content =
        \\{
        \\  "compilerOptions": {
        \\    "target": "es2020",
        \\    "module": "esnext",
        \\    "jsx": "react-jsx",
        \\    "jsxFactory": "h",
        \\    "jsxFragmentFactory": "Fragment",
        \\    "outDir": "./dist",
        \\    "rootDir": "./src",
        \\    "sourceMap": true,
        \\    "declaration": true,
        \\    "strict": true,
        \\    "experimentalDecorators": true,
        \\    "emitDecoratorMetadata": true,
        \\    "verbatimModuleSyntax": true
        \\  }
        \\}
    ;

    const tsconfig_path = try std.fs.path.join(allocator, &.{ tmp_dir, "tsconfig.json" });
    defer allocator.free(tsconfig_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = tsconfig_path, .data = tsconfig_content });

    var config = try TsConfig.load(allocator, std.testing.io, tmp_dir);
    defer config.deinit();

    try std.testing.expectEqualStrings("es2020", config.target.?);
    try std.testing.expectEqualStrings("esnext", config.module.?);
    try std.testing.expectEqualStrings("react-jsx", config.jsx.?);
    try std.testing.expectEqualStrings("h", config.jsx_factory);
    try std.testing.expectEqualStrings("Fragment", config.jsx_fragment_factory);
    try std.testing.expectEqualStrings("./dist", config.out_dir.?);
    try std.testing.expectEqualStrings("./src", config.root_dir.?);
    try std.testing.expect(config.source_map == true);
    try std.testing.expect(config.declaration == true);
    try std.testing.expect(config.strict == true);
    try std.testing.expect(config.experimental_decorators == true);
    try std.testing.expect(config.emit_decorator_metadata == true);
    try std.testing.expect(config.verbatim_module_syntax == true);
}

test "TsConfig.load - JSONC with comments" {
    const allocator = std.testing.allocator;

    const tmp_dir = "/tmp/zntc_test_config_jsonc";
    std.Io.Dir.cwd().createDirPath(std.testing.io, tmp_dir) catch {}; // 이미 존재하면 무시
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {}; // cleanup 실패 무시

    const tsconfig_content =
        \\{
        \\  // TypeScript 설정
        \\  "compilerOptions": {
        \\    "target": "es2021", // ES2021
        \\    /* JSX 설정 */
        \\    "jsx": "preserve",
        \\    "strict": true,
        \\  }
        \\}
    ;

    const tsconfig_path = try std.fs.path.join(allocator, &.{ tmp_dir, "tsconfig.json" });
    defer allocator.free(tsconfig_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = tsconfig_path, .data = tsconfig_content });

    var config = try TsConfig.load(allocator, std.testing.io, tmp_dir);
    defer config.deinit();

    try std.testing.expectEqualStrings("es2021", config.target.?);
    try std.testing.expectEqualStrings("preserve", config.jsx.?);
    try std.testing.expect(config.strict == true);
}

test "TsConfig.load - extends inheritance" {
    const allocator = std.testing.allocator;

    const tmp_dir = "/tmp/zntc_test_config_extends";
    std.Io.Dir.cwd().createDirPath(std.testing.io, tmp_dir) catch {}; // 이미 존재하면 무시
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {}; // cleanup 실패 무시

    // base.json: 기본 설정
    const base_content =
        \\{
        \\  "compilerOptions": {
        \\    "target": "es2019",
        \\    "strict": true,
        \\    "sourceMap": true,
        \\    "jsx": "react"
        \\  }
        \\}
    ;
    const base_path = try std.fs.path.join(allocator, &.{ tmp_dir, "base.json" });
    defer allocator.free(base_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = base_path, .data = base_content });

    // tsconfig.json: base를 확장하고 일부 오버라이드
    const tsconfig_content =
        \\{
        \\  "extends": "./base.json",
        \\  "compilerOptions": {
        \\    "target": "es2022",
        \\    "outDir": "./build"
        \\  }
        \\}
    ;
    const tsconfig_path = try std.fs.path.join(allocator, &.{ tmp_dir, "tsconfig.json" });
    defer allocator.free(tsconfig_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = tsconfig_path, .data = tsconfig_content });

    var config = try TsConfig.load(allocator, std.testing.io, tmp_dir);
    defer config.deinit();

    // target은 자식이 오버라이드 → "es2022"
    try std.testing.expectEqualStrings("es2022", config.target.?);
    // strict, sourceMap은 base에서 상속
    try std.testing.expect(config.strict == true);
    try std.testing.expect(config.source_map == true);
    // jsx는 base에서 상속
    try std.testing.expectEqualStrings("react", config.jsx.?);
    // outDir은 자식에서 설정
    try std.testing.expectEqualStrings("./build", config.out_dir.?);
}

test "#4359 TsConfig.load - extends + 양쪽 paths overwrite leak 없음" {
    const allocator = std.testing.allocator;
    const tmp_dir = "/tmp/zntc_test_config_paths_overwrite";
    std.Io.Dir.cwd().createDirPath(std.testing.io, tmp_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {};

    // base 와 child 둘 다 paths 정의 → base paths 를 먼저 적용한 뒤 child paths 가 덮어쓴다.
    // overwrite 전 컨테이너 해제 안 하면 base PathEntry 배열/targets leak (testing.allocator 검출).
    const base_content =
        \\{ "compilerOptions": { "paths": { "@base/*": ["./base-src/*"] } } }
    ;
    const base_path = try std.fs.path.join(allocator, &.{ tmp_dir, "base.json" });
    defer allocator.free(base_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = base_path, .data = base_content });

    const tsconfig_content =
        \\{ "extends": "./base.json", "compilerOptions": { "paths": { "@app/*": ["./app-src/*"], "@util/*": ["./util/*"] } } }
    ;
    const tsconfig_path = try std.fs.path.join(allocator, &.{ tmp_dir, "tsconfig.json" });
    defer allocator.free(tsconfig_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = tsconfig_path, .data = tsconfig_content });

    var config = try TsConfig.load(allocator, std.testing.io, tmp_dir);
    defer config.deinit();
    // child paths 가 이김. (핵심 검증은 testing.allocator 의 leak 미검출.)
    try std.testing.expect(config.paths.len >= 1);
}

test "TsConfig.load - inherited paths stay relative to the file declaring them" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "app/nested");
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const app = try std.fs.path.join(allocator, &.{ root, "app/nested" });
    defer allocator.free(app);
    const paths = "\"paths\":{\"@/*\":[\"./src/*\"]}";
    const cases = [_]struct { base: []const u8, middle: []const u8, own: []const u8, expected: []const u8 }{
        .{ .base = paths, .middle = "", .own = "", .expected = "src/a" },
        .{ .base = paths ++ ",\"baseUrl\":\"./lib\"", .middle = "", .own = "", .expected = "lib/src/a" },
        .{ .base = paths, .middle = "\"baseUrl\":\"./mid\"", .own = "", .expected = "app/mid/src/a" },
        .{ .base = paths, .middle = "", .own = "\"baseUrl\":\"./own\"", .expected = "app/nested/own/src/a" },
        .{ .base = "", .middle = paths, .own = "", .expected = "app/src/a" },
        .{ .base = paths, .middle = "", .own = paths, .expected = "app/nested/src/a" },
    };
    for (cases) |case| {
        for ([_][3][]const u8{
            .{ "base.json", "", case.base },
            .{ "app/middle.json", "\"extends\":\"../base.json\",", case.middle },
            .{ "app/nested/tsconfig.json", "\"extends\":\"../middle.json\",", case.own },
        }) |file| {
            const data = try std.fmt.allocPrint(allocator, "{{{s}\"compilerOptions\":{{{s}}}}}", .{ file[1], file[2] });
            defer allocator.free(data);
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file[0], .data = data });
        }
        var config = try TsConfig.load(allocator, std.testing.io, app);
        defer config.deinit();
        var resolved = try @import("config.zig").resolveTsPaths(allocator, app, &config);
        defer resolved.deinit(allocator);
        const target = resolved.entries[0].targets[0];
        const actual = try std.fs.path.resolve(allocator, &.{ target.prefix, "a" });
        defer allocator.free(actual);
        const expected = try std.fs.path.resolve(allocator, &.{ root, case.expected });
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "TsConfig.load - a list of bases applies in order, false included" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][2][]const u8{
        .{ "a.json", "{\"extends\":\"./shared.json\",\"compilerOptions\":{\"strict\":true,\"jsx\":\"react\",\"outDir\":\"a\"}}" },
        .{ "b.json", "{\"extends\":\"./shared.json\",\"compilerOptions\":{\"strict\":false,\"baseUrl\":\"${configDir}/src\"}}" },
        .{ "shared.json", "{\"compilerOptions\":{\"jsx\":\"preserve\",\"sourceMap\":true}}" },
        .{ "app/tsconfig.json", "{\"extends\":[\"../a.json\",\"../b\"],\"compilerOptions\":{\"sourceMap\":false}}" },
    }) |file| {
        if (std.fs.path.dirname(file[0])) |dir| try tmp.dir.createDirPath(t.io, dir);
        try tmp.dir.writeFile(t.io, .{ .sub_path = file[0], .data = file[1] });
    }
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const app = try std.fs.path.join(t.allocator, &.{ root, "app" });
    defer t.allocator.free(app);

    var config = try TsConfig.load(t.allocator, t.io, app);
    defer config.deinit();
    try t.expect(!config.strict);
    try t.expect(!config.source_map);
    try t.expectEqualStrings("preserve", config.jsx.?);
    try t.expect(std.mem.startsWith(u8, config.out_dir.?, root));
    try t.expect(std.mem.startsWith(u8, config.base_url.?, app));
    try t.expectEqual(0, config.warnings.items.len);
    // The config, a.json, shared.json, "../b" and b.json. A file read twice counts once.
    try t.expectEqual(5, config.input_paths.items.len);
}

test "TsConfig.load - a failed allocation frees everything" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "node_modules/base");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "node_modules/base/tsconfig.json", .data = "{\"compilerOptions\":{\"outDir\":\"dist\"}}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "tsconfig.json", .data = "{\"extends\":[\"base\",\"./gone\"],\"compilerOptions\":{\"rootDir\":\"${configDir}\"}}" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn run(allocator: std.mem.Allocator, dir: []const u8) !void {
            var config = try TsConfig.loadForBuild(allocator, std.testing.io, dir);
            defer config.deinit();
            try std.testing.expectEqual(1, config.warnings.items.len);
        }
    }.run, .{root});
}

test "TsConfig.load - partial compilerOptions" {
    const allocator = std.testing.allocator;

    const tmp_dir = "/tmp/zntc_test_config_partial";
    std.Io.Dir.cwd().createDirPath(std.testing.io, tmp_dir) catch {}; // 이미 존재하면 무시
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {}; // cleanup 실패 무시

    // 일부 옵션만 있는 tsconfig
    const tsconfig_content =
        \\{
        \\  "compilerOptions": {
        \\    "target": "esnext"
        \\  }
        \\}
    ;
    const tsconfig_path = try std.fs.path.join(allocator, &.{ tmp_dir, "tsconfig.json" });
    defer allocator.free(tsconfig_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = tsconfig_path, .data = tsconfig_content });

    var config = try TsConfig.load(allocator, std.testing.io, tmp_dir);
    defer config.deinit();

    try std.testing.expectEqualStrings("esnext", config.target.?);
    // 나머지는 기본값
    try std.testing.expect(config.module == null);
    try std.testing.expect(config.jsx == null);
    try std.testing.expectEqualStrings("React.createElement", config.jsx_factory);
    try std.testing.expect(config.source_map == false);
    try std.testing.expect(config.strict == false);
}

// ─── parseFromString ───

test "parseFromString: extracts compilerOptions" {
    const allocator = std.testing.allocator;
    const source =
        \\{
        \\  "compilerOptions": {
        \\    "jsx": "react-jsx",
        \\    "jsxFactory": "h",
        \\    "jsxFragmentFactory": "Frag",
        \\    "jsxImportSource": "preact",
        \\    "target": "es2020",
        \\    "experimentalDecorators": true
        \\  }
        \\}
    ;
    var config = try TsConfig.parseFromString(allocator, source);
    defer config.deinit();

    try std.testing.expectEqualStrings("react-jsx", config.jsx.?);
    try std.testing.expectEqualStrings("h", config.jsx_factory);
    try std.testing.expectEqualStrings("Frag", config.jsx_fragment_factory);
    try std.testing.expectEqualStrings("preact", config.jsx_import_source);
    try std.testing.expectEqualStrings("es2020", config.target.?);
    try std.testing.expect(config.experimental_decorators == true);
}

test "parseFromString: tolerates JSONC comments" {
    const allocator = std.testing.allocator;
    const source =
        \\{
        \\  // top-level comment
        \\  "compilerOptions": {
        \\    /* block comment */
        \\    "target": "esnext"
        \\  }
        \\}
    ;
    var config = try TsConfig.parseFromString(allocator, source);
    defer config.deinit();
    try std.testing.expectEqualStrings("esnext", config.target.?);
}

test "parseFromString: ignores extends (raw is inline)" {
    // extends 가 있어도 base 를 로드하지 않고 자기 자신만 추출 — esbuild 동등.
    const allocator = std.testing.allocator;
    const source =
        \\{
        \\  "extends": "./this/path/does-not-exist.json",
        \\  "compilerOptions": {
        \\    "target": "es2020"
        \\  }
        \\}
    ;
    var config = try TsConfig.parseFromString(allocator, source);
    defer config.deinit();
    try std.testing.expectEqualStrings("es2020", config.target.?);
}

test "parseFromString: rejects malformed JSON" {
    const allocator = std.testing.allocator;
    const result = TsConfig.parseFromString(allocator, "{ invalid json");
    try std.testing.expectError(error.TsConfigParseError, result);
}

test "parseFromString: rejects non-object root" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.TsConfigParseError, TsConfig.parseFromString(allocator, "null"));
    try std.testing.expectError(error.TsConfigParseError, TsConfig.parseFromString(allocator, "[]"));
    try std.testing.expectError(error.TsConfigParseError, TsConfig.parseFromString(allocator, "42"));
}

test "parseFromString: empty object yields default TsConfig" {
    const allocator = std.testing.allocator;
    var config = try TsConfig.parseFromString(allocator, "{}");
    defer config.deinit();
    try std.testing.expect(config.target == null);
    try std.testing.expect(config.jsx == null);
    try std.testing.expectEqualStrings("React.createElement", config.jsx_factory);
}
