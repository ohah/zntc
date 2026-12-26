const std = @import("std");
const Bundler = @import("../../composition.zig").Bundler;
const types = @import("../../domain/types.zig");
const emitter = @import("../../domain/emission/emitter.zig");
const ResolveCache = @import("../../domain/dependency/resolve_cache.zig").ResolveCache;
const ModuleGraph = @import("../../domain/graph/graph.zig").ModuleGraph;
const CompiledOutputCache = @import("../../domain/cache/compiled_cache.zig").CompiledOutputCache;
const test_helpers = @import("../test_helpers.zig");
const writeFile = test_helpers.writeFile;
const absPath = test_helpers.absPath;
const compat_mod = @import("../../../transformer/compat.zig");

fn expectPublicCallableGetter(source: []const u8, public_key: []const u8, function_only: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try @import("../../../lexer/scanner.zig").Scanner.init(a, source);
    var parser = @import("../../../parser/parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(".mjs");
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    const reachable = try @import("../../../parser/ast_walk.zig").collectReachableNodeIndicesFrom(a, &parser.ast, root);
    var getters: usize = 0;
    for (reachable) |raw| {
        const node = parser.ast.nodes.items[raw];
        if (node.tag != .object_property or node.data.binary.right.isNone()) continue;
        const key = (try parser.ast.staticKeyName(a, node.data.binary.left)) orelse continue;
        if (!std.mem.eql(u8, key, public_key)) continue;
        const value = parser.ast.getNode(node.data.binary.right);
        if (function_only) {
            try std.testing.expectEqual(@TypeOf(value.tag).function_expression, value.tag);
        } else {
            try std.testing.expect(value.tag == .function_expression or value.tag == .arrow_function_expression);
        }
        getters += 1;
    }
    try std.testing.expect(getters != 0);
}

// ============================================================
// Default export advanced patterns (Rollup/Rolldown 참고)
// ============================================================

test "Default: export default class" {
    // Rollup default-export-class: 클래스를 default export
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import MyClass from './myclass';
        \\const inst = new MyClass();
        \\console.log(inst.name);
    );
    try writeFile(tmp.dir, "myclass.ts",
        \\export default class MyClass {
        \\  name = 'hello';
        \\}
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "class MyClass") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "new MyClass") != null);
}

test "Default: RN anonymous export default class lowers with synthetic binding" {
    // react-native-root-siblings 의 `export default class extends Component` 처럼
    // 클래스명이 없는 default class 패턴. RN/Hermes preset 은 class 를 ES5 로 낮추므로
    // outer var declarator 에도 `_Class` binding 이 실제로 존재해야 한다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\import StaticContainer from './StaticContainer';
        \\const inst = new StaticContainer();
        \\console.log(inst.value());
    );
    try writeFile(tmp.dir, "Component.js",
        \\export class Component {}
    );
    try writeFile(tmp.dir, "StaticContainer.js",
        \\import { Component } from './Component';
        \\export default class extends Component {
        \\  extendsCheck() { return Component !== undefined; }
        \\  value() { return 'static-container'; }
        \\}
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
        .format = .iife,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "function _Class") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "return _Class") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "static-container") != null);
}

test "Default: export default arrow function" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import multiply from './math';
        \\console.log(multiply(3, 4));
    );
    try writeFile(tmp.dir, "math.ts",
        \\export default (a: number, b: number) => a * b;
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "a * b") != null);
}

test "Default: re-export default from another module" {
    // Rolldown: export { default } from './mod'
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import val from './proxy';
        \\console.log(val);
    );
    try writeFile(tmp.dir, "proxy.ts", "export { default } from './real';");
    try writeFile(tmp.dir, "real.ts", "export default 'real-value';");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"real-value\"") != null);
}

test "Default: barrel re-export default chain preserves bindings (#1321)" {
    // #1321: `import X from './x'; export default X; export { Y };` 패턴에서
    // binding_scanner가 X, Y 모두 local_name="default"로 .re_export 분류 →
    // esm_wrap이 local_name=="default"만 보고 현재 모듈의 _default$N에 잘못 연결.
    // react-native-svg에서 `default`와 `Shape`가 같은 _default$N을 참조하는 회귀.
    // Phase 3a(#1328): has_local_default_binding 플래그가 barrel `export { X }` 케이스에
    // false를 유지하므로 _default 단축 경로에 들어가지 않는다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import Svg, { Shape, Path } from './index';
        \\console.log(new Svg().kind, new Shape().kind, new Path().kind);
        \\const barrel = require('./index');
        \\console.log(barrel.default === Svg, barrel.Shape === Shape, barrel.Path === Path);
    );
    try writeFile(tmp.dir, "index.ts",
        \\export * from './barrel';
        \\export { default } from './barrel';
    );
    try writeFile(tmp.dir, "barrel.ts",
        \\import Svg from './Svg';
        \\import Shape from './Shape';
        \\import Path from './Path';
        \\export default Svg;
        \\export { Shape, Path };
    );
    try writeFile(tmp.dir, "Svg.ts", "export default class Svg { kind = 'Svg'; }");
    try writeFile(tmp.dir, "Shape.ts", "export default class Shape { kind = 'Shape'; }");
    try writeFile(tmp.dir, "Path.ts", "export default class Path { kind = 'Path'; }");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try test_helpers.expectOutputRuntime(result.output, "Svg Shape Path\ntrue true true\n");
}

test "Default: export { X as default } where X is default-import (#1321 edge)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import V from './barrel';
        \\console.log(V.tag);
    );
    try writeFile(tmp.dir, "barrel.ts",
        \\import Real from './real';
        \\export { Real as default };
    );
    try writeFile(tmp.dir, "real.ts", "export default { tag: 'REAL' };");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"REAL\"") != null);
}

test "Default: default-import barrel getter uses local binding for wrapped CJS" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import { listenToKeyboardEvents } from './index';
        \\console.log(listenToKeyboardEvents());
    );
    try writeFile(tmp.dir, "index.ts",
        \\import listenToKeyboardEvents from './hoc.cjs';
        \\export { listenToKeyboardEvents };
    );
    try writeFile(tmp.dir, "hoc.cjs",
        \\module.exports = function listen() { return 'ok'; };
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
        .dev_mode = true,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "return default") == null);
    // #4630: arrow 미지원 선언 시 getter 가 function expression.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "return listenToKeyboardEvents") != null);
}

test "Default: mixed default + named imports re-exported from single source (#1321 edge)" {
    // `import X, { Y } from './a'; export default X; export { Y };`
    // X는 .re_export + has_local_default_binding=true → _default 단축 경로 OK.
    // Y는 .re_export + has_local_default_binding=false → 체인 resolve.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import D, { named } from './barrel';
        \\console.log(D, named, require('./barrel').named);
    );
    try writeFile(tmp.dir, "barrel.ts",
        \\import Def, { named } from './src';
        \\export default Def;
        \\export { named };
    );
    try writeFile(tmp.dir, "src.ts",
        \\export default 'DEFVAL';
        \\export const named = 'NAMEDVAL';
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"DEFVAL\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"NAMEDVAL\"") != null);
    // #4630: arrow 미지원 선언 시 getter 가 function expression.
    try expectPublicCallableGetter(result.output, "named", true);
    try expectDefaultRuntimeOutput(result.output, "DEFVAL NAMEDVAL NAMEDVAL\n");
}

test "Default: named re-export of default literal emits safe getter" {
    // uuid/dist/esm-browser 패턴:
    // `export { default as MAX } from './max.js'` 에서 source default가
    // literal이면 getter 값 위치에 예약어 `default`를 그대로 쓰면 Hermes가
    // SyntaxError로 거부한다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import { MAX } from './index';
        \\console.log(MAX === require('./index').MAX);
    );
    try writeFile(tmp.dir, "index.ts", "export { default as MAX } from './max';");
    try writeFile(tmp.dir, "max.ts", "export default 'ffffffff-ffff-ffff-ffff-ffffffffffff';");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "return default;") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "MAX") != null);
    try expectDefaultRuntimeOutput(result.output, "true\n");
}

test "Default: namespace use does not emit dangling default re-export getter" {
    // uuid/dist/esm-browser 패턴의 namespace 사용:
    // entry가 `uuid.v4()`만 쓰면 tree-shaker가 다른 default re-export source를
    // 제외할 수 있다. 이때 barrel의 getter가 빠진 source의 `default`를 그대로
    // 반환하면 Hermes release parse 단계에서 `return default;`가 된다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\import * as uuid from './index.js';
        \\console.log(uuid.v4());
    );
    try writeFile(tmp.dir, "index.js",
        \\export { default as MAX } from './max.js';
        \\export { default as NIL } from './nil.js';
        \\export { default as v4 } from './v4.js';
    );
    try writeFile(tmp.dir, "max.js", "export default 'ffffffff-ffff-ffff-ffff-ffffffffffff';");
    try writeFile(tmp.dir, "nil.js", "export default '00000000-0000-0000-0000-000000000000';");
    try writeFile(tmp.dir, "v4.js", "export default function v4() { return 'v4'; }");

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
        .configurable_exports = true,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "return default;") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "v4") != null);
}

test "Default: Platform.js 패턴 — export default X where X is default-import (#1328)" {
    // RN Platform.js 회귀: `import Platform from './Platform.ios'; export default Platform;`
    // binding_scanner가 .re_export로 분류하지만 codegen은 `_default = Platform` emit함.
    // Phase 3a의 has_local_default_binding=true가 symbol table에 _default 등록 →
    // esm_wrap이 `return _default$N;` 올바른 코드 생성. 기존 버그에선 `return default;`
    // (reserved keyword) SyntaxError 발생.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import P from './Platform';
        \\console.log(P.os);
    );
    try writeFile(tmp.dir, "Platform.ts",
        \\import Impl from './Platform.ios';
        \\export default Impl;
    );
    try writeFile(tmp.dir, "Platform.ios.ts", "export default { os: 'ios' };");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .react_native,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"ios\"") != null);
    // getter가 예약어 `default`를 identifier로 참조하면 안 됨
    try std.testing.expect(std.mem.indexOf(u8, result.output, "return default;") == null);
}

test "Default: default export with same-name local variable" {
    // Rollup default-identifier-deshadowing
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import foo from './mod';
        \\console.log(foo);
    );
    try writeFile(tmp.dir, "mod.ts",
        \\const foo = 'local';
        \\export default function foo2() { return foo; }
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"local\"") != null);
}

test "Default: multiple modules with default exports" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import a from './a';
        \\import b from './b';
        \\import c from './c';
        \\console.log(a, b, c);
    );
    try writeFile(tmp.dir, "a.ts", "export default 'alpha';");
    try writeFile(tmp.dir, "b.ts", "export default 'beta';");
    try writeFile(tmp.dir, "c.ts", "export default 'gamma';");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"alpha\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"beta\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"gamma\"") != null);
}

// ============================================================
// Deconflicting advanced patterns (Rollup/Rolldown 참고)
// ============================================================

test "Deconflict: exported function name clashes with import" {
    // 두 모듈이 같은 이름의 함수를 export
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import { render } from './a';
        \\import { render as renderB } from './b';
        \\render();
        \\renderB();
    );
    try writeFile(tmp.dir, "a.ts", "export function render() { console.log('a'); }");
    try writeFile(tmp.dir, "b.ts", "export function render() { console.log('b'); }");

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // 두 render가 충돌 → 하나는 리네임
    try std.testing.expect(std.mem.indexOf(u8, result.output, "render$") != null or
        std.mem.indexOf(u8, result.output, "function render") != null);
}

test "Deconflict: class name collision across modules" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import './models/user';
        \\import './models/admin';
        \\class Model { type = 'base'; }
        \\console.log(new Model());
    );
    try writeFile(tmp.dir, "models/user.ts",
        \\class Model { type = 'user'; }
        \\console.log(new Model());
    );
    try writeFile(tmp.dir, "models/admin.ts",
        \\class Model { type = 'admin'; }
        \\console.log(new Model());
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // 3개 Model 클래스 → 리네임 발생
    try std.testing.expect(std.mem.indexOf(u8, result.output, "Model$") != null);
}

test "Deconflict: variable shadows built-in name" {
    // 모듈에서 console, Math 등과 같은 이름 사용
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import './a';
        \\const log = 'entry-log';
        \\console.log(log);
    );
    try writeFile(tmp.dir, "a.ts",
        \\const log = 'a-log';
        \\console.log(log);
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // log가 충돌 → 리네임
    try std.testing.expect(std.mem.indexOf(u8, result.output, "log$") != null);
}

// ============================================================
// Assignment patterns (Rollup 참고)
// ============================================================

test "Assignment: export var reassignment" {
    // Rollup assignment-to-exports
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import { counter, increment } from './counter';
        \\console.log(counter);
        \\increment();
    );
    try writeFile(tmp.dir, "counter.ts",
        \\export let counter = 0;
        \\export function increment() { counter++; }
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "let counter = 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "function increment") != null);
}

test "Assignment: export const with complex initializer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import { config } from './setup';
        \\console.log(config);
    );
    try writeFile(tmp.dir, "setup.ts",
        \\const env = 'production';
        \\export const config = {
        \\  env,
        \\  debug: env !== 'production',
        \\  version: '1.0.' + String(42),
        \\};
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"production\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "String(42)") != null);
}

// ============================================================
// TypeScript advanced patterns
// ============================================================

test "TypeScript: namespace with export" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import { Colors } from './colors';
        \\console.log(Colors.Red);
    );
    try writeFile(tmp.dir, "colors.ts",
        \\export namespace Colors {
        \\  export const Red = '#ff0000';
        \\  export const Blue = '#0000ff';
        \\}
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "Colors") != null);
    // namespace 내부 export는 top-level semantic symbol이 없어도 scanner local_name으로
    // export getter를 구성해야 한다 (#2039).
    try std.testing.expect(std.mem.indexOf(u8, result.output, "Red") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "#ff0000") != null);
}

test "TypeScript: abstract class bundling" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import { Dog } from './dog';
        \\const d = new Dog('Rex');
        \\console.log(d.speak());
    );
    try writeFile(tmp.dir, "dog.ts",
        \\import { Animal } from './animal';
        \\export class Dog extends Animal {
        \\  speak(): string { return this.name + ' barks'; }
        \\}
    );
    try writeFile(tmp.dir, "animal.ts",
        \\export abstract class Animal {
        \\  constructor(public name: string) {}
        \\  abstract speak(): string;
        \\}
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // abstract 키워드 제거
    try std.testing.expect(std.mem.indexOf(u8, result.output, "abstract") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "class Animal") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "class Dog") != null);
}

test "TypeScript: const enum inlining" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import { Direction } from './direction';
        \\console.log(Direction.Up);
    );
    try writeFile(tmp.dir, "direction.ts",
        \\export const enum Direction {
        \\  Up,
        \\  Down,
        \\  Left,
        \\  Right,
        \\}
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
}

test "TypeScript: string enum across modules" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import { Status } from './status';
        \\console.log(Status.Active);
    );
    try writeFile(tmp.dir, "status.ts",
        \\export enum Status {
        \\  Active = 'ACTIVE',
        \\  Inactive = 'INACTIVE',
        \\  Pending = 'PENDING',
        \\}
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"ACTIVE\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "Status") != null);
}

test "TypeScript: multiple interfaces stripped clean" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import { Logger } from './logger';
        \\const l = new Logger();
        \\l.log('test');
    );
    try writeFile(tmp.dir, "logger.ts",
        \\interface LogLevel { level: string; }
        \\interface LogConfig extends LogLevel { prefix: string; }
        \\type LogFn = (msg: string) => void;
        \\export class Logger {
        \\  log(msg: string) { console.log(msg); }
        \\}
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "interface") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "class Logger") != null);
}

// ============================================================
// Circular dependency advanced (SWC/Rolldown 참고)
// ============================================================

test "Circular: four module cycle (A→B→C→D→A)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './b';\nconsole.log('A');");
    try writeFile(tmp.dir, "b.ts", "import './c';\nconsole.log('B');");
    try writeFile(tmp.dir, "c.ts", "import './d';\nconsole.log('C');");
    try writeFile(tmp.dir, "d.ts", "import './a';\nconsole.log('D');");

    const entry = try absPath(&tmp, "a.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    var has_circular = false;
    for (result.getDiagnostics()) |d| {
        if (d.code == .circular_dependency) has_circular = true;
    }
    try std.testing.expect(has_circular);
    // 모든 모듈 포함
    for ([_][]const u8{ "\"A\"", "\"B\"", "\"C\"", "\"D\"" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, result.output, needle) != null);
    }
}

test "Circular: mutual import with re-exports" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import { combined } from './combiner';
        \\console.log(combined);
    );
    try writeFile(tmp.dir, "combiner.ts",
        \\import { foo } from './foo';
        \\import { bar } from './bar';
        \\export const combined = foo + bar;
    );
    try writeFile(tmp.dir, "foo.ts",
        \\import { bar } from './bar';
        \\export const foo = 'FOO';
    );
    try writeFile(tmp.dir, "bar.ts",
        \\import { foo } from './foo';
        \\export const bar = 'BAR';
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    // 순환이 있어도 번들은 생성됨
    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"FOO\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"BAR\"") != null);
}

test "Circular: entry depends on circular pair" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import './a';
        \\console.log('entry done');
    );
    try writeFile(tmp.dir, "a.ts",
        \\import './b';
        \\console.log('a');
    );
    try writeFile(tmp.dir, "b.ts",
        \\import './a';
        \\console.log('b');
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // entry가 마지막
    const entry_pos = std.mem.indexOf(u8, result.output, "\"entry done\"") orelse return error.TestUnexpectedResult;
    const a_pos = std.mem.indexOf(u8, result.output, "\"a\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(a_pos < entry_pos);
}

// ============================================================
// #1208: export default X where X is namespace import
// ============================================================

test "Default: export default from namespace import assigns ns var" {
    // `import * as X from './lib'; export default X;` 패턴.
    // ZNTC가 var X$N을 호이스팅하지만 값 할당이 누락되던 버그 회귀 방지.
    // Reanimated/GestureDetector가 `Reanimated.default.createAnimatedComponent`로
    // 접근할 때 default getter가 undefined 반환 → 드래그 동작 실패 (#1208).
    // A React Native bundle keeps the export as it is; ES5 gives it a checked variable.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import Animated from './mod';
        \\console.log(Animated.foo, require('./mod').default.foo);
    );
    try writeFile(tmp.dir, "mod.ts",
        \\import * as X from './lib';
        \\export default X;
    );
    try writeFile(tmp.dir, "lib.ts",
        \\export const foo = 'barvalue';
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    const compat = @import("../../../transformer/transformer.zig").TransformOptions.compat;
    {
        var native = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .platform = .react_native });
        defer native.deinit();
        const native_result = try native.bundle(std.testing.io);
        defer native_result.deinit(std.testing.allocator);
        try std.testing.expect(!native_result.hasErrors());
        try expectDefaultRuntimeOutput(native_result.output, "barvalue barvalue\n");
    }
    const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .browser, .format = .iife, .unsupported = compat.fromESTarget(.es5) };
    var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    var b = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // ns var 할당이 반드시 존재해야 한다. 공유 namespace preamble 경로에서는
    // 병렬 metadata 순서에 따라 var 이름이 X_ns 외의 `<import>_ns`가 될 수 있다.
    try std.testing.expect(std.mem.indexOf(u8, result.output, " = {get foo()") != null);
    const source_path = try absPath(&tmp, "mod.ts");
    defer std.testing.allocator.free(source_path);
    const source_module = graph.getModule(graph.path_to_module.get(source_path).?).?;
    const semantic = source_module.semantic.?;
    const source_ast = &source_module.ast.?;
    var facade_sid: ?u32 = null;
    for (source_module.export_bindings) |exported| {
        if (!std.mem.eql(u8, exported.exported_name, "default")) continue;
        try std.testing.expect(facade_sid == null);
        try std.testing.expectEqual(@TypeOf(exported.kind).local, exported.kind);
        // The module InitializeBinding producer materializes the original
        // facade and publishes an exact named alias to that physical local.
        try std.testing.expect(!exported.has_default_export_facade);
        const sid = source_module.exportBindingLocalNodeSemanticIndex(exported) orelse return error.MissingDefaultFacadeIdentity;
        try std.testing.expectEqual(@as(?u32, sid), source_module.exportBindingSemanticIndex(exported));
        const local = exported.local_symbol_node orelse return error.MissingDefaultFacadeRead;
        try std.testing.expectEqual(@TypeOf(source_ast.getNode(local).tag).identifier_reference, source_ast.getNode(local).tag);
        const declaration = exported.source_export_node orelse return error.MissingDefaultFacadeExport;
        const specifier = exported.source_specifier_node orelse return error.MissingDefaultFacadeSpecifier;
        const export_node = source_ast.getNode(declaration);
        try std.testing.expectEqual(@TypeOf(export_node.tag).export_named_declaration, export_node.tag);
        try std.testing.expect(source_ast.readExtraNode(export_node.data.extra, 0).isNone());
        try std.testing.expect(source_ast.readExtraNode(export_node.data.extra, 3).isNone());
        const start = source_ast.readExtra(export_node.data.extra, 1);
        try std.testing.expectEqual(@as(u32, 1), source_ast.readExtra(export_node.data.extra, 2));
        try std.testing.expectEqual(specifier, source_ast.readExtraNode(start, 0));
        const alias = source_ast.getNode(specifier);
        try std.testing.expectEqual(@TypeOf(alias.tag).export_specifier, alias.tag);
        try std.testing.expectEqual(local, alias.data.binary.left);
        const key = try source_ast.staticKeyName(source_module.parse_arena.?.allocator(), alias.data.binary.right) orelse return error.MissingDefaultFacadePublicKey;
        try std.testing.expectEqualStrings("default", key);
        try std.testing.expect(semantic.symbols.items[sid].decl_flags.is_default_export);
        try std.testing.expect(@import("../../../semantic/lexical_initialization.zig").validatePair(semantic.symbols.items, semantic.scopes, sid));
        facade_sid = sid;
    }
    try std.testing.expect(facade_sid != null);
    const library_path = try absPath(&tmp, "lib.ts");
    defer std.testing.allocator.free(library_path);
    var namespaces: usize = 0;
    for (source_module.import_bindings) |binding| {
        if (binding.kind != .namespace) continue;
        const local = try source_module.checkedSourceImportLocalSymbol(binding);
        const checked = try source_module.checkedImportBindingIdentity(binding);
        try std.testing.expect(local.eql(checked.symbol));
        try std.testing.expect(local.semanticIndex() != facade_sid);
        try std.testing.expectEqual(graph.path_to_module.get(library_path).?, source_module.import_records[binding.import_record_index].resolved);
        namespaces += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), namespaces);
    try expectPublicCallableGetter(result.output, "default", false);
    try expectDefaultRuntimeOutput(result.output, "barvalue barvalue\n");
}

test "Default: export default namespace — IIFE bundle resolves member access" {
    // default getter에서 반환된 namespace object의 member access가 올바르게 값을 반환해야.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import Pkg from './mod';
        \\console.log(Pkg.answer);
    );
    try writeFile(tmp.dir, "mod.ts",
        \\import * as Stuff from './lib';
        \\export default Stuff;
    );
    try writeFile(tmp.dir, "lib.ts",
        \\export const answer = 42;
        \\export const other = 'skip';
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // answer가 번들에 포함되어야 (trees-haker가 default 경유 namespace 접근도 보존)
    try std.testing.expect(std.mem.indexOf(u8, result.output, "answer") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "42") != null);
}

test "Default: shared namespace preamble has no runtime helper overhead (#1940)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\import Pkg from './mod.js';
        \\console.log(Pkg.foo, Object.keys(Pkg).join());
    );
    try writeFile(tmp.dir, "mod.js",
        \\import * as X from './lib.js';
        \\export default X;
    );
    try writeFile(tmp.dir, "lib.js",
        \\export const foo = 1;
        \\export const bar = 2;
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .esm,
        .platform = .node,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // Namespace keys are sorted (#5633): `bar` comes before `foo`.
    try std.testing.expect(std.mem.startsWith(u8, result.output, "var lib_ns = {get bar()"));
    try std.testing.expect(std.mem.count(u8, result.output, "var lib_ns = {get bar()") == 1);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "Object.keys(lib_ns)") != null);
    try expectDefaultRuntimeOutput(result.output, "1 bar,foo\n");
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__export") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__defProp") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "__esm") == null);
}

test "Default: shared namespace preamble restored from compiled cache hit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "core.js",
        \\export const a = "a";
        \\export const b = "b";
    );
    try writeFile(tmp.dir, "userA.js",
        \\import * as Core from './core.js';
        \\export const fa = () => Object.keys(Core).join(",");
    );
    try writeFile(tmp.dir, "userB.js",
        \\import * as Core from './core.js';
        \\export const fb = () => Object.keys(Core).join(",");
    );
    try writeFile(tmp.dir, "entry.js",
        \\import { fa } from './userA.js';
        \\import { fb } from './userB.js';
        \\console.log(fa() + "/" + fb());
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var cache = CompiledOutputCache.init(std.testing.allocator);
    defer cache.deinit();

    {
        var b = Bundler.init(std.testing.allocator, .{
            .entry_points = &.{entry},
            .compiled_cache = &cache,
        });
        defer b.deinit();
        const result = try b.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
    }
    _ = cache.takeStats();

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .compiled_cache = &cache,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(cache.hits >= 1);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "var core_ns = {get a()") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "var core_ns = {get a()"));
}

test "Default: regular export default identifier still self-ref (no regression)" {
    // namespace가 아닌 일반 identifier는 self-ref 최적화가 그대로 유지되어야 함.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import x from './mod';
        \\console.log(x);
    );
    try writeFile(tmp.dir, "mod.ts",
        \\const value = 'hello';
        \\export default value;
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // regular default는 _ns suffix 없어야 — self-ref 최적화 유지
    try std.testing.expect(std.mem.indexOf(u8, result.output, "value_ns") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "value = value") == null);
}

test "Default: unresolved global identifier is snapshotted at export evaluation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import value from './mod';
        \\console.log(value);
    );
    try writeFile(tmp.dir, "mod.ts",
        \\globalThis.snapshotValue = 7;
        \\export default snapshotValue;
        \\globalThis.snapshotValue = 9;
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "_default = snapshotValue") != null);
}

test "Deconflict: rest parameter shadows renamed function (#1457)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js",
        \\import { t as ignore } from "./shadow.js";
        \\import { t as fn } from "./pipe.js";
        \\globalThis.__out = [ignore, fn(99, 10, 20, 30)];
    );
    try writeFile(tmp.dir, "shadow.js", "export const t = \"x\";");
    try writeFile(tmp.dir, "pipe.js",
        \\export function t(e, ...t) {
        \\  return [e, t.length, t.map((x) => x * 2)];
        \\}
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());

    const fn_marker = "function ";
    const fn_start = std.mem.indexOf(u8, result.output, fn_marker) orelse return error.TestUnexpectedResult;
    const name_start = fn_start + fn_marker.len;
    const paren = std.mem.indexOfScalarPos(u8, result.output, name_start, '(') orelse return error.TestUnexpectedResult;
    const fn_name = result.output[name_start..paren];
    // pipe.js의 함수 t는 shadow.js의 t와 충돌해 rename된다.
    try std.testing.expect(!std.mem.eql(u8, fn_name, "t"));

    const length_ref = try std.fmt.allocPrint(std.testing.allocator, "{s}.length", .{fn_name});
    defer std.testing.allocator.free(length_ref);
    const map_ref = try std.fmt.allocPrint(std.testing.allocator, "{s}.map", .{fn_name});
    defer std.testing.allocator.free(map_ref);
    // 함수 내부의 rest 파라미터 `t`가 renamed 함수명으로 잘못 rewrite되면 안 된다.
    try std.testing.expect(std.mem.indexOf(u8, result.output, length_ref) == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, map_ref) == null);
}

// ============================================================
// `_default` 중복 심볼 방지 (#1598)
// ============================================================
// semantic analyzer의 visitExportDefaultDeclaration이 `_default` facade 심볼을
// scope_maps[0]에 등록함. 그 뒤 populateSyntheticSymbols가 별도로 extend하면
// 동일 이름이 중복 등록되어 collectModuleNames 충돌 처리가 `_default$1` 접미사를
// 붙인다. populateSyntheticSymbols는 기존 심볼을 재사용해야 한다.

test "Default: single inline default export has no `_default$N` suffix (#1598)" {
    // minify_identifiers 없이 번들하면 canonical_name이 `_default`가 되어야 하며
    // `_default$1` 같은 충돌 회피 이름이 생기면 안 된다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import helper from './helper';
        \\console.log(helper.x);
    );
    try writeFile(tmp.dir, "helper.ts",
        \\export default { x: 42 };
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // `_default$` 접미사가 있으면 중복 등록 버그 재발
    try std.testing.expect(std.mem.indexOf(u8, result.output, "_default$") == null);
    // `_default` 이름 자체는 존재해야 함 (정의 + 참조)
    try std.testing.expect(std.mem.indexOf(u8, result.output, "_default") != null);
    // 값 보존
    try std.testing.expect(std.mem.indexOf(u8, result.output, "42") != null);
}

test "Default: multiple module inline default exports collide cleanly (#1598)" {
    // 두 모듈 각자 `export default` — $1, $2 정상 접미사. 이전엔 단일 모듈에도
    // $1이 붙는 버그가 있었지만, 이 테스트는 "정상 충돌 경로"가 여전히 동작함을 가드.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import a from './a';
        \\import b from './b';
        \\console.log(a.x + b.y);
    );
    try writeFile(tmp.dir, "a.ts",
        \\export default { x: 10 };
    );
    try writeFile(tmp.dir, "b.ts",
        \\export default { y: 20 };
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var bun = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer bun.deinit();
    const result = try bun.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // 실행 결과 보존
    try std.testing.expect(std.mem.indexOf(u8, result.output, "10") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "20") != null);
}

test "Default: named `export default function` has no `_default` (#1598)" {
    // inner가 named function — `_default` facade는 생성되지 않아야 한다
    // (binding_scanner의 hasSyntheticDefault 조건에 해당 안 됨).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\import greet from './lib';
        \\console.log(greet('world'));
    );
    try writeFile(tmp.dir, "lib.ts",
        \\export default function hello(name) { return 'Hello ' + name; }
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // named function의 default export는 `_default`라는 이름을 만들지 않아야 함
    try std.testing.expect(std.mem.indexOf(u8, result.output, "_default") == null);
    // 실행 결과 보존
    try std.testing.expect(std.mem.indexOf(u8, result.output, "Hello") != null);
}

// ============================================================
// Runtime helper canonical name 안정성 — `__extends`, `__classCallCheck`
// 등 ZNTC runtime helper module symbol 은 multi-consumer 환경에서도 단일
// canonical name 을 유지해야 함. resolveNestedShadowConflicts 가 consumer
// 별로 helper 의 canonical_name 을 `$1`, `$2`... 로 덮어쓰면 마지막 rename 만
// declaration 으로 emit 되고 나머지는 `__extends$N is not defined` 런타임 에러
// (RN ExampleApp 회귀, es5-rn 통합 테스트).
// ============================================================

test "Runtime helper: 다수의 class extends consumer 가 있어도 __extends 단일 canonical 유지" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // class extends → ES5 lower 시 IIFE 내부에 `function __()` 등 helper-name 과
    // 충돌 가능한 nested binding 이 생긴다. resolveNestedShadowConflicts 가 매
    // consumer 마다 helper 의 canonical_name 을 `$1`, `$2` ... 로 덮어쓰면 마지막
    // rename 만 declaration 으로 emit 되고 나머지 consumer 의 `__extends$N(...)`
    // 호출은 ReferenceError (RN ExampleApp 회귀, es5-rn 통합 테스트).
    try writeFile(tmp.dir, "entry.ts",
        \\import { A } from './a';
        \\import { B } from './b';
        \\import { C } from './c';
        \\import { D } from './d';
        \\import { E } from './e';
        \\console.log(A, B, C, D, E);
    );
    try writeFile(tmp.dir, "a.ts",
        \\export class A extends Object {}
    );
    try writeFile(tmp.dir, "b.ts",
        \\export class B extends Array {}
    );
    try writeFile(tmp.dir, "c.ts",
        \\export class C extends Map {}
    );
    try writeFile(tmp.dir, "d.ts",
        \\export class D extends Set {}
    );
    try writeFile(tmp.dir, "e.ts",
        \\export class E extends WeakMap {}
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        // es5 target → class extends 가 `__extends(...)` 호출로 lower → runtime helper
        // import 가 매 consumer 모듈에 synthetic 으로 등록되어 회귀 재현.
        .unsupported = compat_mod.fromESTarget(.es5),
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());

    // `__extends$N` (N = 정수) suffix 형태 호출이 있으면 회귀.
    // helper 의 canonical_name 은 `__extends` (또는 단일 일관 이름) 여야 함.
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, result.output, i, "__extends$")) |pos| {
        const after = pos + "__extends$".len;
        if (after < result.output.len and std.ascii.isDigit(result.output[after])) {
            std.debug.print(
                "Found unresolved __extends${c} at byte {d} — runtime helper canonical_name leak\n",
                .{ result.output[after], pos },
            );
            return error.TestUnexpectedResult;
        }
        i = pos + 1;
    }
}

// ============================================================
// #4650 — ESM-wrap 된 모듈의 named-local `export default`
//
// `function foo(){}; export default foo` 는 두 경로가 **같은 이름**을 top-level 에 낸다.
//   1. `hoisted_stmts`      → `function foo(){}`   (선언 자체가 바인딩 생성)
//   2. `hoisted_var_names`  → `var foo;`           (export_default_declaration 이면 무조건)
// dedup 이 `hoisted_var_names` **내부만** 봐서 둘 사이 충돌을 못 잡았고, ESM 모듈
// 스코프에서 `Identifier 'foo' has already been declared` 로 파싱이 실패했다.
//
// ⚠️ 판정 주의: `var foo; function foo(){}` 는 **script 모드에선 합법**이다.
// 산출물을 `node --check x.js` 나 bun 의 `vm.SourceTextModule` 로 검사하면 통과한다 —
// 반드시 ESM 파서로 봐야 한다. 여기서는 문자열로 "같은 이름의 var 와 function 이
// 동시에 top-level 에 있는지" 를 직접 본다.
// ============================================================

/// 산출물 top-level 에 `var <name>;` (또는 `var <name>,`/`= `) 와 `function <name>(`
/// 가 **동시에** 있는지. ESM 모드 중복 선언의 문자열 판정.
fn hasVarAndFunctionOfSameName(output: []const u8, name: []const u8, alloc: std.mem.Allocator) !bool {
    const var_decl = try std.fmt.allocPrint(alloc, "var {s};", .{name});
    defer alloc.free(var_decl);
    const fn_decl = try std.fmt.allocPrint(alloc, "function {s}(", .{name});
    defer alloc.free(fn_decl);
    return std.mem.indexOf(u8, output, var_decl) != null and
        std.mem.indexOf(u8, output, fn_decl) != null;
}

test "#4650 named-local export default — var 와 function 이 중복 선언되지 않는다" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 동적 import 로 대상 모듈을 ESM-wrap 시킨다 (@mui/utils 의 clamp 와 같은 형태).
    try writeFile(tmp.dir, "entry.ts",
        \\export const go = () => import('./clamp');
    );
    try writeFile(tmp.dir, "clamp.ts",
        \\function clamp(val, min = 0, max = 10) {
        \\  return Math.max(min, Math.min(val, max));
        \\}
        \\export default clamp;
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(!try hasVarAndFunctionOfSameName(result.output, "clamp", std.testing.allocator));
    // 함수 선언 자체는 살아 있어야 한다 (제거로 "통과" 하면 안 된다).
    try std.testing.expect(std.mem.indexOf(u8, result.output, "function clamp(") != null);
}

test "#4650 선언이 export 뒤에 와도 동일 (함수 호이스팅)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export const go = () => import('./late');
    );
    try writeFile(tmp.dir, "late.ts",
        \\export default late;
        \\function late() { return 1; }
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    try std.testing.expect(!try hasVarAndFunctionOfSameName(result.output, "late", std.testing.allocator));
}

test "#4650 익명 default 는 synthetic var 를 그대로 유지 (#4573 anti-regression)" {
    // 익명 `export default function(){}` 은 참조할 이름이 없어 synthetic 바인딩이
    // **필요하다**. #4650 수정이 이걸 같이 없애면 `export { _default }` 가 미선언 참조가 된다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export const go = () => import('./anon');
    );
    try writeFile(tmp.dir, "anon.ts",
        \\export default function () { return 42; }
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // synthetic binding 이 선언돼 있어야 한다 — 이름은 metadata 소관이라 존재만 본다.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "42") != null);
}

test "#4650 class/const/let/import default 는 회귀 없음" {
    // 이 넷은 각자 hoisted_var_names 에 들어가 리스트 내부 dedup 이 이미 잡는다.
    // 수정이 이 경로를 건드리지 않았는지 확인.
    const bodies = [_][]const u8{
        "class Foo { m() { return 1; } }\nexport default Foo;",
        "const foo = 1;\nexport default foo;",
        "let foo = 1;\nexport default foo;",
    };
    for (bodies) |body| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "entry.ts",
            \\export const go = () => import('./t');
        );
        try writeFile(tmp.dir, "t.ts", body);

        const entry = try absPath(&tmp, "entry.ts");
        defer std.testing.allocator.free(entry);

        var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
        defer b.deinit();
        const result = try b.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
    }
}

// ============================================================
// `export default <전역>` — ESM export specifier 는 모듈 로컬 바인딩만 받는다
//
// `export default Math` 처럼 전역을 default 로 내보내면 entry-export 가
// `export { Math as default }` 를 내는데, ESM 에서 그 자리의 이름은 **이 모듈에 선언된
// 바인딩**이어야 한다 → `SyntaxError: Export 'Math' is not defined in module`.
// splitting 으로 그 모듈이 별도 청크가 될 때 드러난다(단일 번들은 다른 경로라 무사했다).
//
// 전역 참조는 `unresolved_references` 로 판정해 `var <syn> = <global>;` 를 깔고 그
// 식별자를 내보낸다 — CJS interop 이 쓰는 `materialize` 와 같은 기계다.
// ============================================================

test "export default 전역 참조 — splitting 에서 유효한 ESM 을 낸다" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export const go = () => import('./g');
    );
    try writeFile(tmp.dir, "g.ts",
        \\export default Math;
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .esm,
        .code_splitting = true,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());

    // 전역을 export specifier 자리에 그대로 두면 안 된다.
    const outs = result.outputs orelse return error.TestUnexpectedResult;
    var saw_materialize = false;
    for (outs) |o| {
        try std.testing.expect(std.mem.indexOf(u8, o.contents, "export { Math as default }") == null);
        try std.testing.expect(std.mem.indexOf(u8, o.contents, "export{Math as default}") == null);
        if (std.mem.indexOf(u8, o.contents, "= Math;") != null) saw_materialize = true;
    }
    // 값 자체는 살아 있어야 한다 — 제거로 "통과" 하면 안 된다.
    try std.testing.expect(saw_materialize);
}

test "export default 전역 참조 — 미선언 전역도 동일" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export const go = () => import('./g');
    );
    try writeFile(tmp.dir, "g.ts",
        \\export default someUndeclaredGlobal;
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .esm,
        .code_splitting = true,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    const outs = result.outputs orelse return error.TestUnexpectedResult;
    for (outs) |o| {
        try std.testing.expect(std.mem.indexOf(u8, o.contents, "someUndeclaredGlobal as default") == null);
    }
}

test "export default 로컬 바인딩은 materialize 하지 않는다 (anti-regression)" {
    // 로컬 심볼은 지금처럼 그대로 export 해야 한다 — 전역 판정이 과하게 걸리면 안 된다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.ts",
        \\export const go = () => import('./g');
    );
    try writeFile(tmp.dir, "g.ts",
        \\const localValue = 42;
        \\export default localValue;
    );

    const entry = try absPath(&tmp, "entry.ts");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .format = .esm,
        .code_splitting = true,
    });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    const outs = result.outputs orelse return error.TestUnexpectedResult;
    var saw_value = false;
    for (outs) |o| {
        if (std.mem.indexOf(u8, o.contents, "42") != null) saw_value = true;
    }
    try std.testing.expect(saw_value);
}

// #4804: 링크 뒤 AST 변형(상수 인라인)으로 재분석된 모듈이 합성 `_default` 리네임을 잃어,
// 두 모듈이 모두 `var _default` 를 내고 뒤 것이 앞 것을 덮었다. 조건 = 같은 모듈에 다른
// 리네임(`forEach$1`)도 있을 것 — 그래야 이관 목록이 비지 않아 원래 표가 교체된다.
test "Default: export default rename survives post-link resync (#4804)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "num.js", "export const LIMIT = 5;");
    try writeFile(tmp.dir, "utils.js",
        \\function forEach() { return "u"; }
        \\export default { forEach };
    );
    try writeFile(tmp.dir, "adapters.js",
        \\import { LIMIT } from './num.js';
        \\function forEach() { return "a"; }
        \\function getAdapter() { return forEach() + LIMIT; }
        \\export default { getAdapter };
    );
    try writeFile(tmp.dir, "entry.js",
        \\import utils from './utils.js';
        \\import adapters from './adapters.js';
        \\console.log(utils.forEach(), adapters.getAdapter());
    );

    const entry = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var b = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry} });
    defer b.deinit();
    const result = try b.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.hasErrors());
    // 두 default 객체가 서로 다른 이름이어야 한다.
    const first = std.mem.indexOf(u8, result.output, "var _default = ") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, result.output[first + 1 ..], "var _default = ") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "var _default$1 = ") != null);
}

fn expectDefaultRuntimeOutput(source: []const u8, expected: []const u8) !void {
    const execution = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "--input-type=module", "-e", source },
        .stdout_limit = .limited(16384),
        .stderr_limit = .limited(16384),
    });
    defer std.testing.allocator.free(execution.stdout);
    defer std.testing.allocator.free(execution.stderr);
    if (execution.stderr.len != 0) std.debug.print("default runtime stderr: {s}\n", .{execution.stderr});
    switch (execution.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqualStrings(expected, execution.stdout);
}

test "Default: named class declaration remains live through actual ES5 lowering" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.mjs", "import Value,{change}from'./value.mjs';console.log(new Value().run());change();console.log(new Value().run());");
    try writeFile(tmp.dir, "value.mjs", "export default class Value{run(){return 42;}}export function change(){Value=class{run(){return 43;}};}");
    const entry = try absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .platform = .react_native });
    defer bundler.deinit();
    const output = try bundler.bundle(std.testing.io);
    defer output.deinit(std.testing.allocator);
    try std.testing.expect(!output.hasErrors());
    try expectDefaultRuntimeOutput(output.output, "42\n43\n");
}

test "Default: facade-name import snapshots stay separate from lexical export admission" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "package.json", "{\"type\":\"module\"}");
    try writeFile(tmp.dir, "entry.mjs", "import{helper}from'./shared.mjs';import{value as _default,change}from'./dep.mjs';export default _default;export{change};globalThis.helper=helper;");
    try writeFile(tmp.dir, "second.mjs", "import{helper}from'./shared.mjs';globalThis.second=helper;");
    try writeFile(tmp.dir, "shared.mjs", "export function helper(){return 42;}");
    try writeFile(tmp.dir, "dep.mjs", "export let value=42;export function change(){value=43;}");
    const entry = try absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    const second = try absPath(&tmp, "second.mjs");
    defer std.testing.allocator.free(second);
    const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{ entry, second }, .platform = .react_native, .format = .esm, .code_splitting = true, .strict_execution_order = true, .entry_error_guard = true, .minify_identifiers = true, .minify_syntax = true, .minify_whitespace = true };
    var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
    defer bundler.deinit();
    const output = try bundler.bundle(std.testing.io);
    defer output.deinit(std.testing.allocator);
    try std.testing.expect(!output.hasErrors());
    const source_module = graph.getModule(graph.path_to_module.get(entry).?).?;
    const source_semantic = source_module.semantic.?;
    const source_ast = &source_module.ast.?;
    var snapshot_binding: ?@import("../../domain/symbol/binding_scanner.zig").ImportBinding = null;
    var live_binding: ?@import("../../domain/symbol/binding_scanner.zig").ImportBinding = null;
    const source_reachable = try @import("../../../parser/ast_walk.zig").collectReachableNodeIndicesFrom(source_module.parse_arena.?.allocator(), source_ast, source_ast.transformed_root.?);
    for (source_reachable) |raw| {
        const specifier = source_ast.nodes.items[raw];
        if (specifier.tag != .import_specifier or specifier.span.start & @import("../../../parser/ast.zig").Ast.STRING_TABLE_BIT != 0 or
            specifier.span.end <= specifier.span.start or specifier.span.end > source_ast.source.len) continue;
        const imported = try source_ast.staticKeyName(source_module.parse_arena.?.allocator(), specifier.data.binary.left) orelse continue;
        const snapshot = std.mem.eql(u8, imported, "value");
        const live = std.mem.eql(u8, imported, "change");
        if (!snapshot and !live) continue;
        var matches: usize = 0;
        for (source_module.import_bindings) |binding| {
            if (binding.source_local_symbol_node != specifier.data.binary.right) continue;
            const actual = try source_module.checkedSourceImportLocalSymbol(binding);
            const checked = try source_module.checkedImportBindingIdentity(binding);
            try std.testing.expect(actual.eql(checked.symbol));
            try std.testing.expectEqual(actual.semanticIndex(), source_semantic.symbol_ids[@backingInt(specifier.data.binary.right)]);
            if (snapshot) {
                try std.testing.expect(snapshot_binding == null);
                snapshot_binding = binding;
            } else {
                try std.testing.expect(live_binding == null);
                live_binding = binding;
            }
            matches += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), matches);
    }
    const snapshot = snapshot_binding orelse return error.MissingSnapshotSourceImport;
    const live = live_binding orelse return error.MissingLiveSourceImport;
    try std.testing.expect(snapshot.guarded_lazy_calls_lowered);
    try std.testing.expect(!live.guarded_lazy_calls_lowered);
    var live_aliases: usize = 0;
    for (source_module.export_bindings) |exported| {
        if (exported.has_default_export_facade) continue;
        const anchor = exported.local_symbol_node orelse continue;
        if (source_semantic.symbol_ids[@backingInt(anchor)] != live.local_symbol.semanticIndex()) continue;
        try std.testing.expectEqual(@TypeOf(source_module.ast.?.getNode(anchor).tag).identifier_reference, source_module.ast.?.getNode(anchor).tag);
        live_aliases += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), live_aliases);
    var guard_reads: usize = 0;
    for (source_module.import_bindings) |binding| {
        const target = binding.callsite_target orelse continue;
        if (target.role != .entry_guard) continue;
        try @import("../../domain/emission/runtime/runtime_callsite_targets.zig").validateTargetRole(&graph, target);
        const local = binding.local_symbol.semanticIndex().?;
        for (source_semantic.references) |reference| {
            if (@backingInt(reference.symbol_id) != local or !reference.flags.read) continue;
            try std.testing.expectEqual(@as(usize, 0), reference.scope_id.toIndex());
            guard_reads += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), guard_reads);
    for (output.outputs.?) |file| try writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
    const emitted = try absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(emitted);
    const script = try std.fmt.allocPrint(std.testing.allocator, "let reads=0;Object.defineProperty(globalThis,'ErrorUtils',{{configurable:true,get(){{reads++;return undefined;}}}});const ns=await import('file://{s}');console.log(ns.default);ns.change();console.log(ns.default);console.log(reads);", .{emitted});
    defer std.testing.allocator.free(script);
    const expected = try std.fmt.allocPrint(std.testing.allocator, "42\n42\n{d}\n", .{guard_reads + 1});
    defer std.testing.allocator.free(expected);
    try expectDefaultRuntimeOutput(script, expected);
}

const preservedPublicCases = [_]struct { name: []const u8, source: []const u8, read: []const u8 }{
    .{ .name = "anonymous-function", .source = "import{value}from'./dep.mjs';export default function(){return value()}", .read = "ns.default()" },
    .{ .name = "named-function", .source = "import{value}from'./dep.mjs';export default function read(){return value()}", .read = "ns.default()" },
    .{ .name = "arrow-expression", .source = "import{value}from'./dep.mjs';export default ()=>value()", .read = "ns.default()" },
    .{ .name = "class-expression", .source = "import{value}from'./dep.mjs';export default class{read(){return value()}}", .read = "new ns.default().read()" },
    .{ .name = "named-class", .source = "import{value}from'./dep.mjs';export default class Box{read(){return value()}}", .read = "new ns.default().read()" },
    .{ .name = "object-expression", .source = "import{value}from'./dep.mjs';export default {read(){return value()}}", .read = "ns.default.read()" },
    .{ .name = "live-alias", .source = "import{value}from'./dep.mjs';function read(){return value()}export{read as default}", .read = "ns.default()" },
    .{ .name = "reexport-default", .source = "export{value as default}from'./dep.mjs'", .read = "ns.default()" },
    .{ .name = "star-and-default", .source = "export*from'./dep.mjs';import{value}from'./dep.mjs';export default function(){return value()}", .read = "ns.default()+ns.value()-42" },
    .{ .name = "wrapper-name-alias", .source = "import{value}from'./dep.mjs';export{value as init_entry};export default function(){return value()}", .read = "ns.default()+ns.init_entry()-42" },
};

test "Default: preserved wrapped modules publish public exports and exact guard edges" {
    for (preservedPublicCases) |case| for ([_]bool{ false, true }) |minify| {
        errdefer std.debug.print("preserved public case {s} minify={}\n", .{ case.name, minify });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "package.json", "{\"type\":\"module\"}");
        try writeFile(tmp.dir, "entry.mjs", case.source);
        try writeFile(tmp.dir, "dep.mjs", "export function value(){return 42}");
        const entry = try absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .esm, .code_splitting = true, .preserve_modules = true, .strict_execution_order = true, .entry_error_guard = true, .minify_identifiers = minify, .minify_syntax = minify, .minify_whitespace = minify };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        // Source callsites own guard invocation. PM does not fabricate a
        // bootstrap artifact or reverse an entry dependency edge.
        try std.testing.expectEqual(@as(usize, 0), graph.entry_guard_invocations.items.len);
        const provider = graph.entry_guard_ast_provider orelse return error.TestUnexpectedResult;
        if (std.mem.eql(u8, case.name, "wrapper-name-alias")) {
            const source_module = graph.getModule(graph.path_to_module.get(entry).?).?;
            var originals: usize = 0;
            for (source_module.import_bindings) |binding| {
                if (binding.callsite_target != null or binding.is_helper) continue;
                originals += 1;
                try std.testing.expect(binding.guarded_eager_init_lowered);
                // Only evaluation is lowered. The original binding still owns
                // its canonical value rename and identifier-only export read.
                try std.testing.expect(!source_module.import_records[binding.import_record_index].callsite_lowered);
                const sid = binding.local_symbol.semanticIndex().?;
                for (source_module.export_bindings) |exported| {
                    if (exported.has_default_export_facade) continue;
                    const anchor = exported.local_symbol_node orelse continue;
                    try std.testing.expectEqual(@as(?u32, sid), source_module.semantic.?.symbol_ids[@backingInt(anchor)]);
                    try std.testing.expectEqual(@import("../../../parser/ast.zig").Node.Tag.identifier_reference, source_module.ast.?.getNode(anchor).tag);
                }
            }
            try std.testing.expectEqual(@as(usize, 1), originals);
            try std.testing.expect(!std.mem.eql(u8, source_module.getInitName(null).?, "init_entry"));
        }
        try std.testing.expect(provider.active);
        var guard_reads: usize = 0;
        var modules = graph.modules.iterator(0);
        while (modules.next()) |module| {
            const semantic = module.semantic orelse continue;
            var source_read_scopes: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer source_read_scopes.deinit(std.testing.allocator);
            var lazy_reads: usize = 0;
            for (module.import_bindings) |binding| {
                if (!binding.guarded_lazy_calls_lowered) continue;
                const local = binding.local_symbol.semanticIndex().?;
                for (semantic.references) |reference| {
                    if (@backingInt(reference.symbol_id) != local or !reference.isValueUse()) continue;
                    try source_read_scopes.put(std.testing.allocator, @backingInt(reference.scope_id), {});
                    lazy_reads += 1;
                }
            }
            var nested_guard_reads: usize = 0;
            var nested_init_reads: usize = 0;
            for (module.import_bindings) |binding| {
                const target = binding.callsite_target orelse continue;
                try @import("../../domain/emission/runtime/runtime_callsite_targets.zig").validateTargetRole(&graph, target);
                if (target.role != .entry_guard and target.role != .esm_init) continue;
                if (target.role == .entry_guard) try std.testing.expect(target.symbol.module == provider.module_index);
                const local = binding.local_symbol.semanticIndex() orelse return error.TestUnexpectedResult;
                for (semantic.references) |reference| {
                    if (@backingInt(reference.symbol_id) != local or !reference.flags.read) continue;
                    try std.testing.expect(!reference.scope_id.isNone());
                    try std.testing.expect(reference.scope_id.toIndex() < semantic.scopes.len);
                    if (reference.scope_id.toIndex() != 0) {
                        try std.testing.expect(source_read_scopes.contains(@backingInt(reference.scope_id)));
                        if (target.role == .entry_guard) nested_guard_reads += 1 else nested_init_reads += 1;
                    }
                    if (target.role == .entry_guard) guard_reads += 1;
                }
            }
            try std.testing.expectEqual(lazy_reads, nested_guard_reads);
            try std.testing.expectEqual(lazy_reads, nested_init_reads);
        }
        try std.testing.expect(guard_reads > 0);
        for (output.outputs orelse return error.TestUnexpectedResult) |file| {
            try writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        }
        const emitted = try absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        const script = try std.fmt.allocPrint(std.testing.allocator, "const ns=await import('file://{s}');console.log({s});", .{ emitted, case.read });
        defer std.testing.allocator.free(script);
        try expectDefaultRuntimeOutput(script, "42\n");
    };
}

const preservedEagerCases = [_]struct { name: []const u8, entry: []const u8, dep: []const u8, extra_name: ?[]const u8 = null, extra_source: []const u8 = "", read: []const u8, expected: []const u8 }{
    .{ .name = "default-function", .entry = "import value from'./dep.mjs';export default()=>value()", .dep = "export default function value(){return 42}", .read = "ns.default()", .expected = "42\n" },
    .{ .name = "default-expression", .entry = "import value from'./dep.mjs';export default()=>value()", .dep = "let value=()=>42;export default value;value=()=>43", .read = "ns.default()", .expected = "42\n" },
    .{ .name = "default-alias", .entry = "import{default as value}from'./dep.mjs';export default()=>value()", .dep = "export default function value(){return 42}", .read = "ns.default()", .expected = "42\n" },
    .{ .name = "default-barrel", .entry = "import value from'./dep.mjs';export default()=>value()", .dep = "export{default}from'./leaf.mjs'", .read = "ns.default()", .expected = "42\n", .extra_name = "leaf.mjs", .extra_source = "export default function value(){return 42}" },
    .{ .name = "namespace-receiver", .entry = "import*as values from'./dep.mjs';export default()=>values.value()", .dep = "export const marker=42;export function value(){return this.marker}", .read = "ns.default()", .expected = "42\n" },
    .{ .name = "namespace-value", .entry = "import*as values from'./dep.mjs';export default values", .dep = "export function value(){return 42}", .read = "ns.default.value()", .expected = "42\n" },
    .{ .name = "namespace-live-export", .entry = "import*as values from'./dep.mjs';export{values};export default()=>values.value()", .dep = "export function value(){return 42}", .read = "[ns.values.value(),ns.default()]", .expected = "[42,42]\n" },
    .{ .name = "bare-effect", .entry = "import'./dep.mjs';export default globalThis.answer", .dep = "globalThis.answer=42", .read = "ns.default", .expected = "42\n" },
    .{ .name = "bare-order", .entry = "import'./first.mjs';import'./dep.mjs';export default globalThis.events.join(',')", .dep = "globalThis.events.push('b')", .read = "ns.default", .expected = "\"a,b\"\n", .extra_name = "first.mjs", .extra_source = "globalThis.events=['a']" },
    .{ .name = "mixed-live-lazy", .entry = "import{left,right}from'./dep.mjs';export{left as live};export default()=>right()", .dep = "export function left(){return 42}export function right(){return 42}", .read = "[ns.live(),ns.default()]", .expected = "[42,42]\n" },
};

const preservedEagerValidationCases = preservedEagerCases ++ [_]@TypeOf(preservedEagerCases[0]){.{
    .name = "control-two-live-bindings-one-record",
    .entry = "import{left,right}from'./dep.mjs';export{left,right};export default()=>left()+right()",
    .dep = "export function left(){return 21}export function right(){return 21}",
    .read = "[ns.left(),ns.right(),ns.default()]",
    .expected = "[21,21,42]\n",
}};

test "preserved eager imports retain source values and namespace receivers" {
    for (preservedEagerValidationCases) |case| for ([_]bool{ false, true }) |minify| {
        errdefer std.debug.print("preserved eager case {s} minify={}\n", .{ case.name, minify });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "package.json", "{\"type\":\"module\"}");
        try writeFile(tmp.dir, "entry.mjs", case.entry);
        try writeFile(tmp.dir, "dep.mjs", case.dep);
        if (case.extra_name) |name| try writeFile(tmp.dir, name, case.extra_source);
        const entry = try absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .esm, .code_splitting = true, .preserve_modules = true, .strict_execution_order = true, .entry_error_guard = true, .minify_identifiers = minify, .minify_syntax = minify, .minify_whitespace = minify };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        const module = graph.getModule(graph.path_to_module.get(entry).?).?;
        const semantic = module.semantic.?;
        var eager_calls: usize = 0;
        for (module.import_bindings) |binding| {
            if (binding.callsite_target) |target| {
                try @import("../../domain/emission/runtime/runtime_callsite_targets.zig").validateTargetRole(&graph, target);
                if (target.role != .entry_guard) continue;
                const local = binding.local_symbol.semanticIndex().?;
                for (semantic.references) |reference| {
                    if (@backingInt(reference.symbol_id) != local or !reference.flags.read) continue;
                    try std.testing.expectEqual(@as(?u32, local), semantic.symbol_ids[@backingInt(reference.node_index)]);
                    if (reference.scope_id.toIndex() == 0) eager_calls += 1;
                }
            } else if (!binding.is_helper) {
                const sid = binding.local_symbol.semanticIndex().?;
                try std.testing.expectEqual(@as(?u32, sid), semantic.symbol_ids[@backingInt(binding.local_symbol_node.?)]);
                try std.testing.expectEqual(@import("../../../semantic/symbol.zig").SymbolKind.import_binding, semantic.symbols.items[sid].kind);
                try std.testing.expect(binding.guarded_eager_init_lowered or binding.guarded_lazy_calls_lowered);
                try std.testing.expect(!module.import_records[binding.import_record_index].callsite_lowered);
                if (binding.kind == .namespace) {
                    const namespace = (try @import("../../domain/symbol/binding_scanner.zig").eagerNamespaceSymbol(&graph, module, binding)).?;
                    try std.testing.expect(namespace.module == module.import_records[binding.import_record_index].resolved);
                    try std.testing.expect(namespace.eql(try graph.getModule(namespace.module).?.esmNamespaceSymbol()));
                }
            }
        }
        try std.testing.expect(eager_calls > 0);
        for (output.outputs.?) |file| try writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        var guard_calls: usize = 0;
        var modules = graph.modules.iterator(0);
        while (modules.next()) |candidate| {
            const sem = candidate.semantic orelse continue;
            for (candidate.import_bindings) |binding| {
                const target = binding.callsite_target orelse continue;
                if (target.role != .entry_guard) continue;
                for (sem.references) |reference| {
                    if (reference.flags.read and binding.local_symbol.semanticIndex() == @as(?u32, @backingInt(reference.symbol_id))) guard_calls += 1;
                }
            }
        }
        const script = try std.fmt.allocPrint(std.testing.allocator, "let reads=0;Object.defineProperty(globalThis,'ErrorUtils',{{configurable:true,get(){{reads++;return undefined}}}});const ns=await import('file://{s}');console.log(JSON.stringify({s}));console.log(reads);", .{ emitted, case.read });
        defer std.testing.allocator.free(script);
        const expected = try std.fmt.allocPrint(std.testing.allocator, "{s}{d}\n", .{ case.expected, guard_calls });
        defer std.testing.allocator.free(expected);
        try expectDefaultRuntimeOutput(script, expected);
    };
}

const preservedCjsPublicCases = preservedEagerValidationCases ++ [_]@TypeOf(preservedEagerCases[0]){
    .{ .name = "public-init-alias", .entry = "import{value}from'./dep.mjs';export{value as init_entry};export default()=>value()", .dep = "export function value(){return 42}", .read = "[ns.init_entry(),ns.default()]", .expected = "[42,42]\n" },
    .{ .name = "public-namespace-alias", .entry = "import{value}from'./dep.mjs';export{value as exports_entry};export default()=>value()", .dep = "export function value(){return 42}", .read = "[ns.exports_entry(),ns.default()]", .expected = "[42,42]\n" },
    .{ .name = "public-string-key", .entry = "import{value}from'./dep.mjs';export{value as \"x-y\"};export default()=>value()", .dep = "export function value(){return 42}", .read = "[ns['x-y'](),ns.default()]", .expected = "[42,42]\n" },
    .{ .name = "nested-namespace-decoy", .entry = "import*as all from'./dep.mjs';export default function(exports_dep){return all.value()+exports_dep}", .dep = "export function value(){return 42}", .read = "ns.default(1)", .expected = "43\n" },
    .{ .name = "namespace-tag-receiver", .entry = "import*as all from'./dep.mjs';export default()=>all.tag`x`", .dep = "export const marker=42;export function tag(){return this.marker}", .read = "ns.default()", .expected = "42\n" },
};

test "preserved CJS named exports retain exact source values and namespace receivers" {
    for (preservedCjsPublicCases) |case| for ([_]bool{ false, true }) |minify| {
        errdefer std.debug.print("preserved CJS named case {s} minify={}\n", .{ case.name, minify });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "package.json", "{\"type\":\"commonjs\"}");
        try writeFile(tmp.dir, "entry.mjs", case.entry);
        try writeFile(tmp.dir, "dep.mjs", case.dep);
        if (case.extra_name) |name| try writeFile(tmp.dir, name, case.extra_source);
        const entry = try absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .cjs, .output_exports = .named, .code_splitting = true, .preserve_modules = true, .strict_execution_order = true, .entry_error_guard = true, .minify_identifiers = minify, .minify_syntax = minify, .minify_whitespace = minify };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        const module = graph.getModule(graph.path_to_module.get(entry).?).?;
        const semantic = module.semantic.?;
        var eager_calls: usize = 0;
        for (module.import_bindings) |binding| {
            if (binding.callsite_target) |target| {
                try @import("../../domain/emission/runtime/runtime_callsite_targets.zig").validateTargetRole(&graph, target);
                if (target.role != .entry_guard) continue;
                const local = binding.local_symbol.semanticIndex().?;
                for (semantic.references) |reference| {
                    if (@backingInt(reference.symbol_id) != local or !reference.flags.read) continue;
                    try std.testing.expectEqual(@as(?u32, local), semantic.symbol_ids[@backingInt(reference.node_index)]);
                    if (reference.scope_id.toIndex() == 0) eager_calls += 1;
                }
            } else if (!binding.is_helper) {
                const sid = binding.local_symbol.semanticIndex().?;
                try std.testing.expectEqual(@as(?u32, sid), semantic.symbol_ids[@backingInt(binding.local_symbol_node.?)]);
                try std.testing.expectEqual(@import("../../../semantic/symbol.zig").SymbolKind.import_binding, semantic.symbols.items[sid].kind);
                try std.testing.expect(binding.guarded_eager_init_lowered or binding.guarded_lazy_calls_lowered);
                try std.testing.expect(!module.import_records[binding.import_record_index].callsite_lowered);
                if (binding.kind == .namespace) {
                    const namespace = (try @import("../../domain/symbol/binding_scanner.zig").eagerNamespaceSymbol(&graph, module, binding)).?;
                    try std.testing.expect(namespace.module == module.import_records[binding.import_record_index].resolved);
                    try std.testing.expect(namespace.eql(try graph.getModule(namespace.module).?.esmNamespaceSymbol()));
                }
            }
        }
        try std.testing.expect(eager_calls > 0);
        for (output.outputs.?) |file| try writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        var guard_calls: usize = 0;
        var modules = graph.modules.iterator(0);
        while (modules.next()) |candidate| {
            const sem = candidate.semantic orelse continue;
            for (candidate.import_bindings) |binding| {
                const target = binding.callsite_target orelse continue;
                if (target.role != .entry_guard) continue;
                for (sem.references) |reference| {
                    if (reference.flags.read and binding.local_symbol.semanticIndex() == @as(?u32, @backingInt(reference.symbol_id))) guard_calls += 1;
                }
            }
        }
        const script = try std.fmt.allocPrint(std.testing.allocator, "let reads=0;Object.defineProperty(globalThis,'ErrorUtils',{{configurable:true,get(){{reads++;return undefined}}}});const ns=(await import('node:module')).createRequire(import.meta.url)('{s}');const descriptor=Object.getOwnPropertyDescriptor(ns,'default');if(!descriptor||!descriptor.enumerable||typeof descriptor.get!=='function')throw new Error('missing public getter');const marker=Object.getOwnPropertyDescriptor(ns,'__esModule');if(!marker||marker.value!==true||marker.enumerable)throw new Error('missing interop marker');const babel=ns&&ns.__esModule?ns:{{default:ns}};if(babel.default!==ns.default)throw new Error('wrong interop default');console.log(JSON.stringify({s}));console.log(reads);", .{ emitted, case.read });
        defer std.testing.allocator.free(script);
        const expected = try std.fmt.allocPrint(std.testing.allocator, "{s}{d}\n", .{ case.expected, guard_calls });
        defer std.testing.allocator.free(expected);
        try expectDefaultRuntimeOutput(script, expected);
    };
}

test "preserved eager producer keeps original identities before any output walk" {
    try expectPreservedEagerBeforewalk(.esm, true);
}

test "preserved CJS producer keeps original identities before any output walk" {
    try expectPreservedEagerBeforewalk(.cjs, true);
}

test "preserved plain ESM producer keeps original identities before any output walk" {
    try expectPreservedEagerBeforewalk(.esm, false);
}

test "preserved plain CJS producer keeps original identities before any output walk" {
    try expectPreservedEagerBeforewalk(.cjs, false);
}

fn expectPreservedEagerBeforewalk(format: @import("../../domain/emission/emitter.zig").EmitOptions.Format, guarded: bool) !void {
    const Reference = @import("../../../semantic/symbol.zig").Reference;
    for (preservedEagerValidationCases) |case| {
        errdefer std.debug.print("preserved eager beforewalk {s}\n", .{case.name});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "entry.mjs", case.entry);
        try writeFile(tmp.dir, "dep.mjs", case.dep);
        if (case.extra_name) |name| try writeFile(tmp.dir, name, case.extra_source);
        const entry = try absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        // Build and link the real graph directly, before invoking any output
        // or source-callsite producer. Guard-off bundle() now owns plain calls
        // too, so it cannot serve as an untouched seed for this oracle.
        const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = format, .output_exports = .named, .code_splitting = true, .preserve_modules = true, .entry_error_guard = false, .tree_shaking = false };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        graph.code_splitting = true;
        graph.preserve_modules = true;
        try graph.build(std.testing.io, &.{entry});
        try std.testing.expectEqual(@as(usize, 0), graph.diagnostics.items.len);
        var linker = @import("../../domain/linking/linker.zig").Linker.init(std.testing.allocator, &graph, format);
        defer linker.deinit();
        linker.setEmitFormat(format, .{ .inline_requires = true, .entry_error_guard = guarded });
        try linker.link();
        linker.populateImportSymbols();
        const module_index = graph.path_to_module.get(entry).?;
        const before_module = graph.moduleAtMut(module_index).?;
        const owner = before_module.semantic.?.captureOwnerToken();
        const originals = try std.testing.allocator.dupe(@import("../../domain/symbol/binding_scanner.zig").ImportBinding, before_module.import_bindings);
        defer std.testing.allocator.free(originals);
        const references = try std.testing.allocator.dupe(Reference, before_module.semantic.?.references);
        defer std.testing.allocator.free(references);
        const scopes = try std.testing.allocator.dupe(@import("../../../semantic/scope.zig").Scope, before_module.semantic.?.scopes);
        defer std.testing.allocator.free(scopes);
        if (guarded) try @import("../../domain/emission/runtime/runtime_entry_guard_calls.zig").prepareProvider(&graph, std.testing.io);
        const before_ast = &before_module.ast.?;
        const original_root = before_ast.transformed_root orelse @as(@import("../../../parser/ast.zig").NodeIndex, @fromBackingInt(@as(u32, @intCast(before_ast.nodes.items.len - 1))));
        before_ast.transformed_root = original_root;
        // Same text in an orphan literal cannot own a record. The planner
        // rejects it before publishing AST, bindings or evaluation markers.
        const source = before_module.import_records[0].source_node;
        const orphan = try before_ast.addNode(before_ast.getNode(source));
        before_module.import_records[0].source_node = orphan;
        try std.testing.expectError(error.InvalidGuardedImportSource, @import("../../domain/emission/runtime/guarded_import_callsite.zig").lower(&graph, &linker, null));
        try std.testing.expectEqual(original_root, before_ast.transformed_root.?);
        try std.testing.expectEqual(originals.len, before_module.import_bindings.len);
        try std.testing.expect(!before_module.import_records[0].callsite_lowered);
        for (before_module.import_bindings) |binding| try std.testing.expect(!binding.guarded_eager_init_lowered and !binding.guarded_lazy_calls_lowered);
        before_module.import_records[0].source_node = source;
        // A live source/specifier cannot legitimize a wrong birth owner.
        // Only this typed declaration field is poisoned; all AST anchors,
        // original SIDs and record/source relations stay unchanged.
        for (before_module.import_bindings, 0..) |binding, binding_index| {
            if (binding.is_helper or binding.callsite_target != null) continue;
            const declaration = binding.local_declaration_node;
            before_module.import_bindings[binding_index].local_declaration_node = orphan;
            defer before_module.import_bindings[binding_index].local_declaration_node = declaration;
            try std.testing.expectError(error.InvalidGuardedImportSource, @import("../../domain/emission/runtime/guarded_import_callsite.zig").lower(&graph, &linker, null));
            try std.testing.expectEqual(original_root, before_ast.transformed_root.?);
            try std.testing.expectEqual(originals.len, before_module.import_bindings.len);
            try std.testing.expect(!before_module.import_records[0].callsite_lowered);
            for (before_module.import_bindings) |unchanged| try std.testing.expect(!unchanged.guarded_eager_init_lowered and !unchanged.guarded_lazy_calls_lowered);
            break;
        }
        try @import("../../domain/emission/runtime/guarded_import_callsite.zig").lower(&graph, &linker, null);
        const module = graph.getModule(module_index).?;
        const semantic = module.semantic.?;
        try std.testing.expectEqual(owner, semantic.owner_token);
        try std.testing.expectEqual(scopes.len, semantic.scopes.len);
        for (scopes, semantic.scopes) |before, after| {
            try std.testing.expectEqual(before.parent, after.parent);
            try std.testing.expectEqual(before.kind, after.kind);
            try std.testing.expectEqual(before.is_strict, after.is_strict);
        }
        for (originals, 0..) |original, i| {
            const current = module.import_bindings[i];
            try std.testing.expect(original.local_symbol.eql(current.local_symbol));
            try std.testing.expectEqual(original.local_symbol_node, current.local_symbol_node);
            try std.testing.expect(original.local_declaration_node != null);
            try std.testing.expectEqual(original.local_declaration_node, current.local_declaration_node);
            try std.testing.expectEqual(original.kind, current.kind);
            try std.testing.expect(original.local_symbol.semanticIndex() != null);
            const sid = original.local_symbol.semanticIndex().?;
            try std.testing.expectEqual(@as(?u32, sid), semantic.symbol_ids[@backingInt(original.local_symbol_node.?)]);
            for (references) |before| {
                if (@backingInt(before.symbol_id) != sid) continue;
                var matched: usize = 0;
                for (semantic.references) |after| {
                    if (after.symbol_id != before.symbol_id or after.node_index != before.node_index or after.declaration_node_index != before.declaration_node_index) continue;
                    matched += 1;
                    try std.testing.expectEqual(before.scope_id, after.scope_id);
                    try std.testing.expect(std.meta.eql(before.flags, after.flags));
                    if (before.scope_id.toIndex() != 0) try std.testing.expectEqual(before.scope_stmt_idx, after.scope_stmt_idx);
                }
                try std.testing.expectEqual(@as(usize, 1), matched);
            }
            if (current.kind == .namespace) {
                const scanner = @import("../../domain/symbol/binding_scanner.zig");
                const namespace_target = try scanner.eagerNamespaceSymbol(&graph, module, current);
                try std.testing.expect(namespace_target != null);
                const namespace = namespace_target.?;
                const target = graph.moduleAtMut(namespace.module).?;
                const original_slot = target.exports_symbol;
                const original_kind = target.semantic.?.symbols.items[@backingInt(namespace.inner)].kind;
                target.exports_symbol = null;
                try std.testing.expectError(error.MissingWrapperSymbol, scanner.eagerNamespaceSymbol(&graph, module, current));
                target.exports_symbol = target.init_symbol;
                try std.testing.expectError(error.MissingWrapperSymbol, scanner.eagerNamespaceSymbol(&graph, module, current));
                target.exports_symbol = @fromBackingInt(@as(u32, @intCast(target.semantic.?.symbols.items.len)));
                try std.testing.expectError(error.MissingWrapperSymbol, scanner.eagerNamespaceSymbol(&graph, module, current));
                target.exports_symbol = original_slot;
                target.semantic.?.symbols.items[@backingInt(namespace.inner)].kind = .function_decl;
                try std.testing.expectError(error.MissingWrapperSymbol, scanner.eagerNamespaceSymbol(&graph, module, current));
                target.semantic.?.symbols.items[@backingInt(namespace.inner)].kind = original_kind;
            }
        }
        const ast = &module.ast.?;
        const root = ast.transformed_root.?;
        try std.testing.expectEqual(@as(?u32, 0), semantic.scope_owner_map.get(@backingInt(root)));
        // Inspect actual program statements, not a producer counter. Each
        // eager initializer target appears once, with Scope0 coordinates.
        var initialized: std.AutoHashMapUnmanaged(@import("../../domain/symbol/symbol.zig").SymbolID, void) = .empty;
        defer initialized.deinit(std.testing.allocator);
        var statements = ast.iterateExtraList(ast.getNode(root).data.list);
        var statement_index: u32 = 0;
        while (statements.next()) |statement| : (statement_index += 1) {
            const stmt = ast.getNode(statement);
            if (stmt.tag != .expression_statement) continue;
            const call = ast.getNode(stmt.data.unary.operand);
            if (call.tag != .call_expression) continue;
            const callee = ast.readExtraNode(call.data.extra, 0);
            const callee_sid = semantic.symbol_ids[@backingInt(callee)] orelse continue;
            var initializer: ?@import("../../domain/symbol/symbol.zig").SymbolID = null;
            var is_initialization = false;
            for (module.import_bindings) |binding| {
                const target = binding.callsite_target orelse continue;
                const expected_role: @import("../../domain/symbol/binding_scanner.zig").CallsiteRole = if (guarded) .entry_guard else .esm_init;
                if (target.role == expected_role and binding.local_symbol.semanticIndex() == @as(?u32, callee_sid)) {
                    is_initialization = true;
                    if (!guarded) initializer = target.symbol;
                }
            }
            if (!is_initialization) continue;
            try std.testing.expectEqual(@as(u32, if (guarded) 1 else 0), ast.readExtra(call.data.extra, 2));
            const argument = if (guarded) ast.readExtraNode(ast.readExtra(call.data.extra, 1), 0) else @as(@import("../../../parser/ast.zig").NodeIndex, .none);
            if (guarded) {
                const argument_sid = semantic.symbol_ids[@backingInt(argument)].?;
                for (module.import_bindings) |binding| {
                    const target = binding.callsite_target orelse continue;
                    if (target.role == .esm_init and binding.local_symbol.semanticIndex() == @as(?u32, argument_sid)) initializer = target.symbol;
                }
            }
            try std.testing.expect(initializer != null);
            try std.testing.expect(!initialized.contains(initializer.?));
            try initialized.put(std.testing.allocator, initializer.?, {});
            for (semantic.references) |reference| {
                if (reference.node_index != callee and (argument.isNone() or reference.node_index != argument)) continue;
                try std.testing.expectEqual(@as(usize, 0), reference.scope_id.toIndex());
                try std.testing.expectEqual(statement_index, reference.stmt_idx);
                try std.testing.expectEqual(statement_index, reference.scope_stmt_idx);
            }
        }
        try std.testing.expect(initialized.count() > 0);
        var generated: usize = 0;
        for (module.import_bindings) |binding| {
            const target = binding.callsite_target orelse continue;
            try @import("../../domain/emission/runtime/runtime_callsite_targets.zig").validateTargetRole(&graph, target);
            const local = binding.local_symbol.semanticIndex().?;
            for (semantic.references) |reference| {
                if (@backingInt(reference.symbol_id) != local or !reference.flags.read) continue;
                generated += 1;
                try std.testing.expectEqual(@as(?u32, local), semantic.symbol_ids[@backingInt(reference.node_index)]);
                try std.testing.expect(reference.stmt_idx != Reference.NO_STMT and reference.scope_stmt_idx != Reference.NO_STMT);
            }
        }
        try std.testing.expect(generated > 0);
        if (!guarded) {
            try std.testing.expect(graph.entry_guard_ast_provider == null);
            for (module.import_bindings) |binding| if (binding.callsite_target) |target| {
                try std.testing.expectEqual(@import("../../domain/symbol/binding_scanner.zig").CallsiteRole.esm_init, target.role);
            };
        }
    }
}

const preservedNamespaceBarrels = [_]struct { name: []const u8, leaf: []const u8, use: []const u8, expected: []const u8, chain: bool = false }{
    .{ .name = "named-function-live", .leaf = "export default function value(){return 42}export function change(){value=()=>43}", .use = "values.default()", .expected = "43\n" },
    .{ .name = "expression-snapshot", .leaf = "let value=()=>42;export default value;export function change(){value=()=>43}", .use = "values.default()", .expected = "42\n" },
    .{ .name = "member-snapshot", .leaf = "let value={member:()=>42};export default value.member;export function change(){value.member=()=>43}", .use = "values.default()", .expected = "42\n" },
    .{ .name = "named-class-live", .leaf = "export default class Value{run(){return 42}}export function change(){Value=class{run(){return 43}}}", .use = "new values.default().run()", .expected = "43\n" },
    .{ .name = "anonymous-class-snapshot", .leaf = "let value=class{run(){return 42}};export default class{run(){return 42}}export function change(){value=class{run(){return 43}}}", .use = "new values.default().run()", .expected = "42\n" },
    .{ .name = "two-reexport-edges-live", .leaf = "export default function value(){return 42}export function change(){value=()=>43}", .use = "values.default()", .expected = "43\n", .chain = true },
};

test "preserved namespace reexports keep live declarations and snapshot expressions" {
    for (preservedNamespaceBarrels) |case| for ([_]bool{ false, true }) |minify| {
        errdefer std.debug.print("preserved namespace barrel {s} minify={}\n", .{ case.name, minify });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "package.json", "{\"type\":\"module\"}");
        const source = try std.fmt.allocPrint(std.testing.allocator, "import*as values from'./dep.mjs';import{{helper}}from'./other.mjs';export default function(){{values.change();return {s}+helper()}}", .{case.use});
        defer std.testing.allocator.free(source);
        try writeFile(tmp.dir, "entry.mjs", source);
        try writeFile(tmp.dir, "leaf.mjs", case.leaf);
        try writeFile(tmp.dir, "other.mjs", "export function helper(){return 0}");
        try writeFile(tmp.dir, "dep.mjs", if (case.chain) "export{default,change}from'./bridge.mjs'" else "export{default,change}from'./leaf.mjs'");
        if (case.chain) try writeFile(tmp.dir, "bridge.mjs", "export{default,change}from'./leaf.mjs'");
        const entry = try absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const native = try std.fmt.allocPrint(std.testing.allocator, "const ns=await import('file://{s}');console.log(ns.default());", .{entry});
        defer std.testing.allocator.free(native);
        try expectDefaultRuntimeOutput(native, case.expected);
        const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .esm, .code_splitting = true, .preserve_modules = true, .strict_execution_order = true, .entry_error_guard = true, .minify_identifiers = minify, .minify_syntax = minify, .minify_whitespace = minify };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        for (output.outputs.?) |file| try writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        const script = try std.fmt.allocPrint(std.testing.allocator, "const ns=await import('file://{s}');console.log(ns.default());", .{emitted});
        defer std.testing.allocator.free(script);
        try expectDefaultRuntimeOutput(script, case.expected);
    };
}

test "preserved CJS namespace reexports keep live declarations and snapshot expressions" {
    for (preservedNamespaceBarrels) |case| for ([_]bool{ false, true }) |minify| {
        errdefer std.debug.print("preserved namespace barrel {s} minify={}\n", .{ case.name, minify });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "package.json", "{\"type\":\"commonjs\"}");
        const source = try std.fmt.allocPrint(std.testing.allocator, "import*as values from'./dep.mjs';import{{helper}}from'./other.mjs';export default function(){{values.change();return {s}+helper()}}", .{case.use});
        defer std.testing.allocator.free(source);
        try writeFile(tmp.dir, "entry.mjs", source);
        try writeFile(tmp.dir, "leaf.mjs", case.leaf);
        try writeFile(tmp.dir, "other.mjs", "export function helper(){return 0}");
        try writeFile(tmp.dir, "dep.mjs", if (case.chain) "export{default,change}from'./bridge.mjs'" else "export{default,change}from'./leaf.mjs'");
        if (case.chain) try writeFile(tmp.dir, "bridge.mjs", "export{default,change}from'./leaf.mjs'");
        const entry = try absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const native = try std.fmt.allocPrint(std.testing.allocator, "const ns=await import('file://{s}');console.log(ns.default());", .{entry});
        defer std.testing.allocator.free(native);
        try expectDefaultRuntimeOutput(native, case.expected);
        const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .cjs, .output_exports = .named, .code_splitting = true, .preserve_modules = true, .strict_execution_order = true, .entry_error_guard = true, .minify_identifiers = minify, .minify_syntax = minify, .minify_whitespace = minify };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        for (output.outputs.?) |file| try writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        const script = try std.fmt.allocPrint(std.testing.allocator, "const ns=(await import('node:module')).createRequire(import.meta.url)('{s}');console.log(ns.default());", .{emitted});
        defer std.testing.allocator.free(script);
        try expectDefaultRuntimeOutput(script, case.expected);
    };
}

test "preserved CJS public getters preserve named defaults and expression snapshots" {
    for (preservedNamespaceBarrels) |case| for ([_]bool{ false, true }) |minify| {
        errdefer std.debug.print("preserved namespace barrel {s} minify={}\n", .{ case.name, minify });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "package.json", "{\"type\":\"commonjs\"}");
        try writeFile(tmp.dir, "entry.mjs", if (case.chain) "export{default,change}from'./leaf.mjs'" else case.leaf);
        if (case.chain) try writeFile(tmp.dir, "leaf.mjs", case.leaf);
        const entry = try absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const native = try std.fmt.allocPrint(std.testing.allocator, "const values=await import('file://{s}');values.change();console.log({s});", .{ entry, case.use });
        defer std.testing.allocator.free(native);
        try expectDefaultRuntimeOutput(native, case.expected);
        const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .cjs, .output_exports = .named, .code_splitting = true, .preserve_modules = true, .strict_execution_order = true, .entry_error_guard = true, .minify_identifiers = minify, .minify_syntax = minify, .minify_whitespace = minify };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        for (output.outputs.?) |file| try writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        const script = try std.fmt.allocPrint(std.testing.allocator, "const values=(await import('node:module')).createRequire(import.meta.url)('{s}');values.change();console.log({s});", .{ emitted, case.use });
        defer std.testing.allocator.free(script);
        try expectDefaultRuntimeOutput(script, case.expected);
    };
}

test "preserved CJS source interop-name export is not overwritten by a compiler marker" {
    for ([_][]const u8{ "__esModule", "\"__esModule\"", "\"\\u005f_esModule\"" }) |alias| for ([_]bool{ false, true }) |minify| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "package.json", "{\"type\":\"commonjs\"}");
        const source = try std.fmt.allocPrint(std.testing.allocator, "const marker=0;export{{marker as {s}}};export default function(){{return 42}}", .{alias});
        defer std.testing.allocator.free(source);
        try writeFile(tmp.dir, "entry.mjs", source);
        const entry = try absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const native = try std.fmt.allocPrint(std.testing.allocator, "const ns=await import('file://{s}');console.log(JSON.stringify([ns.default(),ns.__esModule]));", .{entry});
        defer std.testing.allocator.free(native);
        try expectDefaultRuntimeOutput(native, "[42,0]\n");
        const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .cjs, .output_exports = .named, .code_splitting = true, .preserve_modules = true, .strict_execution_order = true, .entry_error_guard = true, .minify_identifiers = minify, .minify_syntax = minify, .minify_whitespace = minify };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        for (output.outputs.?) |file| try writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        const script = try std.fmt.allocPrint(std.testing.allocator, "const ns=(await import('node:module')).createRequire(import.meta.url)('{s}');if(typeof Object.getOwnPropertyDescriptor(ns,'__esModule').get!=='function')throw new Error('source getter overwritten');console.log(JSON.stringify([ns.default(),ns.__esModule]));", .{emitted});
        defer std.testing.allocator.free(script);
        try expectDefaultRuntimeOutput(script, "[42,0]\n");
    };
}

test "preserved CJS public StringValue aliases cannot steal private transport handles" {
    const Kind = enum { init, namespace };
    const Quoting = enum { plain, quoted, escaped, literal_backslash, hex, codepoint, line_continuation };
    for ([_]Kind{ .init, .namespace }) |kind| for ([_]Quoting{ .plain, .quoted, .escaped, .literal_backslash, .hex, .codepoint, .line_continuation }) |quoting| for ([_]bool{ false, true }) |minify| {
        errdefer std.debug.print("public transport kind={s} quoting={s} minify={}\n", .{ @tagName(kind), @tagName(quoting), minify });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "package.json", "{\"type\":\"commonjs\"}");
        const name = if (kind == .init) "init_provider" else "exports_provider";
        const key = switch (quoting) {
            .plain => try std.testing.allocator.dupe(u8, name),
            .quoted => try std.fmt.allocPrint(std.testing.allocator, "\"{s}\"", .{name}),
            .escaped => try std.fmt.allocPrint(std.testing.allocator, "\"\\u00{x}{s}\"", .{ name[0], name[1..] }),
            .literal_backslash => try std.fmt.allocPrint(std.testing.allocator, "\"\\\\u00{x}{s}\"", .{ name[0], name[1..] }),
            .hex => try std.fmt.allocPrint(std.testing.allocator, "\"\\x{x}{s}\"", .{ name[0], name[1..] }),
            .codepoint => try std.fmt.allocPrint(std.testing.allocator, "\"\\u{{{x}}}{s}\"", .{ name[0], name[1..] }),
            .line_continuation => try std.fmt.allocPrint(std.testing.allocator, "\"{c}\\\xe2\x80\xa8{s}\"", .{ name[0], name[1..] }),
        };
        defer std.testing.allocator.free(key);
        const source = if (kind == .init)
            try std.fmt.allocPrint(std.testing.allocator, "import{{{s} as read}}from'./provider.mjs';console.log(read(),globalThis.count)", .{key})
        else
            try std.testing.allocator.dupe(u8, "import*as ns from'./provider.mjs';console.log(ns.read())");
        defer std.testing.allocator.free(source);
        const provider = if (kind == .init)
            try std.fmt.allocPrint(std.testing.allocator, "import'./dep.mjs';globalThis.count=(globalThis.count||0)+1;function read(){{return 42}}export{{read as {s}}}", .{key})
        else
            try std.fmt.allocPrint(std.testing.allocator, "import{{seed}}from'./dep.mjs';export const marker=seed;export function read(){{return this.marker}}export{{read as {s}}}", .{key});
        defer std.testing.allocator.free(provider);
        try writeFile(tmp.dir, "entry.mjs", source);
        try writeFile(tmp.dir, "provider.mjs", provider);
        try writeFile(tmp.dir, "dep.mjs", if (kind == .init) "globalThis.dep=1;export const unused=1" else "export const seed=42");
        const entry = try absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const expected = if (kind == .init) "42 1\n" else "42\n";
        const native = try std.fmt.allocPrint(std.testing.allocator, "await import('file://{s}');", .{entry});
        defer std.testing.allocator.free(native);
        try expectDefaultRuntimeOutput(native, expected);
        const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .cjs, .output_exports = .named, .code_splitting = true, .preserve_modules = true, .strict_execution_order = true, .entry_error_guard = true, .minify_identifiers = minify, .minify_syntax = minify, .minify_whitespace = minify };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        const provider_path = try absPath(&tmp, "provider.mjs");
        defer std.testing.allocator.free(provider_path);
        const owner = graph.getModule(graph.path_to_module.get(provider_path).?).?;
        const handle = if (kind == .init) try owner.esmInitSymbol() else try owner.esmNamespaceSymbol();
        const label = if (kind == .init) owner.getInitName(null).? else owner.getExportsName(null).?;
        if (quoting == .literal_backslash) try std.testing.expectEqualStrings(name, label) else try std.testing.expect(!std.mem.eql(u8, name, label));
        try std.testing.expectEqual(owner.index, handle.module);
        try std.testing.expect(@backingInt(handle.inner) < owner.semantic.?.symbols.items.len);
        for (output.outputs.?) |file| try writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        const script = try std.fmt.allocPrint(std.testing.allocator, "(await import('node:module')).createRequire(import.meta.url)('{s}');", .{emitted});
        defer std.testing.allocator.free(script);
        try expectDefaultRuntimeOutput(script, expected);
    };
}

test "preserved plain imports evaluate with exact zero-argument init callees and no guard provider" {
    for ([_]@import("../../domain/emission/emitter.zig").EmitOptions.Format{ .esm, .cjs }) |format| for (preservedCjsPublicCases) |case| for ([_]bool{ false, true }) |minify| {
        errdefer std.debug.print("plain runtime format={s} case={s} minify={}\n", .{ @tagName(format), case.name, minify });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "package.json", if (format == .esm) "{\"type\":\"module\"}" else "{\"type\":\"commonjs\"}");
        try writeFile(tmp.dir, "entry.mjs", case.entry);
        try writeFile(tmp.dir, "dep.mjs", case.dep);
        if (case.extra_name) |name| try writeFile(tmp.dir, name, case.extra_source);
        const entry = try absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = format, .output_exports = .named, .code_splitting = true, .preserve_modules = true, .strict_execution_order = true, .entry_error_guard = false, .minify_identifiers = minify, .minify_syntax = minify, .minify_whitespace = minify };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        try std.testing.expect(graph.entry_guard_ast_provider == null);
        const module = graph.getModule(graph.path_to_module.get(entry).?).?;
        const semantic = module.semantic.?;
        for (module.import_bindings) |binding| {
            if (binding.callsite_target) |target| {
                try @import("../../domain/emission/runtime/runtime_callsite_targets.zig").validateTargetRole(&graph, target);
                switch (target.role) {
                    .esm_init, .tdz_helper, .keep_names_helper, .lexical_initialization_flag => {},
                    else => return error.UnexpectedPlainInitializerRole,
                }
            } else if (!binding.is_helper) {
                const sid = binding.local_symbol.semanticIndex().?;
                try std.testing.expectEqual(@as(?u32, sid), semantic.symbol_ids[@backingInt(binding.local_symbol_node.?)]);
                try std.testing.expectEqual(@import("../../../semantic/symbol.zig").SymbolKind.import_binding, semantic.symbols.items[sid].kind);
                try std.testing.expect(binding.guarded_eager_init_lowered or binding.guarded_lazy_calls_lowered);
            }
        }
        const ast = &module.ast.?;
        var actual_init_calls: usize = 0;
        for (try @import("../../../parser/ast_walk.zig").collectReachableNodeIndices(module.parse_arena.?.allocator(), ast)) |raw| {
            const node = ast.nodes.items[raw];
            if (node.tag != .call_expression) continue;
            const callee = ast.readExtraNode(node.data.extra, 0);
            const sid = semantic.symbol_ids[@backingInt(callee)] orelse continue;
            for (module.import_bindings) |binding| {
                const target = binding.callsite_target orelse continue;
                if (binding.local_symbol.semanticIndex() != @as(?u32, sid)) continue;
                try @import("../../domain/emission/runtime/runtime_callsite_targets.zig").validateTargetRole(&graph, target);
                switch (target.role) {
                    .esm_init => {},
                    .tdz_helper, .keep_names_helper, .lexical_initialization_flag => continue,
                    else => return error.UnexpectedPlainInitializerCallRole,
                }
                try std.testing.expectEqual(@as(u32, 0), ast.readExtra(node.data.extra, 2));
                actual_init_calls += 1;
            }
        }
        try std.testing.expect(actual_init_calls > 0);
        for (output.outputs.?) |file| try writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        const load = if (format == .esm)
            try std.fmt.allocPrint(std.testing.allocator, "await import('file://{s}')", .{emitted})
        else
            try std.fmt.allocPrint(std.testing.allocator, "(await import('node:module')).createRequire(import.meta.url)('{s}')", .{emitted});
        defer std.testing.allocator.free(load);
        const script = try std.fmt.allocPrint(std.testing.allocator, "let reads=0;Object.defineProperty(globalThis,'ErrorUtils',{{get(){{reads++;return undefined}}}});const ns={s};console.log(JSON.stringify({s}));console.log(reads);", .{ load, case.read });
        defer std.testing.allocator.free(script);
        const expected = try std.fmt.allocPrint(std.testing.allocator, "{s}0\n", .{case.expected});
        defer std.testing.allocator.free(expected);
        try expectDefaultRuntimeOutput(script, expected);
    };
}

const mixedForwardedRecordCases = [_]struct { name: []const u8, entry: []const u8, provider: []const u8, dep: []const u8, expected: []const u8 = "[42,42]\n" }{
    .{ .name = "default-arrow-local-reexport", .entry = "import run,{value}from'./provider.mjs';export default()=>[run(),value()]", .provider = "import{value}from'./dep.mjs';export{value};export default()=>value()", .dep = "export function value(){return 42}" },
    .{ .name = "default-function-local-reexport", .entry = "import run,{value}from'./provider.mjs';export default()=>[run(),value()]", .provider = "import{value}from'./dep.mjs';export{value};export default function run(){return value()}", .dep = "export function value(){return 42}" },
    .{ .name = "default-class-local-reexport", .entry = "import Run,{value}from'./provider.mjs';export default()=>[new Run().run(),value()]", .provider = "import{value}from'./dep.mjs';export{value};export default class Run{run(){return value()}}", .dep = "export function value(){return 42}" },
    .{ .name = "default-expression-snapshot", .entry = "import run,{value}from'./provider.mjs';export default()=>[run(),value()]", .provider = "import{value}from'./dep.mjs';export{value};const run=()=>value();export default run", .dep = "export function value(){return 42}" },
    .{ .name = "default-alias-syntax", .entry = "import{default as run,value}from'./provider.mjs';export default()=>[run(),value()]", .provider = "import{value}from'./dep.mjs';export{value};export default()=>value()", .dep = "export function value(){return 42}" },
    .{ .name = "namespace-mixed-forward", .entry = "import*as ns from'./provider.mjs';import{value}from'./provider.mjs';export default()=>[ns.default(),value()]", .provider = "import{value}from'./dep.mjs';export{value};export default()=>value()", .dep = "export function value(){return 42}" },
    .{ .name = "quoted-private-collision", .entry = "import run,{'init_provider' as value}from'./provider.mjs';export default()=>[run(),value()]", .provider = "import{value}from'./dep.mjs';export{value as 'init_provider'};export default()=>value()", .dep = "export function value(){return 42}" },
    .{ .name = "escaped-private-collision", .entry = "import run,{'\\u0069nit_provider' as value}from'./provider.mjs';export default()=>[run(),value()]", .provider = "import{value}from'./dep.mjs';export{value as '\\u0069nit_provider'};export default()=>value()", .dep = "export function value(){return 42}" },
    .{ .name = "two-forwarded-names", .entry = "import run,{value,other}from'./provider.mjs';export default()=>[run(),value()+other()-42]", .provider = "import{value,other}from'./dep.mjs';export{value,other};export default()=>value()", .dep = "export function value(){return 42}export function other(){return 42}" },
    .{ .name = "explicit-from-reexport", .entry = "import run,{value}from'./provider.mjs';export default()=>[run(),value()]", .provider = "import{value}from'./dep.mjs';export{value}from'./dep.mjs';export default()=>value()", .dep = "export function value(){return 42}" },
    .{ .name = "live-variable-after-default-call", .entry = "import run,{value}from'./provider.mjs';export default()=>[run(),value()]", .provider = "import{value,change}from'./dep.mjs';export{value};export default()=>{change();return 42}", .dep = "export let value=()=>42;export function change(){value=()=>43}", .expected = "[42,43]\n" },
    .{ .name = "live-function-after-default-call", .entry = "import run,{value}from'./provider.mjs';export default()=>[run(),value()]", .provider = "import{value,change}from'./dep.mjs';export{value};export default()=>{change();return 42}", .dep = "export function value(){return 42}export function change(){value=()=>43}", .expected = "[42,43]\n" },
    .{ .name = "known-nested-function-statement", .entry = "import run,{value}from'./provider.mjs';export default function(){const first=run();return[first,value()]}", .provider = "import{value}from'./dep.mjs';export{value};export default()=>value()", .dep = "export function value(){return 42}" },
    .{ .name = "named-class-expression-method-scope", .entry = "import run,{value}from'./provider.mjs';const Box=class Inner{read(){return value()}};export default function(){run();return[42,new Box().read()]}", .provider = "import{value}from'./dep.mjs';export{value};export default()=>value()", .dep = "export function value(){return 42}" },
};

const mixedForwardedReadCases = [_]@TypeOf(mixedForwardedRecordCases[0]){
    .{ .name = "stored-function-value", .entry = "import run,{value}from'./provider.mjs';export default()=>{run();const fn=value;return[42,fn()]}", .dep = "export let value=()=>42;export function change(){value=()=>43}", .expected = "[42,43]\n", .provider = "import{value,change}from'./dep.mjs';export{value};export default()=>{change();return 42}" },
    .{ .name = "shorthand-receiver", .entry = "import run,{value}from'./provider.mjs';export default()=>{run();const box={value,marker:43};return[42,box.value()]}", .dep = "export let value=()=>42;export function change(){value=function(){return this.marker}}", .expected = "[42,43]\n", .provider = "import{value,change}from'./dep.mjs';export{value};export default()=>{change();return 42}" },
    .{ .name = "member-receiver", .entry = "import run,{value}from'./provider.mjs';export default()=>[run(),value.read()]", .dep = "export let value=function(){return 42};value.answer=42;value.read=function(){return this.answer};export function change(){value=function(){return 43};value.answer=43;value.read=function(){return this.answer}}", .expected = "[42,43]\n", .provider = "import{value,change}from'./dep.mjs';export{value};export default()=>{change();return 42}" },
    .{ .name = "unbound-tag", .entry = "import run,{value}from'./provider.mjs';export default()=>[run(),value`x`]", .dep = "export let value=function(){return 42};export function change(){value=function(){return this===undefined?43:99}}", .expected = "[42,43]\n", .provider = "import{value,change}from'./dep.mjs';export{value};export default()=>{change();return 42}" },
    .{ .name = "constructor-value", .entry = "import run,{value}from'./provider.mjs';export default()=>[run(),new value().answer]", .dep = "export let value=class{constructor(){this.answer=42}};export function change(){value=class{constructor(){this.answer=43}}}", .expected = "[42,43]\n", .provider = "import{value,change}from'./dep.mjs';export{value};export default()=>{change();return 42}" },
    .{ .name = "same-binding-twice", .entry = "import run,{value}from'./provider.mjs';export default()=>[run(),[value(),value()]]", .dep = "export let value=()=>42;export function change(){let count=42;value=()=>++count}", .expected = "[42,[43,44]]\n", .provider = "import{value,change}from'./dep.mjs';export{value};export default()=>{change();return 42}" },
    .{ .name = "canonical-value-shadow", .entry = "import run,{value as read}from'./provider.mjs';export default()=>{run();function inner(value){return read()}return[42,inner(99)]}", .provider = "import{value,change}from'./dep.mjs';export{value};export default()=>{change();return 42}", .dep = "export let value=()=>42;export function change(){value=()=>43}", .expected = "[42,43]\n" },
    .{ .name = "guard-and-init-shadow", .entry = "import run,{value as read}from'./provider.mjs';export default()=>{run();function inner($zg,init_provider,init_dep,value){return read()}return[42,inner(91,92,93,94)]}", .provider = "import{value,change}from'./dep.mjs';export{value};export default()=>{change();return 42}", .dep = "export let value=()=>42;export function change(){value=()=>43}", .expected = "[42,43]\n" },
};

test "preserved mixed forwarded records evaluate actual providers without replacing value identities" {
    var runtime_failures: usize = 0;
    for (mixedForwardedRecordCases ++ mixedForwardedReadCases) |case| for ([_]@import("../../domain/emission/emitter.zig").EmitOptions.Format{ .esm, .cjs }) |format| for ([_]bool{ false, true }) |guarded| for ([_]bool{ false, true }) |minify| {
        errdefer std.debug.print("mixed runtime {s} {s} guard={} minify={}\n", .{ case.name, @tagName(format), guarded, minify });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "package.json", if (format == .esm) "{\"type\":\"module\"}" else "{\"type\":\"commonjs\"}");
        try writeFile(tmp.dir, "entry.mjs", case.entry);
        try writeFile(tmp.dir, "provider.mjs", case.provider);
        try writeFile(tmp.dir, "dep.mjs", case.dep);
        const entry = try absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const native_script = try std.fmt.allocPrint(std.testing.allocator, "const ns=await import('file://{s}');console.log(JSON.stringify(ns.default()));", .{entry});
        defer std.testing.allocator.free(native_script);
        try expectDefaultRuntimeOutput(native_script, case.expected);
        const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = format, .output_exports = .named, .code_splitting = true, .preserve_modules = true, .strict_execution_order = true, .entry_error_guard = guarded, .minify_identifiers = minify, .minify_syntax = minify, .minify_whitespace = minify };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        const module = graph.getModule(graph.path_to_module.get(entry).?).?;
        for (module.import_bindings) |binding| {
            if (binding.callsite_target != null or binding.is_helper) continue;
            const sid = binding.local_symbol.semanticIndex().?;
            try std.testing.expectEqual(@import("../../../semantic/symbol.zig").SymbolKind.import_binding, module.semantic.?.symbols.items[sid].kind);
            try std.testing.expectEqual(@as(?u32, sid), module.semantic.?.symbol_ids[@backingInt(binding.local_symbol_node.?)]);
            try std.testing.expect(binding.guarded_eager_init_lowered);
        }
        for (output.outputs.?) |file| try writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        const load = if (format == .esm)
            try std.fmt.allocPrint(std.testing.allocator, "await import('file://{s}')", .{emitted})
        else
            try std.fmt.allocPrint(std.testing.allocator, "(await import('node:module')).createRequire(import.meta.url)('{s}')", .{emitted});
        defer std.testing.allocator.free(load);
        const script = try std.fmt.allocPrint(std.testing.allocator, "const ns={s};console.log(JSON.stringify(ns.default()));", .{load});
        defer std.testing.allocator.free(script);
        expectDefaultRuntimeOutput(script, case.expected) catch |err| {
            runtime_failures += 1;
            std.debug.print("mixed runtime failed {s} {s} guard={} minify={} error={s}\n", .{ case.name, @tagName(format), guarded, minify, @errorName(err) });
            for (output.outputs.?) |file| {
                const basename = std.fs.path.basename(file.path);
                if (std.mem.eql(u8, basename, "entry.js") or std.mem.eql(u8, basename, "dep.js")) std.debug.print("mixed emitted {s}:\n{s}\n", .{ basename, file.contents });
            }
        };
    };
    try std.testing.expectEqual(@as(usize, 0), runtime_failures);
}

test "mixed forwarded record beforewalk preserves original alias SID Scope and source roles" {
    const Binding = @import("../../domain/symbol/binding_scanner.zig").ImportBinding;
    const Reference = @import("../../../semantic/symbol.zig").Reference;
    for (mixedForwardedRecordCases) |case| for ([_]@import("../../domain/emission/emitter.zig").EmitOptions.Format{ .esm, .cjs }) |format| for ([_]bool{ false, true }) |guarded| {
        errdefer std.debug.print("mixed beforewalk {s} {s} guard={}\n", .{ case.name, @tagName(format), guarded });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "entry.mjs", case.entry);
        try writeFile(tmp.dir, "provider.mjs", case.provider);
        try writeFile(tmp.dir, "dep.mjs", case.dep);
        const entry = try absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = format, .code_splitting = true, .preserve_modules = true, .entry_error_guard = guarded };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        graph.code_splitting = true;
        graph.preserve_modules = true;
        try graph.build(std.testing.io, &.{entry});
        try std.testing.expectEqual(@as(usize, 0), graph.diagnostics.items.len);
        var linker = @import("../../domain/linking/linker.zig").Linker.init(std.testing.allocator, &graph, format);
        defer linker.deinit();
        linker.setEmitFormat(format, .{ .inline_requires = true, .entry_error_guard = guarded });
        try linker.link();
        linker.populateImportSymbols();
        if (guarded) try @import("../../domain/emission/runtime/runtime_entry_guard_calls.zig").prepareProvider(&graph, std.testing.io);
        const module_index = graph.path_to_module.get(entry).?;
        const before = graph.moduleAtMut(module_index).?;
        const owner = before.semantic.?.captureOwnerToken();
        const original = try std.testing.allocator.dupe(Binding, before.import_bindings);
        defer std.testing.allocator.free(original);
        const references = try std.testing.allocator.dupe(Reference, before.semantic.?.references);
        defer std.testing.allocator.free(references);
        const before_root = before.ast.?.transformed_root orelse @as(@import("../../../parser/ast.zig").NodeIndex, @fromBackingInt(@as(u32, @intCast(before.ast.?.nodes.items.len - 1))));
        const before_contexts = try @import("../../domain/linking/statement_owner_projection.zig").collect(before.parse_arena.?.allocator(), &before.ast.?, before_root);
        var expected_inits: std.AutoHashMapUnmanaged(@import("../../domain/symbol/symbol.zig").SymbolID, void) = .empty;
        defer expected_inits.deinit(std.testing.allocator);
        for (original) |binding| {
            const direct = graph.getModule(before.import_records[binding.import_record_index].resolved).?;
            try expected_inits.put(std.testing.allocator, try direct.esmInitSymbol(), {});
            if (linker.getResolvedBinding(module_index.toU32(), binding.local_span)) |resolved| {
                const canonical = graph.getModule(resolved.canonical.module_index).?;
                try expected_inits.put(std.testing.allocator, try canonical.esmInitSymbol(), {});
            }
        }
        try std.testing.expectEqual(@as(u32, 2), expected_inits.count());
        var alias_reads: usize = 0;
        var known_nested_coordinate = false;
        for (original) |binding| {
            if (binding.kind != .named or binding.importsDefault() or binding.symbol != .alias) continue;
            for (references) |reference| {
                if (@backingInt(reference.symbol_id) == binding.local_symbol.semanticIndex().? and reference.isValueUse()) {
                    alias_reads += 1;
                    if (reference.scope_stmt_idx != Reference.NO_STMT and @backingInt(reference.scope_id) != 0) known_nested_coordinate = true;
                }
            }
        }
        try std.testing.expect(alias_reads > 0);
        if (std.mem.eql(u8, case.name, "known-nested-function-statement") or std.mem.eql(u8, case.name, "named-class-expression-method-scope")) try std.testing.expect(known_nested_coordinate);
        try @import("../../domain/emission/runtime/guarded_import_callsite.zig").lower(&graph, &linker, null);
        const after = graph.getModule(module_index).?;
        try std.testing.expectEqual(owner, after.semantic.?.owner_token);
        for (original, 0..) |binding, index| {
            const current = after.import_bindings[index];
            try std.testing.expect(current.local_symbol.eql(binding.local_symbol));
            try std.testing.expect(current.symbol.eql(binding.symbol));
            try std.testing.expectEqual(binding.local_symbol_node, current.local_symbol_node);
            try std.testing.expectEqual(binding.local_declaration_node, current.local_declaration_node);
            try std.testing.expectEqual(binding.kind, current.kind);
            try std.testing.expect(current.guarded_eager_init_lowered);
            try std.testing.expectEqual(binding.kind == .named and !binding.importsDefault() and binding.symbol == .alias, current.guarded_lazy_calls_lowered);
            const sid = binding.local_symbol.semanticIndex().?;
            try std.testing.expectEqual(@as(?u32, sid), after.semantic.?.symbol_ids[@backingInt(binding.local_symbol_node.?)]);
            try std.testing.expectEqual(@import("../../../semantic/symbol.zig").SymbolKind.import_binding, after.semantic.?.symbols.items[sid].kind);
        }
        for (references) |reference| {
            var matches: usize = 0;
            for (after.semantic.?.references) |current| {
                if (current.node_index != reference.node_index or current.declaration_node_index != reference.declaration_node_index or current.symbol_id != reference.symbol_id) continue;
                matches += 1;
                try std.testing.expectEqual(reference.scope_id, current.scope_id);
                try std.testing.expectEqual(reference.flags, current.flags);
            }
            try std.testing.expectEqual(@as(usize, 1), matches);
        }
        var imported: usize = 0;
        for (after.import_bindings) |binding| {
            const target = binding.callsite_target orelse continue;
            try @import("../../domain/emission/runtime/runtime_callsite_targets.zig").validateTargetRole(&graph, target);
            if (target.role == .esm_init) {
                try std.testing.expect(expected_inits.contains(target.symbol));
                imported += 1;
            } else try std.testing.expect(guarded and target.role == .entry_guard);
        }
        try std.testing.expectEqual(@as(usize, 2), imported);
        var calls: usize = 0;
        var eager_calls: usize = 0;
        var lazy_calls: usize = 0;
        const ast = &after.ast.?;
        const after_contexts = try @import("../../domain/linking/statement_owner_projection.zig").collect(after.parse_arena.?.allocator(), ast, ast.transformed_root.?);
        for (try @import("../../../parser/ast_walk.zig").collectReachableNodeIndices(after.parse_arena.?.allocator(), ast)) |raw| {
            const node = ast.nodes.items[raw];
            if (node.tag != .call_expression) continue;
            const callee = ast.readExtraNode(node.data.extra, 0);
            const callee_sid = after.semantic.?.symbol_ids[@backingInt(callee)] orelse continue;
            for (after.import_bindings) |binding| {
                const target = binding.callsite_target orelse continue;
                if (binding.local_symbol.semanticIndex() != @as(?u32, callee_sid)) continue;
                try std.testing.expectEqual(if (guarded) @import("../../domain/symbol/binding_scanner.zig").CallsiteRole.entry_guard else .esm_init, target.role);
                try std.testing.expectEqual(@as(u32, if (guarded) 1 else 0), ast.readExtra(node.data.extra, 2));
                var found = false;
                for (after.semantic.?.references) |reference| {
                    if (reference.node_index != callee) continue;
                    found = true;
                    try std.testing.expectEqual(after_contexts[@backingInt(callee)].?.stmt_idx, reference.stmt_idx);
                    if (@backingInt(reference.scope_id) == 0) {
                        eager_calls += 1;
                        try std.testing.expect(reference.stmt_idx != Reference.NO_STMT);
                        try std.testing.expectEqual(reference.stmt_idx, reference.scope_stmt_idx);
                    } else {
                        lazy_calls += 1;
                        var original_scope = false;
                        for (references) |source| {
                            if (!source.isValueUse() or source.scope_id != reference.scope_id) continue;
                            for (original) |source_binding| {
                                if (source_binding.kind != .named or source_binding.importsDefault() or source_binding.symbol != .alias or source_binding.local_symbol.semanticIndex() != @as(?u32, @backingInt(source.symbol_id))) continue;
                                const context = before_contexts[@backingInt(source.node_index)] orelse continue;
                                if (source.scope_stmt_idx == reference.scope_stmt_idx and reference.stmt_idx == context.stmt_idx + 1) original_scope = true;
                            }
                        }
                        try std.testing.expect(original_scope);
                    }
                }
                try std.testing.expect(found);
                calls += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), eager_calls);
        try std.testing.expectEqual(alias_reads * 2, lazy_calls);
        try std.testing.expectEqual(1 + alias_reads * 2, calls);
    };
}

test "mixed forwarded generic reads clone exact source identities and keep shorthand keys static" {
    const Reference = @import("../../../semantic/symbol.zig").Reference;
    const ScopeId = @import("../../../semantic/scope.zig").ScopeId;
    for (mixedForwardedReadCases) |case| for ([_]@import("../../domain/emission/emitter.zig").EmitOptions.Format{ .esm, .cjs }) |format| for ([_]bool{ false, true }) |guarded| {
        errdefer std.debug.print("mixed generic beforewalk {s} {s} guard={}\n", .{ case.name, @tagName(format), guarded });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFile(tmp.dir, "entry.mjs", case.entry);
        try writeFile(tmp.dir, "provider.mjs", case.provider);
        try writeFile(tmp.dir, "dep.mjs", case.dep);
        const entry = try absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const options: @import("../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = format, .code_splitting = true, .preserve_modules = true, .entry_error_guard = guarded };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        graph.code_splitting = true;
        graph.preserve_modules = true;
        try graph.build(std.testing.io, &.{entry});
        try std.testing.expectEqual(@as(usize, 0), graph.diagnostics.items.len);
        var linker = @import("../../domain/linking/linker.zig").Linker.init(std.testing.allocator, &graph, format);
        defer linker.deinit();
        linker.setEmitFormat(format, .{ .inline_requires = true, .entry_error_guard = guarded });
        try linker.link();
        linker.populateImportSymbols();
        if (guarded) try @import("../../domain/emission/runtime/runtime_entry_guard_calls.zig").prepareProvider(&graph, std.testing.io);
        const module_index = graph.path_to_module.get(entry).?;
        const before = graph.moduleAtMut(module_index).?;
        const owner = before.semantic.?.captureOwnerToken();
        var selected: ?usize = null;
        for (before.import_bindings, 0..) |binding, index| if (binding.kind == .named and !binding.importsDefault()) {
            selected = index;
        };
        const original = before.import_bindings[selected.?];
        try std.testing.expect(original.symbol == .alias);
        const sid = original.local_symbol.semanticIndex().?;
        const references = try std.testing.allocator.dupe(Reference, before.semantic.?.references);
        defer std.testing.allocator.free(references);
        var scopes: std.AutoHashMapUnmanaged(ScopeId, usize) = .empty;
        defer scopes.deinit(std.testing.allocator);
        var read_count: usize = 0;
        for (references) |reference| {
            if (@backingInt(reference.symbol_id) != sid or !reference.isValueUse()) continue;
            const slot = try scopes.getOrPut(std.testing.allocator, reference.scope_id);
            if (!slot.found_existing) slot.value_ptr.* = 0;
            slot.value_ptr.* += 1;
            read_count += 1;
        }
        try std.testing.expect(read_count > 0);
        var expected_retagged = read_count;
        var shorthand: ?@import("../../../parser/ast.zig").NodeIndex = null;
        for (try @import("../../../parser/ast_walk.zig").collectReachableNodeIndices(before.parse_arena.?.allocator(), &before.ast.?)) |raw| {
            const node = before.ast.?.nodes.items[raw];
            if (node.tag == .call_expression) {
                const callee = before.ast.?.readExtraNode(node.data.extra, 0);
                if (before.ast.?.getNode(callee).tag == .identifier_reference and before.semantic.?.symbol_ids[@backingInt(callee)] == @as(?u32, sid)) expected_retagged -= 1;
            }
            if (node.tag == .object_property and node.data.binary.right.isNone() and before.semantic.?.symbol_ids[@backingInt(node.data.binary.left)] == @as(?u32, sid)) shorthand = @fromBackingInt(raw);
        }
        if (std.mem.eql(u8, case.name, "shorthand-receiver")) try std.testing.expect(shorthand != null);
        if (std.mem.eql(u8, case.name, "same-binding-twice")) try std.testing.expectEqual(@as(usize, 2), read_count);
        try @import("../../domain/emission/runtime/guarded_import_callsite.zig").lower(&graph, &linker, null);
        const after = graph.getModule(module_index).?;
        try std.testing.expectEqual(owner, after.semantic.?.owner_token);
        const current = after.import_bindings[selected.?];
        try std.testing.expect(current.symbol.eql(original.symbol));
        try std.testing.expect(current.local_symbol.eql(original.local_symbol));
        try std.testing.expectEqual(original.local_symbol_node, current.local_symbol_node);
        try std.testing.expect(current.guarded_eager_init_lowered and current.guarded_lazy_calls_lowered);
        try std.testing.expectEqual(@import("../../../semantic/symbol.zig").SymbolKind.import_binding, after.semantic.?.symbols.items[sid].kind);
        var current_scopes: std.AutoHashMapUnmanaged(ScopeId, usize) = .empty;
        defer current_scopes.deinit(std.testing.allocator);
        var current_reads: usize = 0;
        for (after.semantic.?.references) |reference| {
            if (@backingInt(reference.symbol_id) != sid or !reference.isValueUse()) continue;
            try std.testing.expect(reference.flags.read and !reference.flags.write);
            try std.testing.expect(after.ast.?.getNode(reference.node_index).tag == .identifier_reference);
            try std.testing.expectEqual(@as(?u32, sid), after.semantic.?.symbol_ids[@backingInt(reference.node_index)]);
            const slot = try current_scopes.getOrPut(std.testing.allocator, reference.scope_id);
            if (!slot.found_existing) slot.value_ptr.* = 0;
            slot.value_ptr.* += 1;
            current_reads += 1;
        }
        try std.testing.expectEqual(read_count, current_reads);
        try std.testing.expectEqual(scopes.count(), current_scopes.count());
        var iterator = scopes.iterator();
        while (iterator.next()) |slot| try std.testing.expectEqual(@as(?usize, slot.value_ptr.*), current_scopes.get(slot.key_ptr.*));
        var retagged: usize = 0;
        for (references) |reference| {
            if (@backingInt(reference.symbol_id) != sid or !reference.isValueUse()) continue;
            if (after.ast.?.getNode(reference.node_index).tag != .sequence_expression) continue;
            retagged += 1;
            try std.testing.expect(after.semantic.?.symbol_ids[@backingInt(reference.node_index)] == null);
            for (after.semantic.?.references) |row| try std.testing.expect(row.node_index != reference.node_index);
        }
        try std.testing.expectEqual(expected_retagged, retagged);
        if (shorthand) |property| {
            const node = after.ast.?.getNode(property);
            const key = node.data.binary.left;
            try std.testing.expect(after.ast.?.getNode(key).tag == .identifier_reference);
            try std.testing.expect(after.semantic.?.symbol_ids[@backingInt(key)] == null);
            for (after.semantic.?.references) |row| try std.testing.expect(row.node_index != key);
            try std.testing.expect(!node.data.binary.right.isNone());
        }
    };
}
