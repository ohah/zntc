//! Fixture 기반 E2E 테스트
//!
//! `src/fixtures/transform/` 의 입력을 파싱 → 변환 → 코드젠한 결과를 기대 출력 파일과 비교한다.
//!
//!   <name>.input.ts     → TS 소스
//!   <name>.expected.js  → ESM 출력 (공백 축소)
//!   <name>.expected.cjs → CJS 출력 (공백 축소)

const std = @import("std");
const helpers = @import("codegen/codegen_test/helpers.zig");

fn expectFixture(comptime name: []const u8, comptime format: enum { esm, cjs }) !void {
    const path = "fixtures/transform/" ++ name;
    const run = if (format == .esm) helpers.e2e else helpers.e2eCJS;
    var r = try run(std.testing.allocator, @embedFile(path ++ ".input.ts"));
    defer r.deinit();
    try std.testing.expectEqualStrings(@embedFile(path ++ if (format == .esm) ".expected.js" else ".expected.cjs"), r.output);
}

test "fixture: basic_variable - TS 타입 어노테이션 제거" {
    try expectFixture("basic_variable", .esm);
}

test "fixture: enum_iife - enum을 IIFE로 변환" {
    try expectFixture("enum_iife", .esm);
}

test "fixture: namespace - namespace를 IIFE로 변환" {
    try expectFixture("namespace", .esm);
}

test "fixture: class_basic - 클래스 메서드 타입 리턴 제거" {
    try expectFixture("class_basic", .esm);
}

test "fixture: arrow_function - 화살표 함수 minify" {
    try expectFixture("arrow_function", .esm);
}

test "fixture: async_function - async 함수 리턴 타입 제거" {
    try expectFixture("async_function", .esm);
}

test "fixture: interface_strip - interface 완전 제거" {
    try expectFixture("interface_strip", .esm);
}

test "fixture: cjs_export - ESM export를 CJS로 변환" {
    try expectFixture("cjs_export", .cjs);
}

test "fixture: import_esm - ESM import 그대로 유지" {
    try expectFixture("import_esm", .esm);
}

test "fixture: type_assertions - as/! 타입 단언 제거" {
    try expectFixture("type_assertions", .esm);
}

test "fixture: template_literal - 템플릿 리터럴 그대로 유지" {
    try expectFixture("template_literal", .esm);
}

test "fixture: destructuring - 객체 구조분해 타입 제거" {
    try expectFixture("destructuring", .esm);
}

test "fixture: spread_rest - 배열 구조분해 + rest 타입 제거" {
    try expectFixture("spread_rest", .esm);
}
