const std = @import("std");
const helpers = @import("helpers.zig");
const e2e = helpers.e2e;
const e2eCJS = helpers.e2eCJS;
const e2eJSX = helpers.e2eJSX;
const e2eFull = helpers.e2eFull;
const e2eWithOptions = helpers.e2eWithOptions;
const e2eSourceMap = helpers.e2eSourceMap;
const TransformOptions = helpers.TransformOptions;
const CodegenOptions = helpers.CodegenOptions;
const compat = helpers.compat;
const e2eEngine = helpers.e2eEngine;
const e2eFlow = helpers.e2eFlow;
const e2eFlowModule = helpers.e2eFlowModule;
const e2eJSXAutomatic = helpers.e2eJSXAutomatic;
const e2eJSXDev = helpers.e2eJSXDev;

// 엔진 타겟 통합 테스트
// ============================================================

// --- 엔진 타겟: arrow function ---

test "engine target: chrome48 → arrow 다운레벨링" {
    var r = try e2eEngine(std.testing.allocator, "const f = () => 1;", &.{.{ .engine = .chrome, .major = 48 }});
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "function") != null);
}

test "engine target: chrome49 → arrow 유지" {
    var r = try e2eEngine(std.testing.allocator, "const f = () => 1;", &.{.{ .engine = .chrome, .major = 49 }});
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "=>") != null);
}

// --- 엔진 타겟: nullish coalescing ---

test "engine target: chrome79 → ?? 다운레벨링" {
    var r = try e2eEngine(std.testing.allocator, "const x = a ?? b;", &.{.{ .engine = .chrome, .major = 79 }});
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "!=null") != null);
}

test "engine target: chrome80 → ?? 유지" {
    var r = try e2eEngine(std.testing.allocator, "const x = a ?? b;", &.{.{ .engine = .chrome, .major = 80 }});
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "??") != null);
}

// --- 엔진 타겟: optional chaining ---

test "engine target: chrome90 → ?. 다운레벨링" {
    var r = try e2eEngine(std.testing.allocator, "const x = a?.b;", &.{.{ .engine = .chrome, .major = 90 }});
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "void 0") != null);
}

test "engine target: chrome91 → ?. 유지" {
    var r = try e2eEngine(std.testing.allocator, "const x = a?.b;", &.{.{ .engine = .chrome, .major = 91 }});
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "?.") != null);
}

// --- 엔진 타겟: async/await ---

test "engine target: chrome54 → async 다운레벨링" {
    var r = try e2eEngine(std.testing.allocator, "async function foo() { await x; }", &.{.{ .engine = .chrome, .major = 54 }});
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__async") != null);
}

test "engine target: chrome55 → async 유지" {
    var r = try e2eEngine(std.testing.allocator, "async function foo() { await x; }", &.{.{ .engine = .chrome, .major = 55 }});
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "async") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__async") == null);
}

// --- 엔진 타겟: 복합 타겟 교집합 ---

test "engine target: chrome91+safari13 → safari가 ?? 미지원이므로 다운레벨링" {
    // chrome91: ?? 지원 (80), safari13.0: ?? 미지원 (13.1부터)
    var r = try e2eEngine(std.testing.allocator, "const x = a ?? b;", &.{
        .{ .engine = .chrome, .major = 91 },
        .{ .engine = .safari, .major = 13, .minor = 0 },
    });
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "!=null") != null);
}

test "engine target: chrome91+safari13.1 → 둘 다 ?? 지원, 유지" {
    var r = try e2eEngine(std.testing.allocator, "const x = a ?? b;", &.{
        .{ .engine = .chrome, .major = 91 },
        .{ .engine = .safari, .major = 13, .minor = 1 },
    });
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "??") != null);
}

// --- 엔진 타겟: feature 독립성 (한 feature만 다운레벨링, 나머지 유지) ---

test "engine target: chrome80 → ??는 유지하지만 ?.는 다운레벨링" {
    var r = try e2eEngine(std.testing.allocator, "const x = a ?? b; const y = c?.d;", &.{
        .{ .engine = .chrome, .major = 80 },
    });
    defer r.deinit();
    // ?? (chrome80 지원) → 유지
    try std.testing.expect(std.mem.indexOf(u8, r.output, "??") != null);
    // ?. (chrome91 미만) → 다운레벨링
    try std.testing.expect(std.mem.indexOf(u8, r.output, "void 0") != null);
}

// --- 엔진 타겟: safari minor 버전 정밀도 ---

test "engine target: safari11.0 → object spread 미지원 (11.1부터)" {
    var r = try e2eEngine(std.testing.allocator, "const x = { ...obj };", &.{
        .{ .engine = .safari, .major = 11, .minor = 0 },
    });
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__spreadValues") != null);
}

test "engine target: safari11.1 → object spread 지원" {
    var r = try e2eEngine(std.testing.allocator, "const x = { ...obj };", &.{
        .{ .engine = .safari, .major = 11, .minor = 1 },
    });
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "...") != null);
}

// ============================================================
// JSX Runtime 모드 테스트
// ============================================================

test "JSX automatic: simple element" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <div id=\"app\">hello</div>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsx(\"div\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: \"hello\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "id: \"app\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "import { jsx as _jsx") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "\"react/jsx-runtime\"") != null);
}

test "JSX automatic: multiple children uses jsxs" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <div><span>a</span><span>b</span></div>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsxs(\"div\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: [") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "import { jsx as _jsx, jsxs as _jsxs") != null);
}

test "JSX automatic: fragment" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <><span>a</span><span>b</span></>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsxs(_Fragment") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "Fragment as _Fragment") != null);
}

test "JSX automatic: key is separated from props" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <App key=\"k\" name=\"zntc\" />;");
    defer r.deinit();
    // key는 3번째 인수로 분리
    try std.testing.expect(std.mem.indexOf(u8, r.output, "{ name: \"zntc\" }, \"k\"") != null);
    // key는 props에 없어야 함
    try std.testing.expect(std.mem.indexOf(u8, r.output, "key:") == null);
}

test "JSX automatic: self-closing no children" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <br />;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsx(\"br\", {})") != null);
}

test "JSX automatic: custom import source" {
    var r = try e2eFull(std.testing.allocator, "const x = <div />;", .{
        .jsx_transform = true,
        .jsx_runtime = .automatic,
        .jsx_import_source = "preact",
    }, .{}, ".tsx");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "\"preact/jsx-runtime\"") != null);
}

test "JSX dev: source info included" {
    var r = try e2eJSXDev(std.testing.allocator, "const x = <div>hello</div>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsxDEV(\"div\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "fileName: \"test.tsx\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "lineNumber: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "columnNumber: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, ", this)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "\"react/jsx-dev-runtime\"") != null);
}

test "JSX dev: isStaticChildren true for multiple children" {
    var r = try e2eJSXDev(std.testing.allocator, "const x = <div><a/><b/></div>;");
    defer r.deinit();
    // 다수 children → isStaticChildren = true
    try std.testing.expect(std.mem.indexOf(u8, r.output, ", true, {") != null);
}

test "JSX dev: isStaticChildren false for single child" {
    var r = try e2eJSXDev(std.testing.allocator, "const x = <div><a/></div>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, ", false, {") != null);
}

test "JSX classic: custom factory" {
    var r = try e2eFull(std.testing.allocator, "const x = <div />;", .{
        .jsx_transform = true,
        .jsx_factory = "h",
        .jsx_fragment = "Fragment",
    }, .{ .minify_whitespace = true }, ".tsx");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "h(\"div\"") != null);
    // React.createElement가 아닌 h 사용
    try std.testing.expect(std.mem.indexOf(u8, r.output, "React.createElement") == null);
}

test "JSX classic: custom fragment factory" {
    var r = try e2eFull(std.testing.allocator, "const x = <>hello</>;", .{
        .jsx_transform = true,
        .jsx_factory = "h",
        .jsx_fragment = "Fragment",
    }, .{ .minify_whitespace = true }, ".tsx");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "h(Fragment,") != null);
}

// --- automatic 모드: 누락 케이스 ---

test "JSX automatic: spread attribute" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <div {...props} id=\"a\" />;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "...props") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "id: \"a\"") != null);
}

test "JSX automatic: nested elements" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <div><span><b>deep</b></span></div>;");
    defer r.deinit();
    // 바깥: 단일 child → _jsx, 안쪽도 단일 → _jsx
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsx(\"div\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsx(\"span\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsx(\"b\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: \"deep\"") != null);
}

test "JSX automatic: expression child" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <div>{value}</div>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: value") != null);
}

test "JSX automatic: text and element mixed children" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <p>hello <b>world</b></p>;");
    defer r.deinit();
    // 다수 children → _jsxs + children 배열
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsxs(\"p\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: [") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "\"hello \"") != null);
}

test "JSX automatic: component (uppercase tag)" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <MyComponent title=\"t\">child</MyComponent>;");
    defer r.deinit();
    // 대문자 태그는 문자열이 아닌 식별자로 출력
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsx(MyComponent") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "\"MyComponent\"") == null);
}

test "JSX automatic: empty fragment" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <></>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsx(_Fragment, {})") != null);
}

test "JSX automatic: classic mode does NOT inject import" {
    var r = try e2eJSX(std.testing.allocator, "const x = <div />;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "import {") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "React.createElement") != null);
}

test "JSX automatic: no JSX usage means no import" {
    // JSX가 없는 파일에서는 import 미주입
    var r = try e2eFull(std.testing.allocator, "const x = 42;", .{
        .jsx_transform = true,
        .jsx_runtime = .automatic,
        .jsx_import_source = "react",
    }, .{}, ".tsx");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "import {") == null);
}

// --- dev 모드: 누락 케이스 ---

test "JSX dev: key in dev mode" {
    var r = try e2eJSXDev(std.testing.allocator, "const x = <Item key=\"k\" id=\"1\" />;");
    defer r.deinit();
    // key는 3번째 인수, props에서 제거
    try std.testing.expect(std.mem.indexOf(u8, r.output, "{ id: \"1\" }, \"k\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "key:") == null);
}

test "JSX dev: fragment with children" {
    var r = try e2eJSXDev(std.testing.allocator, "const x = <><a/><b/></>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsxDEV(_Fragment") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: [") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, ", true, {") != null);
}

test "JSX dev: empty element has correct source info" {
    var r = try e2eJSXDev(std.testing.allocator, "const x = <br />;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsxDEV(\"br\", {}") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "fileName: \"test.tsx\"") != null);
}

test "JSX dev: custom import source" {
    var r = try e2eFull(std.testing.allocator, "const x = <div />;", .{
        .jsx_transform = true,
        .jsx_runtime = .automatic_dev,
        .jsx_import_source = "preact",
        .jsx_filename = "app.tsx",
    }, .{}, ".tsx");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "\"preact/jsx-dev-runtime\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "fileName: \"app.tsx\"") != null);
}

// --- classic 모드: 누락 케이스 ---

test "JSX classic: spread attribute preserved" {
    var r = try e2eJSX(std.testing.allocator, "const x = <div {...props} />;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "...props") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "React.createElement") != null);
}

test "JSX classic: expression child" {
    var r = try e2eJSX(std.testing.allocator, "const x = <div>{val}</div>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "React.createElement(\"div\",null,val)") != null);
}

test "JSX classic: component uppercase" {
    var r = try e2eJSX(std.testing.allocator, "const x = <App name=\"z\" />;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "React.createElement(App,{name:\"z\"})") != null);
    // App은 문자열이 아닌 식별자
    try std.testing.expect(std.mem.indexOf(u8, r.output, "\"App\"") == null);
}

// ============================================================
// None-node safety: transformer/codegen must not crash on .none NodeIndex
// These tests ensure Flow type stripping produces valid AST without
// index-out-of-bounds panics (previously crashed with index 4294967295).
// ============================================================

test "Flow: import typeof does not crash" {
    // import typeof * as Foo from './bar' — Flow type-only import, should be stripped
    var r = try e2eFlowModule(std.testing.allocator,
        \\import typeof * as Foo from './bar';
        \\console.log("hello");
    );
    defer r.deinit();
    // import typeof should be removed, only console.log remains
    try std.testing.expect(std.mem.indexOf(u8, r.output, "import") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "console.log") != null);
}

test "Flow: import typeof named does not crash" {
    var r = try e2eFlowModule(std.testing.allocator,
        \\import typeof { Foo, Bar } from './baz';
        \\export const x = 1;
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "import") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "x=1") != null);
}

test "Flow: type alias with object type does not crash codegen" {
    var r = try e2eFlowModule(std.testing.allocator,
        \\type Props = { name: string, age: number };
        \\const x = 42;
    );
    defer r.deinit();
    // Flow type alias should be stripped
    try std.testing.expect(std.mem.indexOf(u8, r.output, "Props") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "42") != null);
}

test "Flow: mixed import type and value import does not crash" {
    var r = try e2eFlowModule(std.testing.allocator,
        \\import typeof * as API from './api';
        \\import { useState } from 'react';
        \\const x = useState(0);
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "useState") != null);
}

test "Flow: class with typed methods does not crash transformer" {
    var r = try e2eFlowModule(std.testing.allocator,
        \\class Foo {
        \\  bar(x: string): number { return 1; }
        \\}
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "class Foo") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "bar") != null);
}

// ============================================================
// Flow: component declaration → props destructuring
// ============================================================

test "Flow: component with ref → React.forwardRef" {
    var r = try e2eFlow(std.testing.allocator,
        \\component View(ref, ...props: any) {
        \\  return null;
        \\}
    );
    defer r.deinit();
    // component View(ref, ...props) →
    //   function View_withRef({...props}, ref) { ... }
    //   const View = React.forwardRef(View_withRef);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "function View_withRef(") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "React.forwardRef(View_withRef)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "const View") != null);
    // ref는 두 번째 파라미터
    try std.testing.expect(std.mem.indexOf(u8, r.output, "},ref)") != null or
        std.mem.indexOf(u8, r.output, "}, ref)") != null or
        std.mem.indexOf(u8, r.output, " },ref)") != null);
}

test "Flow: component without ref → plain function" {
    var r = try e2eFlow(std.testing.allocator,
        \\component Bar(name: string, age: number) {
        \\  return null;
        \\}
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "function Bar(") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "forwardRef") == null);
}

test "Flow: component rest only → single param" {
    var r = try e2eFlow(std.testing.allocator,
        \\component Baz(...props: any) {
        \\  return null;
        \\}
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "function Baz(props)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "forwardRef") == null);
}

test "Flow: component param with type annotation stripped" {
    var r = try e2eFlow(std.testing.allocator,
        \\component Foo(name: string, count: number) {
        \\  return null;
        \\}
    );
    defer r.deinit();
    // 타입 어노테이션이 제거되어야 함
    try std.testing.expect(std.mem.indexOf(u8, r.output, "string") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "number") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "name:name") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "count:count") != null);
}

test "Flow: component param with default value" {
    var r = try e2eFlow(std.testing.allocator,
        \\component Foo(x: number = 42) {
        \\  return x;
        \\}
    );
    defer r.deinit();
    // default가 보존되어야 함
    try std.testing.expect(std.mem.indexOf(u8, r.output, "42") != null);
    // 타입 어노테이션은 제거
    try std.testing.expect(std.mem.indexOf(u8, r.output, "number") == null);
}

test "Flow: component param with complex type annotation" {
    var r = try e2eFlow(std.testing.allocator,
        \\component Bar(cb: (x: string) => void = defaultCb) {
        \\  return null;
        \\}
    );
    defer r.deinit();
    // 함수 타입 어노테이션 제거, default 보존
    try std.testing.expect(std.mem.indexOf(u8, r.output, "defaultCb") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "=> void") == null);
}

// ============================================================

// 회귀(#4109): 자식이 spread child 하나뿐이면 object property value 위치에 bare
// spread 가 와서 SyntaxError(`children: ...arr`)였다. esbuild 처럼 [...arr] 로 감싸고
// spread children 은 static 이므로 _jsxs 로 승격한다.
test "JSX automatic: spread-only child wraps in array and uses jsxs (#4109)" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <Foo>{...arr}</Foo>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: [...arr]") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsxs(Foo") != null);
    // invalid 한 bare spread(`children: ...arr`)가 없어야 함
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: ...arr") == null);
}

test "JSX automatic: downlevels spread-only child for ES5" {
    var r = try helpers.e2eJSXAutomaticTarget(
        std.testing.allocator,
        "const arr = [1, 2]; const x = <Foo>{...arr}</Foo>;",
        .es5,
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "...arr") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children:[].concat") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__toConsumableArray(arr)") != null);
}

test "JSX automatic: fills array holes in downlevel spread children" {
    var r = try helpers.e2eJSXAutomaticTarget(
        std.testing.allocator,
        "const result = <div>{...[, 1]}</div>;",
        .es5,
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "...[, 1]") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children:[].concat([void 0,1])") != null);
}

test "JSX automatic: key-after-spread fallback downlevels spread child for ES5" {
    var r = try helpers.e2eJSXAutomaticTarget(
        std.testing.allocator,
        "const props = {}; const label = \"literal\"; const count = 2; const member = { deep: { value: \"M\" }, \"undefined\": \"U\" }; const memberKey = \"deep\"; const items = [1, 2]; const result = <Comp {...props} {...{ id: label, count: count, memberValue: member[memberKey].value, templateValue: member[`undefined`], voidTemplateValue: member[void (`unused`)], voidPrimitiveValue: member[void (true)], voidZeroValue: member[void (0)], undefinedKeyValue: member[undefined], optional: undefined, unset: void 0 }} key=\"k\"><span />{...items}<i /></Comp>;",
        .es5,
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "...props") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "...items") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__suspensionInvoke(_createElement,void 0,[].concat(") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__toConsumableArray(items)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "<span") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "<i") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsx(\"span\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsx(\"i\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "id:label") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "count:count") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "optional:undefined") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "unset:void 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "memberValue:member[memberKey].value") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "templateValue:member") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "voidTemplateValue:member[void") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "voidPrimitiveValue:member[void") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "voidZeroValue:member[void") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "undefinedKeyValue:member[undefined]") != null);
}

test "JSX automatic: downlevel spread child preserves surrounding child order" {
    var r = try helpers.e2eJSXAutomaticTarget(
        std.testing.allocator,
        "const arr = [2, 3]; function before() { return 1; } const x = <Foo>{before()}{...arr}{before()}</Foo>;",
        .es5,
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "...arr") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "[].concat([before()],__toConsumableArray(arr),[before()])") != null);
}

test "JSX automatic dev and fragment downlevel spread children" {
    var dev = try e2eFull(std.testing.allocator, "const items = [1, 2]; const result = <div>{...items}</div>;", .{
        .jsx_transform = true,
        .jsx_runtime = .automatic_dev,
        .jsx_filename = "spread.tsx",
        .unsupported = compat.fromESTarget(.es5),
    }, .{ .minify_whitespace = true }, ".tsx");
    defer dev.deinit();
    try std.testing.expect(std.mem.indexOf(u8, dev.output, "...items") == null);
    try std.testing.expect(std.mem.indexOf(u8, dev.output, "children:[].concat") != null);
    try std.testing.expect(std.mem.indexOf(u8, dev.output, "undefined,true") != null);
    try std.testing.expect(std.mem.indexOf(u8, dev.output, "_jsxDEV") != null);

    var dev_key_fallback = try e2eFull(
        std.testing.allocator,
        "const label = \"dev\"; const member = { deep: { value: \"M\" }, \"undefined\": \"U\" }; const memberKey = \"deep\"; const items = [1, 2]; const result = <Comp {...{ id: label, memberValue: member[memberKey].value, templateValue: member[`undefined`], voidTemplateValue: member[void (`unused`)], voidPrimitiveValue: member[void (true)], voidZeroValue: member[void (0)], undefinedKeyValue: member[undefined], optional: undefined, unset: void 0 }} key=\"k\"><span />{...items}</Comp>;",
        .{
            .jsx_transform = true,
            .jsx_runtime = .automatic_dev,
            .jsx_filename = "spread.tsx",
            .unsupported = compat.fromESTarget(.es5),
        },
        .{ .minify_whitespace = true },
        ".tsx",
    );
    defer dev_key_fallback.deinit();
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "...items") == null);
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "__suspensionInvoke(_createElement,void 0,[].concat(") != null);
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "__toConsumableArray(items)") != null);
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "<span") == null);
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "_jsxDEV(\"span\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "id:label") != null);
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "optional:undefined") != null);
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "unset:void 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "memberValue:member[memberKey].value") != null);
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "templateValue:member") != null);
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "voidTemplateValue:member[void") != null);
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "voidPrimitiveValue:member[void") != null);
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "voidZeroValue:member[void") != null);
    try std.testing.expect(std.mem.indexOf(u8, dev_key_fallback.output, "undefinedKeyValue:member[undefined]") != null);

    var fragment = try helpers.e2eJSXAutomaticTarget(
        std.testing.allocator,
        "const items = [1, 2]; const result = <>{...items}</>;",
        .es5,
    );
    defer fragment.deinit();
    try std.testing.expect(std.mem.indexOf(u8, fragment.output, "...items") == null);
    try std.testing.expect(std.mem.indexOf(u8, fragment.output, "children:[].concat") != null);
    try std.testing.expect(std.mem.indexOf(u8, fragment.output, "_jsxs(_Fragment") != null);
}

test "JSX classic: downlevels spread child call arguments for ES5" {
    var r = try helpers.e2eJSXClassicTarget(
        std.testing.allocator,
        "const arr = [1, 2]; const x = <Foo>{...arr}</Foo>;",
        .es5,
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "...arr") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__suspensionInvoke((_a=React).createElement,_a,[].concat(") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__toConsumableArray(arr)") != null);
}

test "JSX classic: downlevels spread props and child in the same element" {
    var r = try helpers.e2eJSXClassicTarget(
        std.testing.allocator,
        "const props = { id: 'spread-props' }; const arr = [1, 2]; const x = <Foo {...props}>{...arr}</Foo>;",
        .es5,
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "...props") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "...arr") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__spreadValues({},props)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__suspensionInvoke((_a=React).createElement,_a,[].concat(") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__toConsumableArray(arr)") != null);
}

test "JSX classic: downlevels static literal spread props with spread child" {
    var r = try helpers.e2eJSXClassicTarget(
        std.testing.allocator,
        "const label = 'literal'; const count = 2; const member = { deep: { value: 'M' }, 'undefined': 'U' }; const memberKey = 'deep'; const arr = [1, 2]; const x = <Foo {...{ id: label, count: count, memberValue: member[memberKey].value, templateValue: member[`undefined`], voidTemplateValue: member[void (`unused`)], voidPrimitiveValue: member[void (true)], voidZeroValue: member[void (0)], undefinedKeyValue: member[undefined], optional: undefined, unset: void 0 }}>{...arr}</Foo>;",
        .es5,
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "...arr") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__suspensionInvoke((_a=React).createElement,_a,[].concat(") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__toConsumableArray(arr)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__spreadValues") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "id:label") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "count:count") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "optional:undefined") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "unset:void 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "memberValue:member[memberKey].value") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "templateValue:member") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "voidTemplateValue:member[void") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "voidPrimitiveValue:member[void") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "voidZeroValue:member[void") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "undefinedKeyValue:member[undefined]") != null);
}

test "JSX classic: retains detached spread props with a different spread child" {
    var r = try helpers.e2eJSXClassicTarget(
        std.testing.allocator,
        "const items = [1, 2]; const one = <Foo {...{ id: 'literal' }} />; const two = <Bar>{...items}</Bar>;",
        .es5,
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "...items") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__suspensionInvoke((_a=React).createElement,_a,[].concat(") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__toConsumableArray(items)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "__spreadValues") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "id:\"literal\"") != null);
}

test "JSX classic: spread child call preserves surrounding arguments and fragments" {
    var mixed = try helpers.e2eJSXClassicTarget(
        std.testing.allocator,
        "const arr = [2, 3]; function before() { return 1; } const x = <Foo><span />{before()}{...arr}{before()}</Foo>;",
        .es5,
    );
    defer mixed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, mixed.output, "...arr") == null);
    try std.testing.expect(std.mem.indexOf(u8, mixed.output, "[].concat([Foo,null,React.createElement(\"span\",null),before()],__toConsumableArray(arr),[before()])") != null);

    var fragment = try helpers.e2eJSXClassicTarget(
        std.testing.allocator,
        "const arr = [1, 2]; const x = <>{...arr}</>;",
        .es5,
    );
    defer fragment.deinit();
    try std.testing.expect(std.mem.indexOf(u8, fragment.output, "...arr") == null);
    try std.testing.expect(std.mem.indexOf(u8, fragment.output, "__suspensionInvoke((_a=React).createElement,_a,[].concat(") != null);
    try std.testing.expect(std.mem.indexOf(u8, fragment.output, "React.Fragment") != null);
}

test "JSX automatic: fragment spread-only child wraps in array (#4109)" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <>{...arr}</>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: [...arr]") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsxs(_Fragment") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: ...arr") == null);
}

test "JSX dev: spread-only child wraps in array, isStaticChildren true (#4109)" {
    var r = try e2eJSXDev(std.testing.allocator, "const x = <Foo>{...arr}</Foo>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: [...arr]") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: ...arr") == null);
    // key 자리 undefined 다음 isStaticChildren=true
    try std.testing.expect(std.mem.indexOf(u8, r.output, "undefined, true,") != null);
}

// 회귀(#4109): 단일 일반 child 는 그대로 단일 값 _jsx 유지 (배열 미사용)
test "JSX automatic: single non-spread child stays as scalar jsx (#4109)" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <Foo>{a}</Foo>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "_jsx(Foo") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: a") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "children: [") == null);
}

// 회귀(#4110): 값 없는 key 속성(`<div key>`)은 다른 속성처럼 boolean true 로
// 정규화되어 positional key 슬롯을 유지해야 한다. 정규화 없이 .none 이면 codegen 이
// .none 인자를 통째로 skip 해 _jsxDEV 의 positional 인자(key/isStaticChildren/
// source/this)가 한 칸씩 시프트됐다.
test "JSX dev: valueless key normalizes to true without arg shift (#4110)" {
    var r = try e2eJSXDev(std.testing.allocator, "const x = <div key>{y}</div>;");
    defer r.deinit();
    // key=true 가 3번째 positional 인자, isStaticChildren(false)가 4번째 (시프트 없음)
    try std.testing.expect(std.mem.indexOf(u8, r.output, "{ children: y }, true, false,") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, ", this)") != null);
}

test "JSX automatic: valueless key normalizes to true (#4110)" {
    var r = try e2eJSXAutomatic(std.testing.allocator, "const x = <div key>{y}</div>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "{ children: y }, true)") != null);
}

test "JSX dev: keyed value still works (#4110 regression guard)" {
    var r = try e2eJSXDev(std.testing.allocator, "const x = <div key=\"k\">{y}</div>;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "{ children: y }, \"k\", false,") != null);
}

// ============================================================
// #4470 — `--jsx=preserve` 는 JSX 를 AST 로 출력한다 (소스 원문 복사 X)
// ============================================================
//
// 예전엔 JSX 서브트리를 `writeNodeSpan` 으로 통째 복사해서, JSX 안에서만
// rename / TS strip / define 치환이 전부 무시됐다. 게다가 transformer 가
// container/text 만 `jsx_transform` 게이트로 lowering 해 `<div>{x}</div>` 가
// `<div>"..."x</div>` 같은 깨진 JSX 로 나갔다.

fn e2ePreserve(allocator: std.mem.Allocator, source: []const u8) !helpers.TestResult {
    return helpers.e2eFull(allocator, source, .{
        .jsx_transform = true,
        .jsx_runtime = .preserve,
    }, .{}, ".tsx");
}

test "#4470 preserve: JSX text / expression container 가 보존된다" {
    var r = try e2ePreserve(std.testing.allocator,
        \\const cls = "c";
        \\export const v = <div a="x">hello {cls} world<br /></div>;
    );
    defer r.deinit();
    // 텍스트는 원문, 표현식은 중괄호 유지.
    try std.testing.expect(std.mem.indexOf(u8, r.output, "hello {cls} world") != null);
    // 옛 버그: 텍스트가 string_literal 로 lowering 돼 따옴표가 붙었다.
    try std.testing.expect(std.mem.indexOf(u8, r.output, "\"hello ") == null);
}

test "#4470 preserve: attribute 의 중괄호가 유지된다" {
    var r = try e2ePreserve(std.testing.allocator,
        \\const n = 1;
        \\export const v = <div a={n} b="lit" c />;
    );
    defer r.deinit();
    // 파서가 `{}` 를 소비하므로 codegen 이 다시 만들어야 한다 — `a=n` 이면 문법 파손.
    try std.testing.expect(std.mem.indexOf(u8, r.output, "a={n}") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "b=\"lit\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "c ") != null or
        std.mem.indexOf(u8, r.output, "c/>") != null);
}

test "#4470 preserve: JSX 안의 TypeScript 어노테이션이 strip 된다" {
    var r = try e2ePreserve(std.testing.allocator,
        \\const cls = "c";
        \\export const v = <div t={cls as string} />;
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "as string") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "t={cls}") != null);
}

test "#4470 preserve: fragment / spread / member 태그" {
    var r = try e2ePreserve(std.testing.allocator,
        \\const rest = { z: 1 };
        \\const NS = { Panel: null };
        \\export const v = <NS.Panel {...rest}><>{1}</></NS.Panel>;
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "<NS.Panel") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "{...rest}") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "<>{1}</>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "</NS.Panel>") != null);
}
