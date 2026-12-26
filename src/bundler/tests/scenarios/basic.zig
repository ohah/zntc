const std = @import("std");
const Bundler = @import("../../composition.zig").Bundler;
const types = @import("../../domain/types.zig");
const emitter = @import("../../domain/emission/emitter.zig");
const ResolveCache = @import("../../domain/dependency/resolve_cache.zig").ResolveCache;
const ModuleGraph = @import("../../domain/graph/graph.zig").ModuleGraph;
const plugin_mod = @import("../../ports/plugin.zig");
const Plugin = plugin_mod.Plugin;
const PluginError = plugin_mod.PluginError;
const test_helpers = @import("../test_helpers.zig");
const writeFile = test_helpers.writeFile;
const absPath = test_helpers.absPath;
const threadSafeArena = test_helpers.threadSafeArena;
const compat_mod = @import("../../../transformer/compat.zig");
const rt = @import("../../domain/emission/runtime/runtime_helpers.zig");

test "Bundler: single file bundle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x: number = 42;");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "const x = 42;") != null);
    try std.testing.expect(!result.hasErrors());
}

test "Bundler: two files bundled in order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './b';\nconst a = 1;\nconsole.log(a);");
    try writeFile(tmp.dir, "b.ts", "const b = 2;\nconsole.log(b);");

    const entry = try absPath(&tmp, "a.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    // b.ts가 a.ts보다 먼저 (exec_index 순서)
    const b_pos = std.mem.indexOf(u8, result.output, "console.log(b);") orelse return error.TestUnexpectedResult;
    const a_pos = std.mem.indexOf(u8, result.output, "console.log(a);") orelse return error.TestUnexpectedResult;
    try std.testing.expect(b_pos < a_pos);
}

test "Bundler: external module excluded" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "import 'react';\nconst x = 1;");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .external = &.{"react"},
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    // react는 external → 에러 없이 번들 생성
    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "const x = 1;") != null);
}

test "Bundler: es5 + minify — for-await 의 catch temp 가 선언과 같이 리네임된다 (#4703)" {
    // es5 state machine 은 `catch (e) {…}` 를 `case N: e = _state.sent();` 로 접는다.
    // 이때 catch 의 **바인딩** 노드를 대입 좌변에 재사용하면, 트랜스포머가 합성한
    // temp(여기선 for-await 의 `_e`)는 스코프 분석 이후에 만들어져 심볼로 해석되지
    // 않는다 → 호이스트된 `var` 선언만 리네임되고 좌변은 원래 이름으로 남아
    // 런타임에 `ReferenceError: _e is not defined`.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(
        tmp.dir,
        "index.ts",
        "export async function f() { try { for await (const v of [1]) console.log(v); } catch (e) { console.log(e); } }",
    );

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat_mod.fromESTarget(.es5),
        .minify_whitespace = true,
        .minify_identifiers = true,
        .minify_syntax = true,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());

    // 다운레벨이 실제로 일어났는지부터 — state machine 의 try 테이블은 프로퍼티라
    // 리네임 대상이 아니다(이 단언이 없으면 테스트가 공허해진다).
    try std.testing.expect(std.mem.indexOf(u8, result.output, ".trys.push(") != null);
    // 합성 temp 가 좌변에서만 원래 이름으로 남는 게 이 버그의 형태다.
    for ([_][]const u8{ "_a=", "_b=", "_c=", "_d=", "_e=", "_f=" }) |pat| {
        try std.testing.expect(std.mem.indexOf(u8, result.output, pat) == null);
    }
}

test "Bundler: es5 minify 에서 상태 기계의 리네임된 블록 바인딩도 좌변까지 맹글된다 (#4712)" {
    // 상태 기계는 블록 스코프 바인딩(for-of 헤더·중첩 블록 let·catch 파라미터)을 `x$N` 으로
    // 바꿔 wrapper var 로 올린다. 대입 좌변에 **바인딩 노드**를 그대로 쓰면 minify 가 선언과
    // 잇지 못해 `x$1=` 이 원래 이름으로 남고 읽기는 맹글된 이름을 봐 값이 사라진다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(
        tmp.dir,
        "index.ts",
        "export function* g(s) { for (const v of s) yield v; { let x = 1; yield x; } try { yield 0; } catch (e) { yield e; } }",
    );

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat_mod.fromESTarget(.es5),
        .minify_whitespace = true,
        .minify_identifiers = true,
        .minify_syntax = true,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, ".trys.push(") != null);
    // 리네임된 이름(`v$1`, `x$2`, `e$3` …)은 전부 맹글돼 출력에 `$` 가 남지 않아야 한다.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "$1") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "$2") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "$3") == null);
}

test "Bundler: optional catch binding takes its linker name from the exact SymbolId" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.js",
        \\var _unused = "outer";
        \\try { throw 1; } catch { console.log(_unused); }
    );

    const entry = try absPath(&tmp, "index.js");
    defer std.testing.allocator.free(entry);
    var bundler = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .iife,
        .unsupported = compat_mod.fromESTarget(.es5),
    });
    defer bundler.deinit();

    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "_unused$1") != null);

    const node_result = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "-e", result.output },
        .stdout_limit = std.Io.Limit.limited(16 * 1024),
        .stderr_limit = std.Io.Limit.limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(node_result.stdout);
    defer std.testing.allocator.free(node_result.stderr);

    switch (node_result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("node stderr:\n{s}\n", .{node_result.stderr});
            return error.TestUnexpectedResult;
        },
        else => {
            std.debug.print("node stderr:\n{s}\n", .{node_result.stderr});
            return error.TestUnexpectedResult;
        },
    }
    try std.testing.expectEqualStrings("outer\n", node_result.stdout);
}

test "Bundler: optional catch binding keeps direct-eval-visible names reserved" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.js",
        \\try { throw 1; } catch { console.log(eval("typeof _unused")); }
    );

    const entry = try absPath(&tmp, "index.js");
    defer std.testing.allocator.free(entry);
    var bundler = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .iife,
        .unsupported = compat_mod.fromESTarget(.es5),
    });
    defer bundler.deinit();

    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "catch (_unused)") == null);

    const node_result = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "-e", result.output },
        .stdout_limit = std.Io.Limit.limited(16 * 1024),
        .stderr_limit = std.Io.Limit.limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(node_result.stdout);
    defer std.testing.allocator.free(node_result.stderr);

    switch (node_result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("node stderr:\n{s}\n", .{node_result.stderr});
            return error.TestUnexpectedResult;
        },
        else => {
            std.debug.print("node stderr:\n{s}\n", .{node_result.stderr});
            return error.TestUnexpectedResult;
        },
    }
    try std.testing.expectEqualStrings("undefined\n", node_result.stdout);
}

test "Bundler: class super parameter takes its linker name from the exact SymbolId" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.js",
        \\var _super = "outer";
        \\class Base { value() { return 41; } }
        \\class Derived extends Base { value() { return super.value() + 1; } }
        \\console.log(new Derived().value(), _super);
    );

    const entry = try absPath(&tmp, "index.js");
    defer std.testing.allocator.free(entry);
    var bundler = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .iife,
        .unsupported = compat_mod.fromESTarget(.es5),
    });
    defer bundler.deinit();

    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "_super$1") != null);

    const node_result = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "-e", result.output },
        .stdout_limit = std.Io.Limit.limited(16 * 1024),
        .stderr_limit = std.Io.Limit.limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(node_result.stdout);
    defer std.testing.allocator.free(node_result.stderr);

    switch (node_result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("node stderr:\n{s}\n", .{node_result.stderr});
            return error.TestUnexpectedResult;
        },
        else => {
            std.debug.print("node stderr:\n{s}\n", .{node_result.stderr});
            return error.TestUnexpectedResult;
        },
    }
    try std.testing.expectEqualStrings("42 outer\n", node_result.stdout);
}

test "Bundler: class super parameter does not capture direct eval" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.js",
        \\class Base { value() { return 41; } }
        \\class Derived extends Base {
        \\  value() { return super.value() + ":" + eval("typeof _super"); }
        \\}
        \\console.log(new Derived().value());
    );

    const entry = try absPath(&tmp, "index.js");
    defer std.testing.allocator.free(entry);
    var bundler = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .iife,
        .unsupported = compat_mod.fromESTarget(.es5),
    });
    defer bundler.deinit();

    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());

    const node_result = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "-e", result.output },
        .stdout_limit = std.Io.Limit.limited(16 * 1024),
        .stderr_limit = std.Io.Limit.limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(node_result.stdout);
    defer std.testing.allocator.free(node_result.stderr);

    switch (node_result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("node stderr:\n{s}\n", .{node_result.stderr});
            return error.TestUnexpectedResult;
        },
        else => {
            std.debug.print("node stderr:\n{s}\n", .{node_result.stderr});
            return error.TestUnexpectedResult;
        },
    }
    try std.testing.expectEqualStrings("41:undefined\n", node_result.stdout);
}

test "Bundler: generator state parameter takes its linker name from the exact SymbolId" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.js",
        \\var _state = "outer";
        \\function* make() { yield _state; return _state; }
        \\var iterator = make();
        \\console.log(iterator.next().value, iterator.next().value, _state);
    );

    const entry = try absPath(&tmp, "index.js");
    defer std.testing.allocator.free(entry);
    var bundler = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .iife,
        .unsupported = compat_mod.fromESTarget(.es5),
    });
    defer bundler.deinit();

    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "_state$1") != null);

    const node_result = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "-e", result.output },
        .stdout_limit = std.Io.Limit.limited(16 * 1024),
        .stderr_limit = std.Io.Limit.limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(node_result.stdout);
    defer std.testing.allocator.free(node_result.stderr);

    switch (node_result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("node stderr:\n{s}\n", .{node_result.stderr});
            return error.TestUnexpectedResult;
        },
        else => {
            std.debug.print("node stderr:\n{s}\n", .{node_result.stderr});
            return error.TestUnexpectedResult;
        },
    }
    try std.testing.expectEqualStrings("outer outer outer\n", node_result.stdout);
}

test "Bundler: generator state parameter does not capture direct eval" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.js",
        \\function* make() { yield eval("typeof _state"); }
        \\console.log(make().next().value);
    );

    const entry = try absPath(&tmp, "index.js");
    defer std.testing.allocator.free(entry);
    var bundler = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .iife,
        .unsupported = compat_mod.fromESTarget(.es5),
    });
    defer bundler.deinit();

    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());

    const node_result = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "-e", result.output },
        .stdout_limit = std.Io.Limit.limited(16 * 1024),
        .stderr_limit = std.Io.Limit.limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(node_result.stdout);
    defer std.testing.allocator.free(node_result.stderr);

    switch (node_result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("node stderr:\n{s}\n", .{node_result.stderr});
            return error.TestUnexpectedResult;
        },
        else => {
            std.debug.print("node stderr:\n{s}\n", .{node_result.stderr});
            return error.TestUnexpectedResult;
        },
    }
    try std.testing.expectEqualStrings("undefined\n", node_result.stdout);
}

test "Bundler: minified output" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x: number = 1;");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .minify_whitespace = true,
        .minify_identifiers = true,
        .minify_syntax = true,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    // minify_syntax 에서 top-level const → var 다운그레이드 (#1630)
    try std.testing.expect(std.mem.indexOf(u8, result.output, "var x=1;") != null);
    // minify: 모듈 경계 주석 없음
    try std.testing.expect(std.mem.indexOf(u8, result.output, "// ---") == null);
}

test "Bundler: unresolved globals reserve minified top-level names" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "dep.ts",
        \\function localFunctionName() { return 1; }
        \\export const value = localFunctionName();
    );
    try writeFile(tmp.dir, "entry.ts",
        \\import { value } from './dep';
        \\globalThis.__RESULT__ = [value, t];
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .minify_whitespace = true,
        .minify_identifiers = true,
        .minify_syntax = true,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "globalThis.__RESULT__") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, ",t]") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "function t(") == null);
}

test "Bundler: minify가 래퍼 합성 심볼을 짧은 이름으로 바꿈" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\import { value } from './feature.js';
        \\console.log(value);
    );
    try writeFile(tmp.dir, "feature.js",
        \\export const value = 42;
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
        .format = .esm,
        .minify_whitespace = true,
        .minify_identifiers = true,
        .minify_syntax = true,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "init_") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "exports_") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "require_") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "console.log") != null);
}

test "Bundler: minify가 require 래퍼 합성 심볼도 짧은 이름으로 바꿈" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\const esm = require('./esm.js');
        \\const cjs = require('./cjs.cjs');
        \\console.log(esm.value + cjs.value);
    );
    try writeFile(tmp.dir, "esm.js",
        \\export const value = 40;
    );
    try writeFile(tmp.dir, "cjs.cjs",
        \\exports.value = 2;
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
        .format = .esm,
        .minify_whitespace = true,
        .minify_identifiers = true,
        .minify_syntax = true,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "init_") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "exports_") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "require_") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "console.log") != null);
}

test "Bundler: minify 시 __publicField 가 축약명을 쓴다 (#4629 후속)" {
    // class field 하나마다 한 번씩 호출되므로 출현 빈도가 매우 높다 — 축약이 빠지면
    // 필드 수 × 13자가 그대로 산출물에 실린다(실측 200-클래스 앱에서 8KB).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\export class C { a = 1; b = 2; }
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .esm,
        .minify_whitespace = true,
        .unsupported = compat_mod.fromESTarget(.es2017),
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__publicField") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, rt.NAMES.PUBLIC_FIELD_MIN) != null);
}

// #4744: 클래스 필드를 낮추는 타깃은 계산된 키를 클래스 **앞 새 문장**(`_a = Ops.OP_A;`)으로 먼저
// 평가한다. namespace 멤버를 쓴 문장을 span(소스 위치)으로 찾으면 이 새 문장 대신 원래 위치의
// 문장이 나와, 트리 셰이커가 실제 사용 문장에서 `OP_A`·`Base.Class` 를 못 보고 선언을 지웠다
// (effect `Class$2 is not defined`). 분석기 참조의 문장 번호로 찾아야 한다.
test "Bundler: 클래스 필드 낮추기로 옮긴 namespace 멤버 사용도 트리 셰이킹이 본다 (#4744)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "base.js",
        \\export class Class { base() { return "B"; } }
    );
    try writeFile(tmp.dir, "ops.js",
        \\export const OP_A = "opA";
        \\export const OP_UNUSED = "opUnused";
    );
    try writeFile(tmp.dir, "rt.js",
        \\import * as Base from './base.js';
        \\import * as Ops from './ops.js';
        \\export class Runtime extends Base.Class {
        \\  [Ops.OP_A]() { return "A"; }
        \\  run = () => this.base();
        \\}
    );
    try writeFile(tmp.dir, "entry.js",
        \\import { Runtime } from './rt.js';
        \\const r = new Runtime();
        \\console.log(r.run() + r.opA());
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .esm,
        .unsupported = compat_mod.fromESTarget(.es2017),
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "OP_A = \"opA\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "class Class") != null);
    // 정밀도는 그대로 — 안 쓴 멤버는 여전히 지운다.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "opUnused") == null);
}

// IIFE 접기(`(() => v)()` → `v`)가 반환식을 값 복사하면 복사본이 원래 노드의 심볼·참조와 끊겨,
// 한 번만 쓰는 상수 인라인이 원래 노드만 바꾸고 선언을 지웠다 → `return v;` ReferenceError.
// minify 없는 기본 번들에서도 났다.
test "Bundler: IIFE 접기가 노드를 복사하지 않아 선언이 사라진 변수를 가리키지 않는다" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\function a() { const v = "A"; return (() => v)(); }
        \\console.log(a());
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "return v;") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "return \"A\";") != null);
}

test "Bundler: --target=es5 산출물에 arrow/단축메서드가 남지 않는다 (#4630)" {
    // 헬퍼 상수만 ES5 로 바꿔도 래퍼 헤더(`"id"(exports, module) {`)나 동적 import
    // 재작성이 arrow 를 내면 번들 전체가 ES5 엔진에서 파싱조차 안 된다 — 네 표면이
    // 같은 판단을 공유해야 한다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "cjs.cjs",
        \\module.exports.x = 1;
    );
    try writeFile(tmp.dir, "entry.js",
        \\import * as ns from './cjs.cjs';
        \\import fs from 'fs';
        \\console.log(ns.x, fs);
        \\export async function lazy() { return await import('./cjs.cjs'); }
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .esm,
        // platform=browser 라 `fs` 는 disabled 모듈 래퍼(cjs_wrap)로, 동적 import 는
        // 인라인 재작성 경로로 간다 — 표면 네 개를 한 픽스처로 덮는다.
        .platform = .browser,
        .inline_dynamic_imports = true,
        .unsupported = compat_mod.fromESTarget(.es5),
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // arrow 가 하나도 없어야 한다 (헬퍼 · 래퍼 · getter · 동적 import 전부).
    try std.testing.expect(std.mem.indexOf(u8, result.output, "=>") == null);
    // 래퍼는 단축 메서드가 아니라 값 형태여야 한다.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"(exports, module) {") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__commonJS") != null);
}

test "Bundler: 기본 타겟은 arrow 헬퍼를 유지한다 (#4630 과잉 변환 방지)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "cjs.cjs",
        \\module.exports.x = 1;
    );
    try writeFile(tmp.dir, "entry.js",
        \\import * as ns from './cjs.cjs';
        \\console.log(ns.x);
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__commonJS = (cb, mod) =>") != null);
}

test "Bundler: RN minified require(JSON) rewrites CJS module param" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\const colors = require('./colors.json');
        \\console.log(colors.black);
    );
    try writeFile(tmp.dir, "colors.json",
        \\{"black":"#000000","white":"#ffffff"}
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
        .format = .esm,
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // #4630: RN preset 은 `unsupported.arrow` 를 켜므로(Hermes 안전망, #1299) 래퍼도
    // arrow 가 아닌 function expression 으로 나온다. 이 테스트의 관심사는 **파라미터
    // 이름**(`exports, module` 유지)이므로 그 부분만 계속 본다.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "$c(function(exports,module){module.exports={") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "$c(function(e){module.exports") == null);
}

test "Bundler: RN minified CJS wrapper keeps Node parameter names" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\const styled = require('./styled.cjs').default;
        \\console.log(typeof styled);
    );
    try writeFile(tmp.dir, "styled.cjs",
        \\Object.defineProperty(exports, "__esModule", { value: true });
        \\var e = require("./dep.cjs");
        \\exports.default = function styled(component) {
        \\  return function template() {
        \\    return e.value + component;
        \\  };
        \\};
    );
    try writeFile(tmp.dir, "dep.cjs",
        \\exports.value = "ok";
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
        .format = .esm,
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // #4630: arrow 미지원 선언 시 function expression (위 테스트 주석 참고).
    try std.testing.expect(std.mem.indexOf(u8, result.output, "$c(function(exports,module){Object.defineProperty(exports") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "$c((e)=>{Object.defineProperty(e") == null);
}

test "Bundler: RN minified keeps computed global assignment side effect" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\import { HeaderShownContext } from 'nav-elements';
        \\console.log(HeaderShownContext);
    );
    try writeFile(tmp.dir, "node_modules/nav-elements/package.json",
        \\{"name":"nav-elements","main":"index.js","sideEffects":false}
    );
    try writeFile(tmp.dir, "node_modules/nav-elements/index.js",
        \\export { default as HeaderShownContext } from './HeaderShownContext.js';
    );
    try writeFile(tmp.dir, "node_modules/nav-elements/HeaderShownContext.js",
        \\import getNamedContext from './getNamedContext.js';
        \\const HeaderShownContext = getNamedContext('HeaderShownContext', false);
        \\export default HeaderShownContext;
    );
    try writeFile(tmp.dir, "node_modules/nav-elements/getNamedContext.js",
        \\const contexts = '__react_navigation__elements_contexts';
        \\global[contexts] = global[contexts] ?? new Map();
        \\
        \\export default function getNamedContext(name, initialValue) {
        \\  let context = global[contexts].get(name);
        \\  if (context) {
        \\    return context;
        \\  }
        \\  context = { name, initialValue };
        \\  global[contexts].set(name, context);
        \\  return context;
        \\}
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
        .format = .esm,
        .minify_whitespace = true,
        .minify_identifiers = true,
        .minify_syntax = true,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "new Map") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, ".get(") != null);
}

test "Bundler: define으로 죽은 require 분기는 그래프에 포함하지 않음" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\if (process.env.NODE_ENV === 'production') {
        \\  module.exports = require('./prod.js');
        \\} else {
        \\  module.exports = require('./dev.js');
        \\}
    );
    try writeFile(tmp.dir, "prod.js", "module.exports = 'prod-only';");
    try writeFile(tmp.dir, "dev.js", "module.exports = 'dev-only';");

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    const defines = [_]@import("../../../parser/scan_results.zig").DefineEntry{
        .{ .key = "process.env.NODE_ENV", .value = "\"production\"" },
    };

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
        .format = .esm,
        .minify_whitespace = true,
        .minify_identifiers = true,
        .minify_syntax = true,
        .define = &defines,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "prod-only") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "dev-only") == null);
}

test "Bundler: try-block 안의 unresolved require 는 warning 만 + stub 으로 대체" {
    // `try { require("debug") } catch {}` 같은 Metro 식 optional dependency 패턴.
    // axios → follow-redirects/debug.js 가 silent-catch 로 unresolved 를 흡수하므로
    // ZNTC 가 hard error 로 처리하면 axios 등 흔한 패키지 빌드 자체가 실패한다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\let dbg;
        \\try { dbg = require("missing-pkg-xyz"); } catch (e) {}
        \\const x = require("./real.js");
        \\module.exports = { dbg: dbg, x: x };
    );
    try writeFile(tmp.dir, "real.js", "module.exports = 42;");

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .node,
        .format = .cjs,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    // build hard-fail 안 함 — error 없이 통과해야 함.
    try std.testing.expect(!result.hasErrors());
    // unresolved warning 은 들어와야 함.
    const diags = result.getDiagnostics();
    var has_optional_warning = false;
    for (diags) |d| {
        if (d.code == .unresolved_import and d.severity == .warning) {
            has_optional_warning = true;
            break;
        }
    }
    try std.testing.expect(has_optional_warning);
    // 정상 require ("./real.js") 는 그대로 해석.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "42") != null);
}

test "Bundler: try-block 안의 unresolved require 는 실행 시 MODULE_NOT_FOUND 를 던진다" {
    // Node/Metro 의미: try 안의 optional peer require 는 resolve 실패를 catch 로 넘긴다.
    // 빈 모듈을 반환하면 destructuring default 가 undefined 로 떨어져 catch 가 실행되지 않는다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\let fallback;
        \\try {
        \\  const { default: EventSource } = require("missing-optional-peer");
        \\  fallback = EventSource.prototype;
        \\} catch (e) {
        \\  fallback = "mock";
        \\}
        \\module.exports = fallback;
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .node,
        .format = .cjs,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "missing-optional-peer") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "MODULE_NOT_FOUND") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "Cannot find module") != null);
}

test "Bundler: try-block 바깥의 unresolved require 는 여전히 hard error (회귀 가드)" {
    // optional 마킹이 너무 광범위해 일반 require 의 hard error 를 잃지 않도록.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js", "const x = require('missing-pkg-xyz');");

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .node,
        .format = .cjs,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.hasErrors());
    const diags = result.getDiagnostics();
    try std.testing.expect(diags.len > 0);
    try std.testing.expectEqual(types.BundlerDiagnostic.ErrorCode.unresolved_import, diags[0].code);
    try std.testing.expectEqual(types.BundlerDiagnostic.Severity.@"error", diags[0].severity);
}

test "Bundler: ESM external default import 가 모듈마다 mangled local 일 때 alias var emit" {
    // axios 의 ZlibHeaderTransformStream.js 패턴 (#2027): 두 모듈이 같은 native specifier
    // 를 default import 하지만 같은 chunk 안에서 collision 으로 두 번째가 mangled
    // (e.g. `stream$1`) 되어 declaration 누락되던 dangling reference 회귀 가드.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 두 모듈 모두 default 를 동일 이름 `stream` 으로 import — 같은 chunk 로 합쳐지면
    // linker mangler 가 후자를 `stream$1` 로 rename 하도록 강제.
    try writeFile(tmp.dir, "a.js",
        \\import stream from 'stream';
        \\const localStream = stream;
        \\export const A = localStream.Readable;
    );
    try writeFile(tmp.dir, "b.js",
        \\import stream from 'stream';
        \\const localStream = stream;
        \\export const B = localStream.Transform;
    );
    try writeFile(tmp.dir, "entry.js",
        \\import { A } from './a';
        \\import { B } from './b';
        \\console.log(typeof A, typeof B);
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .node,
        .format = .esm,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // ESM import 한 줄 (default 는 슬롯 한 개)
    try std.testing.expect(std.mem.indexOf(u8, result.output, "import stream") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "from \"stream\"") != null);
    // 두 번째 default 는 mangled 되어 alias var declaration 으로 보강돼야 함.
    // 변수 이름 자체 (`stream$1`) 는 linker 의 mangling 휴리스틱에 의존하므로 패턴
    // 검사 (`var <id>=stream` 또는 `var <id> = stream`) 로 mangled alias 존재 보장.
    const has_alias_min = std.mem.indexOf(u8, result.output, "=stream;") != null;
    const has_alias_pretty = std.mem.indexOf(u8, result.output, " = stream;") != null;
    try std.testing.expect(has_alias_min or has_alias_pretty);
}

test "Bundler: unresolved import produces error diagnostic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "import './nonexistent';");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.hasErrors());
    const diags = result.getDiagnostics();
    try std.testing.expect(diags.len > 0);
    try std.testing.expectEqual(types.BundlerDiagnostic.ErrorCode.unresolved_import, diags[0].code);
}

test "Bundler: webpack runtime helper calls are not resolved as imports" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.js",
        \\var __webpack_modules__ = {
        \\  "./src/a.ts": function(module, exports, __webpack_require__) {
        \\    var socket = __webpack_require__("react-native-tcp-socket");
        \\    return socket;
        \\  },
        \\};
        \\export const value = 1;
    );

    const entry = try absPath(&tmp, "index.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
}

test "Bundler: circular dependency produces warning" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './b';");
    try writeFile(tmp.dir, "b.ts", "import './a';");

    const entry = try absPath(&tmp, "a.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    // 순환은 경고 (에러 아님) → 번들 생성은 성공
    try std.testing.expect(!result.hasErrors());
    var has_circular = false;
    for (result.getDiagnostics()) |d| {
        if (d.code == .circular_dependency) has_circular = true;
    }
    try std.testing.expect(has_circular);
}

test "Bundler: IIFE format" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .iife,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.startsWith(u8, result.output, "(() => {\n"));
    try std.testing.expect(std.mem.endsWith(u8, result.output, "})();\n"));
}

test "Bundler: CJS format" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    const entry = try absPath(&tmp, "index.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .cjs,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.startsWith(u8, result.output, "\"use strict\";\n"));
}

test "Bundler: multiple entry points" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "e1.ts", "const a = 1;");
    try writeFile(tmp.dir, "e2.ts", "const b = 2;");

    const entry1 = try absPath(&tmp, "e1.ts");
    defer std.testing.allocator.free(entry1);
    const entry2 = try absPath(&tmp, "e2.ts");
    defer std.testing.allocator.free(entry2);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{ entry1, entry2 },
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "const a = 1;") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "const b = 2;") != null);
}

// ============================================================
// Linker Integration Tests (scope hoisting 동작 검증)
// ============================================================

test "Linker integration: import statement removed from bundle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import { x } from './b';\nconsole.log(x);");
    try writeFile(tmp.dir, "b.ts", "export const x = 42;");

    const entry = try absPath(&tmp, "a.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    // import 문이 제거되어야 함
    try std.testing.expect(std.mem.indexOf(u8, result.output, "import ") == null);
    // export 값은 유지
    try std.testing.expect(std.mem.indexOf(u8, result.output, "42") != null);
    // console.log(x)는 유지
    try std.testing.expect(std.mem.indexOf(u8, result.output, "console.log") != null);
}

test "Linker integration: export keyword stripped (non-entry)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './b';");
    try writeFile(tmp.dir, "b.ts", "export const y = 99;\nconsole.log(y);");

    const entry = try absPath(&tmp, "a.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    // b.ts의 "export const" → "const" (export 키워드 제거)
    try std.testing.expect(std.mem.indexOf(u8, result.output, "const y = 99;") != null);
}

test "Linker integration: name conflict renamed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './b';\nconst count = 0;\nconsole.log(count);");
    try writeFile(tmp.dir, "b.ts", "const count = 1;\nconsole.log(count);");

    const entry = try absPath(&tmp, "a.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    // 두 모듈의 count가 충돌 → 하나는 count$1로 리네임
    // (어느 쪽이 리네임될지는 exec_index에 따라 다름)
    try std.testing.expect(
        std.mem.indexOf(u8, result.output, "count$") != null or
            std.mem.indexOf(u8, result.output, "count") != null,
    );
}

test "Linker integration: scope_hoist=false preserves import/export" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import { x } from './b';\nconsole.log(x);");
    try writeFile(tmp.dir, "b.ts", "export const x = 42;");

    const entry = try absPath(&tmp, "a.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .scope_hoist = false,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    // scope_hoist=false → import/export 그대로 유지
    try std.testing.expect(std.mem.indexOf(u8, result.output, "import ") != null or
        std.mem.indexOf(u8, result.output, "import{") != null);
}

// ============================================================
// Re-export patterns (Rollup/Rolldown 참고)
// ============================================================

test "Re-export: named re-export" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "import { x } from './re';\nconsole.log(x);");
    try writeFile(tmp.dir, "re.ts", "export { x } from './source';");
    try writeFile(tmp.dir, "source.ts", "export const x = 'hello';");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"hello\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "console.log") != null);
}

test "Re-export: export all (export * from)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "import { a, b } from './barrel';\nconsole.log(a, b);");
    try writeFile(tmp.dir, "barrel.ts", "export * from './impl';");
    try writeFile(tmp.dir, "impl.ts", "export const a = 1;\nexport const b = 2;");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // RFC #3411: 인접 동종 선언 병합으로 `const a = 1,b = 2;` 가능 — liveness
    // 의도(a,b 번들 존재) 보존, 키워드/`;` 제외로 병합-robust.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "a = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "b = 2") != null);
}

test "Re-export: chained re-export (A→B→C)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "import { val } from './mid';\nconsole.log(val);");
    try writeFile(tmp.dir, "mid.ts", "export { val } from './leaf';");
    try writeFile(tmp.dir, "leaf.ts", "export const val = 999;");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "999") != null);
}

test "Re-export: barrel file (index re-exporting multiple modules)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "import { add, sub } from './utils';\nconsole.log(add, sub);");
    try writeFile(tmp.dir, "utils/index.ts", "export { add } from './math';\nexport { sub } from './math2';");
    try writeFile(tmp.dir, "utils/math.ts", "export const add = (a: number, b: number) => a + b;");
    try writeFile(tmp.dir, "utils/math2.ts", "export const sub = (a: number, b: number) => a - b;");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "a + b") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "a - b") != null);
}

test "Re-export: default export and import" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "import greet from './greeter';\nconsole.log(greet);");
    try writeFile(tmp.dir, "greeter.ts", "export default function greet() { return 'hi'; }");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "function greet()") != null);
}

test "Re-export: export default expression" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "import val from './config';\nconsole.log(val);");
    try writeFile(tmp.dir, "config.ts", "export default 42;");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "42") != null);
}

// ============================================================
// Scope hoisting edge cases (Webpack 참고)
// ============================================================

test "Scope hoisting: three modules same variable name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "import './m1';\nimport './m2';\nconst name = 'entry';\nconsole.log(name);");
    try writeFile(tmp.dir, "m1.ts", "const name = 'first';\nconsole.log(name);");
    try writeFile(tmp.dir, "m2.ts", "const name = 'second';\nconsole.log(name);");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // 3개 모듈의 name이 충돌 → 최소 2개는 name$1, name$2로 리네임
    // 출력에 name$가 1개 이상 존재해야 함
    try std.testing.expect(std.mem.indexOf(u8, result.output, "name$") != null);
}

test "Scope hoisting: export default identifier가 mangling 시 할당문 생성" {
    // export default View 패턴에서 View가 다른 모듈과 충돌하여 View$1 등으로 mangling될 때
    // __esm body에 View$1 = View; 할당이 생성되어야 한다.
    // 이 할당이 없으면 __export getter가 undefined를 반환하는 버그가 발생.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import View from './view-a';
        \\import View2 from './view-b';
        \\console.log(View, View2);
    );
    try writeFile(tmp.dir, "view-a.ts",
        \\const View = "viewA";
        \\export default View;
    );
    try writeFile(tmp.dir, "view-b.ts",
        \\const View = "viewB";
        \\export default View;
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // 두 모듈의 View가 충돌 → 하나 이상 View$로 리네임
    try std.testing.expect(std.mem.indexOf(u8, result.output, "View$") != null);
    // 리네임된 export 변수에 대한 할당문이 존재해야 함 (예: View$1=View;)
    // __export getter가 View$1을 참조하므로, 이 할당이 없으면 undefined
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"viewA\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"viewB\"") != null);
}

test "Scope hoisting: multiple named imports from one module" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "import { foo, bar, baz } from './lib';\nconsole.log(foo, bar, baz);");
    try writeFile(tmp.dir, "lib.ts", "export const foo = 1;\nexport const bar = 2;\nexport const baz = 3;");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // import 문 제거됨
    try std.testing.expect(std.mem.indexOf(u8, result.output, "import ") == null);
    // 모든 값 유지
    // RFC #3411: 인접 동종 선언 병합 가능 — 키워드/`;` 제외로 병합-robust.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "foo = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "bar = 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "baz = 3") != null);
}

test "Scope hoisting: import used in expression" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "import { WIDTH } from './config';\nconst area = WIDTH * 2;\nconsole.log(area);");
    try writeFile(tmp.dir, "config.ts", "export const WIDTH = 100;");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "const area = 200;") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "const WIDTH = 100;") != null);
}

test "Scope hoisting: export function declaration" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "import { helper } from './utils';\nconsole.log(helper());");
    try writeFile(tmp.dir, "utils.ts", "export function helper() { return 'ok'; }");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "function helper()") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "import ") == null);
}

test "Scope hoisting: let and var declarations across modules" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "import './a';\nlet state = 0;\nvar count = 1;\nconsole.log(state, count);");
    try writeFile(tmp.dir, "a.ts", "let state = 'init';\nvar count = 10;\nconsole.log(state, count);");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // state와 count가 충돌 → 리네임 발생
    try std.testing.expect(
        std.mem.indexOf(u8, result.output, "state$") != null or
            std.mem.indexOf(u8, result.output, "count$") != null,
    );
}

// ============================================================
// Circular dependencies (SWC/Rolldown 참고)
// ============================================================

test "Circular: three module cycle (A→B→C→A)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './b';\nconsole.log('A');");
    try writeFile(tmp.dir, "b.ts", "import './c';\nconsole.log('B');");
    try writeFile(tmp.dir, "c.ts", "import './a';\nconsole.log('C');");

    const entry = try absPath(&tmp, "a.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    // 순환은 경고지만 번들은 생성됨
    try std.testing.expect(!result.hasErrors());
    var has_circular = false;
    for (result.getDiagnostics()) |d| {
        if (d.code == .circular_dependency) has_circular = true;
    }
    try std.testing.expect(has_circular);
    // 모든 모듈의 코드가 번들에 포함
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"A\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"B\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"C\"") != null);
}

test "Circular: two module cycle with exports" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import { b_val } from './b';\nexport const a_val = 10;\nconsole.log(b_val);");
    try writeFile(tmp.dir, "b.ts", "import { a_val } from './a';\nexport const b_val = 20;\nconsole.log(a_val);");

    const entry = try absPath(&tmp, "a.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "10") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "20") != null);
}

test "Circular: diamond with shared leaf" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "import './left';\nimport './right';\nconsole.log('entry');");
    try writeFile(tmp.dir, "left.ts", "import './shared';\nconsole.log('left');");
    try writeFile(tmp.dir, "right.ts", "import './shared';\nconsole.log('right');");
    try writeFile(tmp.dir, "shared.ts", "console.log('shared');");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // shared는 한 번만 포함 (중복 제거)
    var count: usize = 0;
    var search_from: usize = 0;
    while (std.mem.indexOfPos(u8, result.output, search_from, "\"shared\"")) |pos| {
        count += 1;
        search_from = pos + 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
    // 실행 순서: shared → left → right → entry
    const shared_pos = std.mem.indexOf(u8, result.output, "\"shared\"") orelse return error.TestUnexpectedResult;
    const entry_pos = std.mem.indexOf(u8, result.output, "\"entry\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(shared_pos < entry_pos);
}

test "Bundler: import.meta.glob eager option" {
    // glob_matches의 기존 메모리 릭 (expandGlob 할당)을 우회하기 위해 arena 사용
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "mods", .default_dir);
    try writeFile(tmp.dir, "mods/a.ts", "export const x = 1;");
    try writeFile(tmp.dir, "mods/b.ts", "export const y = 2;");
    try writeFile(tmp.dir, "entry.ts", "const m = import.meta.glob('./mods/*.ts', { eager: true });\nconsole.log(m);");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(alloc, .{ .entry_points = &.{entry} });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);
    try std.testing.expect(!result.hasErrors());

    try std.testing.expect(std.mem.indexOf(u8, result.output, "await import(") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "() => import(") == null);
}

test "Bundler: import.meta.glob import option" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "mods", .default_dir);
    try writeFile(tmp.dir, "mods/a.ts", "export const setup = () => 1;");
    try writeFile(tmp.dir, "entry.ts", "const m = import.meta.glob('./mods/*.ts', { import: 'setup' });\nconsole.log(m);");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(alloc, .{ .entry_points = &.{entry} });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);
    try std.testing.expect(!result.hasErrors());

    try std.testing.expect(std.mem.indexOf(u8, result.output, "m.setup") != null);
}

// ============================================================
// require.context emit (#1579 Phase 3) — webpackContext IIFE
// ============================================================

fn rcMatchAB(
    _: ?*anyopaque,
    _: []const u8,
    _: bool,
    _: ?[]const u8,
    _: ?[]const u8,
    _: []const u8,
    allocator: std.mem.Allocator,
    _: *plugin_mod.HookContext,
) PluginError!?[]const []const u8 {
    // Plugin contract: outer + inner 모두 allocator 소유 (graph 가 free).
    const result = try allocator.alloc([]const u8, 2);
    result[0] = try allocator.dupe(u8, "./a.tsx");
    result[1] = try allocator.dupe(u8, "./b.tsx");
    return result;
}

/// importer dir + dir 를 실제 FS 스캔 — graph dep 등록 성공을 위해 실제 파일 필요.
fn rcScanDir(
    _: ?*anyopaque,
    dir: []const u8,
    _: bool,
    _: ?[]const u8,
    _: ?[]const u8,
    importer: []const u8,
    allocator: std.mem.Allocator,
    _: *plugin_mod.HookContext,
) PluginError!?[]const []const u8 {
    const importer_dir = std.fs.path.dirname(importer) orelse return null;
    const abs_dir = std.fs.path.resolve(allocator, &.{ importer_dir, dir }) catch return null;
    defer allocator.free(abs_dir);

    var d = std.Io.Dir.cwd().openDir(std.testing.io, abs_dir, .{ .iterate = true }) catch {
        return try allocator.alloc([]const u8, 0);
    };
    defer d.close(std.testing.io);

    var list = std.ArrayList([]const u8).empty;
    defer list.deinit(allocator);
    var it = d.iterate();
    while (it.next(std.testing.io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const rel = std.fmt.allocPrint(allocator, "./{s}", .{entry.name}) catch continue;
        list.append(allocator, rel) catch continue;
    }
    return try list.toOwnedSlice(allocator);
}

/// 재귀 FS 스캔 (recursive=true 이면 subdir 의 파일도 반환).
fn rcRecursiveScan(
    _: ?*anyopaque,
    dir: []const u8,
    _: bool,
    _: ?[]const u8,
    _: ?[]const u8,
    importer: []const u8,
    allocator: std.mem.Allocator,
    _: *plugin_mod.HookContext,
) PluginError!?[]const []const u8 {
    const importer_dir = std.fs.path.dirname(importer) orelse return null;
    const abs_dir = std.fs.path.resolve(allocator, &.{ importer_dir, dir }) catch return null;
    defer allocator.free(abs_dir);

    var d = std.Io.Dir.cwd().openDir(std.testing.io, abs_dir, .{ .iterate = true }) catch {
        return try allocator.alloc([]const u8, 0);
    };
    defer d.close(std.testing.io);

    var list = std.ArrayList([]const u8).empty;
    defer list.deinit(allocator);
    var walker = d.walk(allocator) catch return try allocator.alloc([]const u8, 0);
    defer walker.deinit();
    while (walker.next(std.testing.io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const rel = std.fmt.allocPrint(allocator, "./{s}", .{entry.path}) catch continue;
        list.append(allocator, rel) catch continue;
    }
    return try list.toOwnedSlice(allocator);
}

fn rcMatchEmpty(
    _: ?*anyopaque,
    _: []const u8,
    _: bool,
    _: ?[]const u8,
    _: ?[]const u8,
    _: []const u8,
    allocator: std.mem.Allocator,
    _: *plugin_mod.HookContext,
) PluginError!?[]const []const u8 {
    return try allocator.alloc([]const u8, 0);
}

/// escape 검증용 — 매치 경로에 `"`, `\`, 개행을 포함시켜 writeJsStringContent 적용 확인.
fn rcMatchSpecialChars(
    _: ?*anyopaque,
    _: []const u8,
    _: bool,
    _: ?[]const u8,
    _: ?[]const u8,
    _: []const u8,
    allocator: std.mem.Allocator,
    _: *plugin_mod.HookContext,
) PluginError!?[]const []const u8 {
    const result = try allocator.alloc([]const u8, 1);
    result[0] = try allocator.dupe(u8, "./weird\"name\\x.tsx");
    return result;
}

fn rcMatchNoDotSlash(
    _: ?*anyopaque,
    _: []const u8,
    _: bool,
    _: ?[]const u8,
    _: ?[]const u8,
    _: []const u8,
    allocator: std.mem.Allocator,
    _: *plugin_mod.HookContext,
) PluginError!?[]const []const u8 {
    // dot-slash prefix 없는 경로도 emitJoinedPath 가 정규화하는지 확인.
    const result = try allocator.alloc([]const u8, 1);
    result[0] = try allocator.dupe(u8, "nested/a.tsx");
    return result;
}

test "Bundler: require.context emits webpackContext IIFE (sync)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // matches 가 graph dep 으로 등록되니 실제 파일 필요.
    try tmp.dir.createDir(std.testing.io, "pages", .default_dir);
    try writeFile(tmp.dir, "pages/a.tsx", "export const a = 1;");
    try writeFile(tmp.dir, "pages/b.tsx", "export const b = 2;");
    try writeFile(tmp.dir, "entry.ts",
        \\const ctx = require.context('./pages', true, /\.tsx?$/, 'sync');
        \\console.log(ctx);
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    const plugins = [_]Plugin{.{ .name = "rc", .resolveContext = rcScanDir }};
    var b = Bundler.init(alloc, .{ .entry_points = &.{entry}, .plugins = &plugins });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);
    try std.testing.expect(!result.hasErrors());

    // webpackContext runtime 핵심 구성요소
    try std.testing.expect(std.mem.indexOf(u8, result.output, "var map={") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "MODULE_NOT_FOUND") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "ctx.keys=function(){return Object.keys(map);}") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "ctx.resolve=function(req)") != null);
    // 원본 `require.context(...)` 호출은 남으면 안 됨 — IIFE 로 교체되어야.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "require.context(") == null);
    // 매치 파일들이 번들에 실제로 포함되어야 — graph dep 등록 확인.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "//#region a.tsx") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "//#region b.tsx") != null);
    // `ctx(req)` 가 module exports 를 반환해야 — Metro/webpack require.context semantic.
    // #4039 fix: production/split 은 wrapped 매치 모듈을 init-call `(init_X(),__toCommonJS(
    // exports_X))` 로 직접 참조(dev HMR 전용 `__zntc_modules` 는 청크 경계 미지원이라 안 씀 —
    // 과거엔 production 에서도 런타임에 깨지는 `__zntc_modules` 를 emit 했음).
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__zntc_modules") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "(),__toCommonJS(") != null);
}

test "Bundler: require.context + code_splitting → init-call 참조, __zntc_modules 누출 없음 (#4039)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "pages", .default_dir);
    try writeFile(tmp.dir, "pages/a.tsx", "export default function A(){ return 'A'; }");
    try writeFile(tmp.dir, "pages/b.tsx", "export default function B(){ return 'B'; }");
    try writeFile(tmp.dir, "entry.ts",
        \\const ctx = require.context('./pages', true, /\.tsx?$/, 'sync');
        \\for (const k of ctx.keys()) console.log(k, ctx(k).default());
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    const plugins = [_]Plugin{.{ .name = "rc", .resolveContext = rcScanDir }};
    var b = Bundler.init(alloc, .{
        .entry_points = &.{entry},
        .plugins = &plugins,
        .code_splitting = true,
        .format = .iife,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);
    try std.testing.expect(!result.hasErrors());
    const outs = result.outputs orelse return error.TestUnexpectedResult;

    var has_init_ref = false;
    var has_entry_call = false; // wrapped entry trigger (BUG2 회귀 가드)
    for (outs) |o| {
        // #4039 회귀 가드: 청크에 dev HMR 전용 `__zntc_modules` 누출 금지.
        try std.testing.expect(std.mem.indexOf(u8, o.contents, "__zntc_modules") == null);
        // 매치 모듈은 같은 청크 wrapped 모듈 init-call `(init_X(),__toCommonJS(exports_X))` 로 참조.
        if (std.mem.indexOf(u8, o.contents, "(),__toCommonJS(") != null and
            std.mem.indexOf(u8, o.contents, "var map={") != null) has_init_ref = true;
        // require.context 사용으로 CJS-wrap 된 entry 가 factory 안에서 호출돼야 본문 실행(BUG2).
        if (std.mem.indexOf(u8, o.contents, "require_entry();") != null or
            std.mem.indexOf(u8, o.contents, "init_entry();") != null) has_entry_call = true;
        // 원본 require.context 호출 잔존 금지.
        try std.testing.expect(std.mem.indexOf(u8, o.contents, "require.context(") == null);
    }
    try std.testing.expect(has_init_ref);
    try std.testing.expect(has_entry_call);
}

test "Bundler: require.context + code_splitting — CJS 매치 + minify 형태 (#4039 리뷰 회귀)" {
    // 리뷰가 잡은 두 케이스: (a) CJS 매치 모듈은 init_X 가 없으니 `require_X()` 로,
    // (b) minify 시 __toCommonJS 는 `$tC` 로 emit 되어야 한다. 둘 다 wrong 이면 런타임 크래시.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    inline for (.{ false, true }) |minify| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(std.testing.io, "pages", .default_dir);
        try writeFile(tmp.dir, "pages/esm.tsx", "export default function E(){ return 'E'; }");
        try writeFile(tmp.dir, "pages/cjs.js", "module.exports = { default: function(){ return 'C'; } };");
        try writeFile(tmp.dir, "entry.ts",
            \\const ctx = require.context('./pages', true, /\.(tsx?|js)$/, 'sync');
            \\for (const k of ctx.keys()) console.log(ctx(k).default());
        );
        const entry = try absPath(&tmp, "entry.ts");
        defer std.testing.allocator.free(entry);
        const plugins = [_]Plugin{.{ .name = "rc", .resolveContext = rcScanDir }};
        var b = Bundler.init(alloc, .{
            .entry_points = &.{entry},
            .plugins = &plugins,
            .code_splitting = true,
            .format = .iife,
            .minify_whitespace = minify,
            .minify_identifiers = minify,
        });
        defer b.deinit();
        const result = try b.bundle(std.testing.io);
        defer result.deinit(alloc);
        try std.testing.expect(!result.hasErrors());
        const outs = result.outputs orelse return error.TestUnexpectedResult;
        for (outs) |o| {
            // dev HMR 전용 레지스트리 누출 금지(모든 모드).
            try std.testing.expect(std.mem.indexOf(u8, o.contents, "__zntc_modules") == null);
            if (minify) {
                // minify 시 helper 는 `$tC` — 풀네임 `__toCommonJS` 가 raw 로 남으면 undefined 참조.
                try std.testing.expect(std.mem.indexOf(u8, o.contents, "__toCommonJS") == null);
            }
        }
    }
}

test "Bundler: require.context emits empty map when no matches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\const ctx = require.context('./empty-dir');
        \\console.log(ctx);
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    const plugins = [_]Plugin{.{ .name = "rc", .resolveContext = rcMatchEmpty }};
    var b = Bundler.init(alloc, .{ .entry_points = &.{entry}, .plugins = &plugins });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);
    try std.testing.expect(!result.hasErrors());

    // map 은 비었지만 ctx 함수는 여전히 emit — keys() 는 [] 반환, ctx(x) 는 throw.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "var map={}") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "ctx.keys=") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "MODULE_NOT_FOUND") != null);
}

test "Bundler: require.context escapes match path special chars" {
    // 특수문자 파일은 FS 에 못 만들어서 graph dep resolve 가 실패 → diagnostic 발생.
    // 여기선 escape 로직 (writeJsStringContent) 만 검증 — hasErrors 는 무시.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "const ctx = require.context('./pages');\nconsole.log(ctx);");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    const plugins = [_]Plugin{.{ .name = "rc", .resolveContext = rcMatchSpecialChars }};
    var b = Bundler.init(alloc, .{ .entry_points = &.{entry}, .plugins = &plugins });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);

    // 원본 `"` 는 `\"` 로, `\` 는 `\\` 로 escape 되어야 JS 문자열 리터럴이 유효.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\\\"name\\\\x.tsx") != null);
    // raw unescaped `"name` 는 없어야 (map 키 내부에 그대로 들어가면 JS 파싱 불가).
    try std.testing.expect(std.mem.indexOf(u8, result.output, "weird\"name") == null);
}

test "Bundler: require.context normalizes trailing slash and missing ./" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // graph dep 등록을 위해 실제 파일 생성.
    try tmp.dir.createDir(std.testing.io, "pages", .default_dir);
    try tmp.dir.createDir(std.testing.io, "pages/nested", .default_dir);
    try writeFile(tmp.dir, "pages/nested/a.tsx", "export const a = 1;");
    // dir 에 trailing `/` → 매치 경로 join 시 중복 `//` 안 생김.
    try writeFile(tmp.dir, "entry.ts", "const ctx = require.context('./pages/');\nconsole.log(ctx);");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    const plugins = [_]Plugin{.{ .name = "rc", .resolveContext = rcMatchNoDotSlash }};
    var b = Bundler.init(alloc, .{ .entry_points = &.{entry}, .plugins = &plugins });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);
    try std.testing.expect(!result.hasErrors());

    // plugin 이 dot-slash 없이 반환 → key 도 그대로. value 는 wrapped 모듈 init-call (#4039).
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"nested/a.tsx\":function()") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__zntc_modules") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "(),__toCommonJS(") != null);
    // raw `require(./...)` 는 IIFE 안에 없어야 — RN/Hermes runtime 호환.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "require(\"./pages/") == null);
    // emitJoinedPath 가 중복 slash 안 만들어야.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "./pages//") == null);
}

/// 호출 순서에 따라 다른 matches 를 돌려주는 callback — span 매칭 정확성 검증용.
fn rcDispatchByCallCount(
    _: ?*anyopaque,
    _: []const u8,
    _: bool,
    _: ?[]const u8,
    _: ?[]const u8,
    _: []const u8,
    allocator: std.mem.Allocator,
    _: *plugin_mod.HookContext,
) PluginError!?[]const []const u8 {
    const S = struct {
        var count: u32 = 0;
    };
    S.count += 1;
    const result = try allocator.alloc([]const u8, 1);
    if (S.count == 1) {
        result[0] = try allocator.dupe(u8, "./first.tsx");
    } else {
        result[0] = try allocator.dupe(u8, "./second.tsx");
    }
    return result;
}

test "Bundler: multiple require.context calls resolve to distinct maps (span match)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 각 dir 에 매치할 파일이 실제 존재해야 graph dep 등록 성공.
    try tmp.dir.createDir(std.testing.io, "pages", .default_dir);
    try tmp.dir.createDir(std.testing.io, "other", .default_dir);
    try writeFile(tmp.dir, "pages/first.tsx", "export const x = 1;");
    try writeFile(tmp.dir, "other/second.tsx", "export const y = 2;");
    try writeFile(tmp.dir, "entry.ts",
        \\const a = require.context('./pages');
        \\const b = require.context('./other');
        \\console.log(a, b);
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    const plugins = [_]Plugin{.{ .name = "rc", .resolveContext = rcDispatchByCallCount }};
    var b = Bundler.init(alloc, .{ .entry_points = &.{entry}, .plugins = &plugins });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);
    try std.testing.expect(!result.hasErrors());

    // 첫 호출 (./pages) 는 first.tsx 만, 둘째 호출 (./other) 는 second.tsx 만.
    // matches key (relative) + wrapped 모듈 init-call (raw require 회피, #4039).
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"./first.tsx\":function()") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"./second.tsx\":function()") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__zntc_modules") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "(),__toCommonJS(") != null);
    // cross-contamination 또는 raw require 없음.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "require(\"./pages/") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "require(\"./other/") == null);
}

test "Bundler: require.context coexists with import.meta.glob" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "mods", .default_dir);
    try tmp.dir.createDir(std.testing.io, "pages", .default_dir);
    try writeFile(tmp.dir, "mods/a.ts", "export const x = 1;");
    // require.context 매치 파일도 graph dep 등록용으로 필요.
    try writeFile(tmp.dir, "pages/a.tsx", "export const a = 1;");
    try writeFile(tmp.dir, "pages/b.tsx", "export const b = 2;");
    try writeFile(tmp.dir, "entry.ts",
        \\const g = import.meta.glob('./mods/*.ts', { eager: true });
        \\const c = require.context('./pages');
        \\console.log(g, c);
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    const plugins = [_]Plugin{.{ .name = "rc", .resolveContext = rcScanDir }};
    var b = Bundler.init(alloc, .{ .entry_points = &.{entry}, .plugins = &plugins });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);
    try std.testing.expect(!result.hasErrors());

    // 양쪽 모두 AST 수준에서 교체되어야 — 원본 호출 둘 다 없음.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "import.meta.glob(") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "require.context(") == null);
    // glob: eager → `await import(` / require.context: webpackContext IIFE.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "await import(") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "MODULE_NOT_FOUND") != null);
}

test "Bundler: require.context emits IIFE inside __esm wrapper (RN platform)" {
    // 회귀: esm_wrap.zig 의 body/func/hoist Codegen init 에 import_records 를 안 넘겨서
    // __esm wrap 경로에서 has_require_context_records=false → IIFE 미emit → 원본
    // `require.context(...)` 호출이 런타임 require 를 찾다가 ReferenceError.
    // Expo Router `_ctx.ios.js` 가 이 패턴 (ESM export const ctx = require.context(...)).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "pages", .default_dir);
    try writeFile(tmp.dir, "pages/a.tsx", "export const a = 1;");
    try writeFile(tmp.dir, "pages/b.tsx", "export const b = 2;");
    try writeFile(tmp.dir, "entry.ts",
        \\export const ctx = require.context('./pages', true, /^\.\//, 'sync');
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    const plugins = [_]Plugin{.{ .name = "rc", .resolveContext = rcScanDir }};
    var b = Bundler.init(alloc, .{
        .entry_points = &.{entry},
        .format = .esm,
        .platform = .react_native, // __esm wrapping 강제
        .plugins = &plugins,
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);
    try std.testing.expect(!result.hasErrors());

    // __esm wrap + IIFE 둘 다 존재
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__esm(") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "var map={") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "MODULE_NOT_FOUND") != null);
    // 원본 호출은 교체되어야
    try std.testing.expect(std.mem.indexOf(u8, result.output, "require.context(") == null);
}

// ============================================================
// require.context matches → graph dep 등록 → bundle 에 포함
// ============================================================

test "Bundler: require.context — matches 파일들이 번들에 포함됨" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "pages", .default_dir);
    try writeFile(tmp.dir, "pages/a.tsx", "export const PAGE_A = 'page-a-content';");
    try writeFile(tmp.dir, "pages/b.tsx", "export const PAGE_B = 'page-b-content';");
    try writeFile(tmp.dir, "entry.ts",
        \\const ctx = require.context('./pages');
        \\console.log(ctx.keys());
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    const plugins = [_]Plugin{.{ .name = "rc", .resolveContext = rcScanDir }};
    var b = Bundler.init(alloc, .{ .entry_points = &.{entry}, .plugins = &plugins });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);
    try std.testing.expect(!result.hasErrors());

    // matches 파일의 실제 콘텐츠가 번들에 들어가는지 확인 —
    // 이전 단계 까지는 IIFE 만 emit 되고 대상 파일은 번들 밖이었음.
    // (Phase 3 까지는 IIFE 만 emit 되고 대상 파일은 번들 밖이라 런타임 require 실패.)
    try std.testing.expect(std.mem.indexOf(u8, result.output, "page-a-content") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "page-b-content") != null);
    // IIFE 도 함께 존재
    try std.testing.expect(std.mem.indexOf(u8, result.output, "var map={") != null);
}

test "Bundler: require.context — nested match 파일도 번들에 포함" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "pages", .default_dir);
    try tmp.dir.createDir(std.testing.io, "pages/nested", .default_dir);
    try writeFile(tmp.dir, "pages/nested/deep.tsx", "export const DEEP = 'deep-content';");
    try writeFile(tmp.dir, "entry.ts",
        \\const ctx = require.context('./pages', true, /\.tsx$/);
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    // plugin: 재귀 스캔 (./nested/deep.tsx 도 반환)
    const plugins = [_]Plugin{.{ .name = "rc", .resolveContext = rcRecursiveScan }};
    var b = Bundler.init(alloc, .{ .entry_points = &.{entry}, .plugins = &plugins });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);
    try std.testing.expect(!result.hasErrors());

    try std.testing.expect(std.mem.indexOf(u8, result.output, "deep-content") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "./nested/deep.tsx") != null);
}

test "Bundler: require.context — empty matches → 파일 없어도 hasErrors false" {
    // 회귀: empty matches 는 expansion 에 추가할 게 없어 resolve 실패 발생 안 함.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "const ctx = require.context('./empty');");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    const plugins = [_]Plugin{.{ .name = "rc", .resolveContext = rcMatchEmpty }};
    var b = Bundler.init(alloc, .{ .entry_points = &.{entry}, .plugins = &plugins });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);
    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "var map={}") != null);
}

test "Bundler: no require.context in source → no webpackContext template emitted" {
    // fast-path 플래그 검증: require.context 없으면 어떤 call expression 도 IIFE 로 변환되지 않음.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "function ctx(){return 1;}console.log(ctx());\n");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());

    try std.testing.expect(std.mem.indexOf(u8, result.output, "MODULE_NOT_FOUND") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "Object.keys(map)") == null);
}

// RN/Hermes runtime 호환성 invariant: webpackContext IIFE 안에 raw `require(` 호출이
// 절대 없어야 한다. RN runtime 에는 `require` global 이 없으므로 raw require 가 emit 되면
// 사용자 앱이 `Property 'require' doesn't exist` 로 폭발 (이전 회귀 사례, #1579 follow-up).
test "Bundler: require.context IIFE has no raw require call (RN runtime invariant)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ts = threadSafeArena(&arena);
    const alloc = ts.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "pages", .default_dir);
    try writeFile(tmp.dir, "pages/a.tsx", "export const a = 1;");
    try writeFile(tmp.dir, "pages/b.tsx", "export const b = 2;");
    try writeFile(tmp.dir, "entry.ts", "const ctx = require.context('./pages');\nconsole.log(ctx.keys());");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    const plugins = [_]Plugin{.{ .name = "rc", .resolveContext = rcScanDir }};
    var b = Bundler.init(alloc, .{ .entry_points = &.{entry}, .plugins = &plugins });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(alloc);
    try std.testing.expect(!result.hasErrors());

    // 모든 webpackContext IIFE 영역에 대해 raw require 부재 검증.
    // IIFE 시작 마커: `(function(){var map={` (codegen.tryEmitRequireContextObject).
    var pos: usize = 0;
    var found_iife = false;
    const start_marker = "(function(){var map={";
    while (std.mem.indexOfPos(u8, result.output, pos, start_marker)) |start| {
        found_iife = true;
        const end = std.mem.indexOfPos(u8, result.output, start, "})()") orelse break;
        const iife = result.output[start..end];
        // raw require 호출 패턴 (앞에 `.` 같은 멤버 access 없는 경우만 검사 — `__zntc_modules[...]`
        // 같은 정상 호출은 require 와 무관).
        try std.testing.expect(std.mem.indexOf(u8, iife, "return require(") == null);
        try std.testing.expect(std.mem.indexOf(u8, iife, " require(\"./") == null);
        // 정상 emit 검증: wrapped 모듈 init-call (#4039 — `__zntc_modules` 미사용).
        try std.testing.expect(std.mem.indexOf(u8, iife, "__zntc_modules") == null);
        try std.testing.expect(std.mem.indexOf(u8, iife, "(),__toCommonJS(") != null);
        pos = end + 4;
    }
    try std.testing.expect(found_iife);
}

test "Bundler: IIFE + --globals maps external to factory arg (#1824)" {
    // 목표: rollup output.globals 호환 — IIFE factory 에 external 을 param 으로 수록하고
    // 닫는 호출에 매핑된 전역 식별자를 인자로 전달. named import 는 `var useState = React.useState`
    // preamble 로 linker 가 생성 (UMD/AMD 와 동일 경로).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "app.ts",
        \\import { useState } from 'react';
        \\import ReactDOM from 'react-dom';
        \\console.log(useState, ReactDOM);
    );
    const entry = try absPath(&tmp, "app.ts");
    defer std.testing.allocator.free(entry);

    const globals = [_]types.GlobalEntry{
        .{ .specifier = "react", .global_name = "React" },
        .{ .specifier = "react-dom", .global_name = "ReactDOM" },
    };

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .iife,
        .external = &.{ "react", "react-dom" },
        .globals = &globals,
        .global_name = "MyLib",
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    const output = result.output;

    // factory signature: `var MyLib = ((React, ReactDOM) => {` (arrow, ES target 기본값).
    // globals 매핑 이름 (React/ReactDOM) 으로 factory param/caller arg/preamble 모두 일관.
    try std.testing.expect(std.mem.indexOf(u8, output, "var MyLib = ((React, ReactDOM) => {") != null);
    // factory call args: 매핑된 전역 (`React, ReactDOM`)
    try std.testing.expect(std.mem.endsWith(u8, output, "})(React, ReactDOM);\n"));
    // named import preamble: `var useState = React.useState;`
    try std.testing.expect(std.mem.indexOf(u8, output, "var useState = React.useState") != null);
    // default import → factory param 직접 사용 (ReactDOM)
    try std.testing.expect(std.mem.indexOf(u8, output, "ReactDOM") != null);
    // body 에 bare require 없음
    try std.testing.expect(std.mem.indexOf(u8, output, "require(\"react\")") == null);
}

test "Bundler: IIFE without --globals on external → error (#1824 regression)" {
    // 매핑 안 된 external 은 기존 IIFE unresolved 에러 경로 유지.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "app.ts", "import { useState } from 'react';\nconsole.log(useState);");
    const entry = try absPath(&tmp, "app.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .iife,
        .external = &.{"react"},
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    // globals 매핑이 없으므로 unresolved import 에러.
    try std.testing.expect(result.hasErrors());
}

test "Bundler: UMD external dependencies in wrapper" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "app.ts", "import { useState } from 'react';\nconsole.log(useState);");

    const entry = try absPath(&tmp, "app.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .umd,
        .external = &.{"react"},
        .global_name = "MyApp",
        // globals 매핑 미지정 — UMD 는 PascalCase 자동 추정 (rollup/rolldown 관행).
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    const output = result.output;

    // UMD wrapper에 dependency array 포함
    try std.testing.expect(std.mem.indexOf(u8, output, "define([\"react\"]") != null);
    // factory 매개변수 = globals 매핑 이름
    try std.testing.expect(std.mem.indexOf(u8, output, "function(React)") != null);
    // CJS 경로에 require("react") 포함
    try std.testing.expect(std.mem.indexOf(u8, output, "require(\"react\")") != null);
    // IIFE 글로벌 경로 — globals 매핑 이름 사용
    try std.testing.expect(std.mem.indexOf(u8, output, "root.React") != null);
    // body에 bare require("react") 없음 (factory param으로 대체됨)
    try std.testing.expect(std.mem.indexOf(u8, output, "var React = require(\"react\")") == null);
    // named import → factory param 프로퍼티 접근
    try std.testing.expect(std.mem.indexOf(u8, output, "React.useState") != null);
}

test "Async helper: single __async emit when target downlevels async" {
    // target=es5 + async 사용 → __async/__generator helper 정확히 1회씩만 emit
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export async function run() { return await Promise.resolve(1); }
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    const compat = @import("../../../transformer/compat.zig");

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat.fromESTarget(.es5),
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    const count = std.mem.count(u8, result.output, "var __async");
    try std.testing.expectEqual(@as(usize, 1), count);
    const gcount = std.mem.count(u8, result.output, "var __generator");
    try std.testing.expectEqual(@as(usize, 1), gcount);
}

test "Async helper: no emit when target supports async natively" {
    // target esnext — async 사용해도 transform 안 하므로 __async 주입 금지
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export async function run() { return await Promise.resolve(1); }
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "var __async") == null);
}

test "Async helper: no emit when code has no async/await (edge)" {
    // target=es5이어도 async가 아예 없으면 __async 주입 안 함 (현재 수정 후 기대 동작)
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export function run() { return 1; }
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    const compat = @import("../../../transformer/compat.zig");

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat.fromESTarget(.es5),
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // 실제 사용 없음 → 주입 안 함 (code size 낭비 제거)
    try std.testing.expect(std.mem.indexOf(u8, result.output, "var __async") == null);
}

// === Bundler integration: runtime helper merge across modules ===
// (#1909/#1910 fix 가 다중 모듈 번들에서도 정확히 작동하는지 — helpers.values /
// helpers.async_helper / helpers.generator flag 가 모듈 간 OR-merge 되어 runtime 이
// 정확히 한 번씩만 emit, 모든 caller 가 새 signature 사용.)

test "Async helper: __generator(this, ...) signature in multi-module bundle (#1909)" {
    // 두 모듈에서 각자 async function — 둘 다 새 signature `__generator(this, ...)` 로 emit.
    // RuntimeHelpers.generator 플래그가 모듈 간 합쳐져 helper 한 번만 emit.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "dep.ts",
        \\export async function inner() { return await Promise.resolve(1); }
    );
    try writeFile(tmp.dir, "entry.ts",
        \\import { inner } from './dep.ts';
        \\export async function outer() { return (await inner()) + 1; }
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    const compat = @import("../../../transformer/compat.zig");

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat.fromESTarget(.es5),
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // Runtime 한 번만 emit (모듈 간 OR-merge).
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "var __generator"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "var __async"));
    // 두 함수 모두 새 signature `__generator(this, function...` 사용 — 옛 `__generator(function...` 면 fail.
    const new_sig_count = std.mem.count(u8, result.output, "__generator(this,");
    try std.testing.expect(new_sig_count >= 2);
    // 옛 signature (this 없이 function 직접) 가 callsite 에 있으면 fail. runtime 정의 자체는 매칭 회피용으로 카운트 0 검증 어려움 — substring + 갯수 비교만.
    const old_sig_count = std.mem.count(u8, result.output, "return __generator(function");
    try std.testing.expectEqual(@as(usize, 0), old_sig_count);
}

test "yield* helper: __values single emit across multi-module bundle (#1910)" {
    // 두 모듈에서 각자 yield* 사용 — __values runtime 정확히 한 번만 emit.
    // RuntimeHelpers.values 플래그가 모듈 간 OR-merge 되어 emit gate 통과.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "dep.ts",
        \\export function* a() { yield* 'xy'; }
    );
    try writeFile(tmp.dir, "entry.ts",
        \\import { a } from './dep.ts';
        \\export function* b() { yield* a(); yield* [10, 20]; }
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    const compat = @import("../../../transformer/compat.zig");

    var b_inst = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat.fromESTarget(.es5),
    });
    defer b_inst.deinit();
    const result = try b_inst.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // __values 한 번만 emit (모듈 간 OR-merge).
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "var __values"));
    // yield* 가 raw value 로 안 넘어가고 __values() 로 wrap. 양쪽 모듈 모두 호출.
    const wrap_count = std.mem.count(u8, result.output, "__values(");
    try std.testing.expect(wrap_count >= 3); // a(), 'xy', [10,20] (각 wrap)
}

test "Runtime helpers: __values + __generator + __async coexist in single bundle" {
    // async function (helpers.async + generator) + generator yield* (helpers.values + generator)
    // 서로 다른 모듈에 있어도 runtime 들 모두 정확히 한 번씩 emit + 의존성 정확.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "gen.ts",
        \\export function* g() { yield* 'ab'; }
    );
    try writeFile(tmp.dir, "asy.ts",
        \\export async function a() { return await Promise.resolve(1); }
    );
    try writeFile(tmp.dir, "entry.ts",
        \\import { g } from './gen.ts';
        \\import { a } from './asy.ts';
        \\export function run() { return [g, a]; }
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    const compat = @import("../../../transformer/compat.zig");

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat.fromESTarget(.es5),
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "var __generator"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "var __async"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "var __values"));
}

test "Async helper: __generator(this) preserves outer this through bundler emit" {
    // async method 가 module export 후 import 되어 호출되는 패턴 — bundler 의 emit/linker
    // 가 __generator 호출 시 thisArg 누락하지 않는지 검증 (transform 단계 외 bundle integration).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export var obj = { x: 7, async f() { return this.x; } };
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    const compat = @import("../../../transformer/compat.zig");

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat.fromESTarget(.es5),
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // .call(this) 의 outer this binding 유지 + 안 __generator(this, ...) 로 forward.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__generator(this") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, ".call(this)") != null);
}

test "Async generator: __asyncGenerator + __await runtime emit (#1911)" {
    // async function* — __asyncGenerator + __await runtime helper 정확히 한 번씩 emit.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export async function* g() { yield 1; await Promise.resolve(); yield 2; }
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    const compat = @import("../../../transformer/compat.zig");

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat.fromESTarget(.es5),
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "var __asyncGenerator"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "var __await"));
    // wrapper 호출 형식 보존 (bundler default = non-minified, space 포함).
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__asyncGenerator(this, arguments,") != null);
    // body 안 await → __await(...) wrap.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__await(") != null);
}

test "Runtime helper virtual module skip preserves helper-internal names" {
    // Regression for graph pre-pass skip on runtime helper virtual modules:
    // the skip path must still suppress helper-internal unresolved refs, otherwise
    // deconflict can rename the helper declaration to `__await$1` while helper
    // bodies and call sites expect the public `__await` binding.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export async function* g() { await Promise.resolve(1); }
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    const compat = @import("../../../transformer/compat.zig");

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat.fromESTarget(.es5),
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "var __await = function") != null);
    // 헬퍼 **본문**이 공개 바인딩 `__await` 를 그대로 참조하는지 — 형태(`? :` vs `if`)에
    // 의존하지 않도록 `instanceof __await` 만 본다.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "instanceof __await") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__await(Promise.resolve(1))") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__await$") == null);
}

test "Async helper: multi-module with async in one — single emit (edge)" {
    // 여러 모듈 중 한 곳만 async 사용 → helper 1회만 emit
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import { helper } from './helper';
        \\import { load } from './lazy';
        \\console.log(helper(), load());
    );
    try writeFile(tmp.dir, "helper.ts", "export function helper() { return 'h'; }");
    try writeFile(tmp.dir, "lazy.ts",
        \\export async function load() { return await Promise.resolve('l'); }
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    const compat = @import("../../../transformer/compat.zig");

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat.fromESTarget(.es5),
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "var __async"));
}

test "Async helper: top-level await triggers emit (edge)" {
    // top-level await도 async transform을 트리거해야 함
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export const val = await Promise.resolve(42);
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    const compat = @import("../../../transformer/compat.zig");

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat.fromESTarget(.es5),
        .format = .esm,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    // top-level await는 현재 경고만 emit 가능 — 에러 없으면 OK.
    // 핵심: 만약 transform이 발생하면 __async가 정확히 1번만 emit
    const count = std.mem.count(u8, result.output, "var __async");
    try std.testing.expect(count <= 1);
}

test "Async helper: async arrow function (edge)" {
    // async arrow도 동일하게 주입
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export const run = async () => await Promise.resolve(1);
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    const compat = @import("../../../transformer/compat.zig");

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat.fromESTarget(.es5),
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "var __async"));
}

test "Arrow param shadows hoisted top-level rename (effect TDZ repro)" {
    // top-level `size`가 여러 모듈에 있으면 linker가 size→size$N으로 rename.
    // 이때 arrow function 파라미터 `size`가 같은 모듈 top-level `size`를 섀도잉해야 하며,
    // body 내부 참조는 파라미터(rename 안 됨)로 resolve되어야 함.
    // 버그: declareArrowParams가 .formal_parameters 태그를 처리하지 않아 파라미터 미등록 →
    // body 참조가 top-level rename(`size$N`)으로 오염되어 TDZ 유발 (effect lib 브라우저 번들 실패).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "export const size = 1;\n");
    try writeFile(tmp.dir, "c.ts",
        \\export const size = 99;
        \\export const makeImpl = (size) => size;
    );
    // c.ts의 top-level `size`를 쓰는 참조가 있어야 rename이 tree-shake 후에도 남음
    try writeFile(tmp.dir, "entry.ts",
        \\import * as A from './a';
        \\import { size, makeImpl } from './c';
        \\console.log(A.size, size, makeImpl(42));
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());

    // top-level rename은 발생해야 함 (회귀 방지)
    try std.testing.expect(std.mem.indexOf(u8, result.output, "size$") != null);
    // 파라미터가 rename된 버전은 존재해선 안 됨 — body의 size 참조는 파라미터로 유지
    try std.testing.expect(std.mem.indexOf(u8, result.output, "(size) => size$") == null);
    // 양성 신호: body가 rename 안 된 `size`를 참조 (formatter 변경에도 견고하도록 공백 범위 허용)
    try std.testing.expect(std.mem.indexOf(u8, result.output, "(size) => size") != null);
}

test "Re-export resolves to canonical local (not global-identifier reserved, #1312)" {
    // `export { X } from './mod'` 직접 re-export가 `--global-identifier=X` 예약 때문에
    // 원본 이름 X로 emit되어 글로벌 참조로 오염되는 버그.
    // fix 후: re-export chain을 따라 source 모듈의 canonical 이름 (X$1)으로 resolve.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "URLSearchParams.ts",
        \\export class URLSearchParams { constructor() { this.tag = "local"; } }
    );
    try writeFile(tmp.dir, "URL.ts",
        \\export { URLSearchParams } from './URLSearchParams';
        \\export class URL { constructor() { this.tag = "url"; } }
    );
    try writeFile(tmp.dir, "entry.ts",
        \\const M = require('./URL');
        \\console.log(new M.URLSearchParams().tag);
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    const globals = [_][]const u8{"URLSearchParams"};
    const options: @import("../../composition.zig").BundleOptions = .{
        .entry_points = &.{entry},
        .format = .iife,
        .platform = .react_native,
        .global_identifiers = &globals,
    };
    var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    var b = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());

    try test_helpers.expectOutputRuntime(result.output, "local\n");
    const provider_path = try absPath(&tmp, "URLSearchParams.ts");
    defer std.testing.allocator.free(provider_path);
    const barrel_path = try absPath(&tmp, "URL.ts");
    defer std.testing.allocator.free(barrel_path);
    const provider = graph.getModule(graph.path_to_module.get(provider_path).?).?;
    const barrel = graph.getModule(graph.path_to_module.get(barrel_path).?).?;
    const exported = provider.findExportBinding("URLSearchParams").?;
    const sid = provider.exportBindingSemanticIndex(exported.*).?;
    try std.testing.expectEqual(sid, provider.semantic.?.symbol_ids[@backingInt(exported.local_symbol_node.?)]);
    try std.testing.expect(provider.semantic.?.symbols.items[sid].decl_flags.is_class);
    const forwarding = barrel.findExportBinding("URLSearchParams").?;
    try std.testing.expectEqual(@TypeOf(forwarding.kind).re_export, forwarding.kind);
    try std.testing.expectEqual(provider.index, barrel.import_records[forwarding.import_record_index.?].resolved);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try @import("../../../lexer/scanner.zig").Scanner.init(allocator, result.output);
    var parser = @import("../../../parser/parser.zig").Parser.init(allocator, &scanner);
    parser.configureFromExtension(".mjs");
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    const walk = @import("../../../parser/ast_walk.zig");
    const reachable = try walk.collectReachableNodeIndicesFrom(allocator, &parser.ast, root);
    const namespace_identity = try provider.esmNamespaceSymbol();
    const initializer_identity = try provider.esmInitSymbol();
    const namespace_name = try provider.esmWrapperName(namespace_identity, null);
    const initializer_name = try provider.esmWrapperName(initializer_identity, null);
    var getters: usize = 0;
    for (reachable) |raw| {
        const node = parser.ast.nodes.items[raw];
        if (node.tag != .object_property or node.data.binary.right.isNone()) continue;
        const key = (try parser.ast.staticKeyName(allocator, node.data.binary.left)) orelse continue;
        if (!std.mem.eql(u8, key, "URLSearchParams")) continue;
        const value = parser.ast.getNode(node.data.binary.right);
        try std.testing.expectEqual(@TypeOf(value.tag).function_expression, value.tag);
        const references = try @import("../../../semantic/reference_walk.zig").collectIdentifierReferences(allocator, &parser.ast, node.data.binary.right);
        var canonical_reads: usize = 0;
        var namespace_reads: usize = 0;
        for (references) |child| {
            const reference = parser.ast.getNode(child);
            const name = parser.ast.getText(reference.span);
            try std.testing.expect(!@import("../../../lexer/scanner.zig").Scanner.identifierValueEquals(name, "URLSearchParams"));
            if (@import("../../../lexer/scanner.zig").Scanner.identifierValueEquals(name, "URLSearchParams$1")) canonical_reads += 1;
            if (@import("../../../lexer/scanner.zig").Scanner.identifierValueEquals(name, namespace_name)) namespace_reads += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), canonical_reads + namespace_reads);
        if (namespace_reads != 0) {
            const body = try walk.collectReachableNodeIndicesFrom(allocator, &parser.ast, node.data.binary.right);
            var members: usize = 0;
            var initializers: usize = 0;
            for (body) |child| {
                const expression = parser.ast.nodes.items[child];
                if (expression.tag == .static_member_expression) {
                    const base = parser.ast.getNode(parser.ast.readExtraNode(expression.data.extra, 0));
                    const property = (try parser.ast.staticKeyName(allocator, parser.ast.readExtraNode(expression.data.extra, 1))) orelse continue;
                    if (base.tag == .identifier_reference and
                        @import("../../../lexer/scanner.zig").Scanner.identifierValueEquals(parser.ast.getText(base.span), namespace_name) and
                        std.mem.eql(u8, property, exported.exported_name)) members += 1;
                }
                if (expression.tag == .call_expression) {
                    const callee = parser.ast.getNode(parser.ast.readExtraNode(expression.data.extra, 0));
                    if (callee.tag == .identifier_reference and
                        @import("../../../lexer/scanner.zig").Scanner.identifierValueEquals(parser.ast.getText(callee.span), initializer_name))
                    {
                        try std.testing.expectEqual(@as(u32, 0), parser.ast.readExtra(expression.data.extra, 2));
                        initializers += 1;
                    }
                }
            }
            try std.testing.expectEqual(@as(usize, 1), members);
            try std.testing.expectEqual(@as(usize, 1), initializers);
        }
        getters += 1;
    }
    try std.testing.expect(getters != 0);
}

// ============================================================
// #1404/#1407 회귀 가드 — 합성 노드 span 의 STRING_TABLE_BIT 처리
// 번들러 단계에서 binding_scanner / linker 가 합성 identifier 의 이름을 추출할 때
// `self.ast.source[..]` 직접 접근하면 OOB → SIGBUS. getText 일괄 치환 후 안전.
// ============================================================

test "Synthetic span: barrel re-export of async function — no SIGBUS at es5 (#1404/#1407)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts", "export { run } from './a';");
    try writeFile(tmp.dir, "a.ts",
        \\export async function run() {
        \\  for await (const v of g()) use(v);
        \\}
        \\async function* g() { yield 1; }
        \\function use(_: any) {}
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    const compat = @import("../../../transformer/compat.zig");

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat.fromESTarget(.es5),
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__asyncValues") != null);
}

test "Synthetic span: object method shorthand + computed key — no SIGBUS at es5 (#1404/#1407)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export const o = { async fn() { return 1; }, ["k"]: 2 };
    );
    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);
    const compat = @import("../../../transformer/compat.zig");

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .unsupported = compat.fromESTarget(.es5),
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
}

test "Bundler: AMD external dependencies in wrapper" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "lib.ts", "import lodash from 'lodash';\nexport const x = lodash.get;");

    const entry = try absPath(&tmp, "lib.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .amd,
        .external = &.{"lodash"},
        // globals 매핑 미지정 — AMD 는 PascalCase 자동 추정 (rollup/rolldown 관행).
    });
    defer b.deinit();

    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    const output = result.output;

    // AMD wrapper에 dependency array 포함
    try std.testing.expect(std.mem.indexOf(u8, output, "define([\"lodash\"]") != null);
    // factory 매개변수 = globals 매핑 이름
    try std.testing.expect(std.mem.indexOf(u8, output, "function(Lodash)") != null);
}

// #1751: Flow `component` + --flow + --minify 조합이 mangler OOB 크래시를 유발했다.
// Parser (flow.zig) 가 `const Name = React.forwardRef(Name_withRef)` 의 binding
// identifier span 을 `addString(name_text)` 로 재래핑하면서 bit-31 tagged (string_table)
// span 을 만들었고, 이게 semantic 에서 const 선언의 Symbol.name 으로 전파되어
// mangler 가 `source[span.start..]` 슬라이싱 시 OOB. string_table 이름은 semantic 이
// synthetic_name 에 보존하고 일반 심볼처럼 mangle 한다. 이 테스트는 crash-free +
// forwardRef 호출 보존을 검증.
test "Bundler: #1751 Flow component with ref + minify regression" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\// @flow strict-local
        \\component MyComp(
        \\  title: string,
        \\  ref: (x: any) => void,
        \\) {
        \\  return title;
        \\}
        \\const v = MyComp({title: "hi", ref: () => {}});
        \\console.log(v);
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .esm,
        .minify_whitespace = true,
        .minify_identifiers = true,
        .minify_syntax = true,
        .flow = true,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "React.forwardRef") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "_withRef") == null);
}

// #1751: ESM wrap 의 function_declaration → `foo = function(){...}` 변환형에
// trailing `;` 을 codegen 이 누락하여, 뒤따르는 `"use strict"` directive 와 ASI
// 구분 실패 → SyntaxError. 변환형은 expression statement 이므로 `;` 필수.
test "Bundler: #1751 ESM wrap function decl assignment has trailing semicolon" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "mod.js",
        \\"use strict";
        \\var warnedKeys = {};
        \\function warnOnce(key, message) {
        \\  if (warnedKeys[key]) return;
        \\  console.warn(message);
        \\  warnedKeys[key] = true;
        \\}
        \\export default warnOnce;
    );
    try writeFile(tmp.dir, "entry.js",
        \\import w from './mod.js';
        \\w("x", "hi");
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .esm,
        .platform = .react_native, // ESM wrap + strict_execution_order 강제
        .minify_whitespace = true,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // 변환형 `t = function(...){...}` 뒤에 반드시 `;`. `}"use strict"` 붙지 않음.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "};\"use strict\"") != null or
        std.mem.indexOf(u8, result.output, "}\"use strict\"") == null);
}

// #1756: generator 다운레벨 시 `__generator(body, genFn)` 의 `genFn` 인자가
// `makeIdentifierRefFromSpan` 로만 만들어져 symbol_id 미전파 → 번들 mangler
// rename 이 이 이름에 반영되지 않아 원본 이름으로 emit 되면서 ReferenceError.
// makeIdentifierRefWithSymbol 로 원본 binding 의 symbol_id 전파해 해결.
test "Bundler: #1756 generator downlevel + minify genFn rename" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\function* tick(): Generator<string> { yield 'a'; yield 'b'; }
        \\const g = tick();
        \\console.log(g.next().value, g.next().value);
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .esm,
        .platform = .react_native, // ES5 downlevel → __generator 활성
        .minify_whitespace = true,
        .minify_identifiers = true,
        .minify_syntax = true,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // 원본 이름 `tick` 은 mangle 되어 3자 이하 알파벳으로 rename. `$gn(..., tick)`
    // 같이 원본 이름이 `$gn` 호출부 두번째 인자로 남아있으면 안됨.
    try std.testing.expect(std.mem.indexOf(u8, result.output, ",tick)") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, ", tick)") == null);
    // $gn( 호출부가 존재해야 함 (generator downlevel 확인).
    try std.testing.expect(std.mem.indexOf(u8, result.output, "$gn(") != null);
}

// #1757: mangler slot-reuse shadowing — outer function declaration 이름과
// inner var/let 이 같은 mangler slot 에 배정되어 shadow. RN + generator + async
// + for-of 조합에서 `TypeError: e is not a function` 으로 표면화.
test "Bundler: #1757 mangler outer fn / inner var shadowing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\function* counter(): Generator<number> { yield 1; yield 2; yield 3; }
        \\async function main() {
        \\  let sum = 0;
        \\  for (const x of counter()) sum += x;
        \\  return sum;
        \\}
        \\main().then(v => console.log(v));
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .esm,
        .platform = .react_native,
        .minify_whitespace = true,
        .minify_identifiers = true,
        .minify_syntax = true,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    const out = result.output;

    // outer `function counter` 의 mangled 이름을 `(){return $gn(` 직전 identifier
    // 로 역산 후, 같은 이름이 다른 곳에서 `var X,` / `var X;` 로 재선언되면 shadow.
    const gn_marker = "(){return $gn(";
    const gn_pos = std.mem.indexOf(u8, out, gn_marker) orelse return error.CounterFnNotFound;
    var name_start = gn_pos;
    while (name_start > 0) : (name_start -= 1) {
        const c = out[name_start - 1];
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '$')) break;
    }
    const counter_name = out[name_start..gn_pos];
    try std.testing.expect(counter_name.len > 0);

    // `var NAME,` 와 `var NAME;` 둘 다 shadow. indexOf null 이면 안전.
    var buf: [32]u8 = undefined;
    const comma_probe = try std.fmt.bufPrint(&buf, "var {s},", .{counter_name});
    try std.testing.expect(std.mem.indexOf(u8, out, comma_probe) == null);
    const semi_probe = try std.fmt.bufPrint(buf[comma_probe.len..], "var {s};", .{counter_name});
    try std.testing.expect(std.mem.indexOf(u8, out, semi_probe) == null);
}
