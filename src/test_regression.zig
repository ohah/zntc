//! ZNTC 회귀 테스트
//!
//! 과거 fix 커밋에서 수정된 버그들이 다시 발생하지 않도록 보장한다.
//! 각 테스트는 해당 커밋 해시와 버그 설명을 주석으로 포함한다.
//!
//! 패턴:
//!   - `expectAccepted`: 파서와 의미 분석이 받아들여야 하는 코드
//!   - `expectRejected`: 정해진 진단으로 거부해야 하는 코드
//!   - `expectOutput`: 파싱 + 변환 + 코드젠 전체를 거친 출력

const std = @import("std");
const Scanner = @import("lexer/scanner.zig").Scanner;
const Parser = @import("parser/parser.zig").Parser;
const SemanticAnalyzer = @import("semantic/analyzer.zig").SemanticAnalyzer;
const e2e = @import("codegen/codegen_test/helpers.zig").e2e;

const Goal = enum { script, module };

/// 파싱과 의미 분석을 거쳐 처음 나온 진단의 문구. 올바른 코드면 null.
fn firstError(arena: std.mem.Allocator, source: []const u8, goal: Goal) !?[]const u8 {
    var scanner = try Scanner.init(arena, source);
    var parser = Parser.init(arena, &scanner);
    parser.is_module = goal == .module;
    scanner.is_module = goal == .module;
    _ = try parser.parse();
    if (parser.hasErrors()) return parser.errors.items[0].message;

    var analyzer = SemanticAnalyzer.init(arena, &parser.ast);
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    try analyzer.analyze();
    return if (analyzer.errors.items.len > 0) analyzer.errors.items[0].message else null;
}

/// 처음 나온 진단의 문구까지 비교한다. 다른 이유로 거부돼도 통과하면 회귀를 놓친다.
/// `expected`가 null이면 받아들여야 하는 코드다.
fn expectDiagnostic(goal: Goal, source: []const u8, expected: ?[]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    errdefer std.debug.print("\n코드: {s}\n", .{source});
    const none = "(진단 없음)";
    const actual = try firstError(arena.allocator(), source, goal);
    try std.testing.expectEqualStrings(expected orelse none, actual orelse none);
}

fn expectAccepted(source: []const u8) !void {
    return expectDiagnostic(.script, source, null);
}

fn expectRejected(source: []const u8, message: []const u8) !void {
    return expectDiagnostic(.script, source, message);
}

/// 공백을 줄인 출력 전체를 비교한다.
fn expectOutput(source: []const u8, expected: []const u8) !void {
    var r = try e2e(std.testing.allocator, source);
    defer r.deinit();
    try std.testing.expectEqualStrings(expected, r.output);
}

// ============================================================
// 회귀 테스트: 82dcf5e — accessor codegen 키워드 + static 플래그
// ============================================================

// fix: /simplify - accessor codegen keyword + parse order (82dcf5e)
// 버그: emitAccessorProp이 "accessor " 키워드를 출력하지 않고 key=value 형태로만 출력했었음.
test "regression: accessor keyword emitted in codegen (82dcf5e)" {
    try expectOutput("class C { accessor x = 1; }", "class C{accessor x=1;}");
}

// fix: /simplify - accessor codegen keyword + parse order (82dcf5e)
// 버그: static accessor에서 static 플래그가 출력되지 않았음.
test "regression: static accessor keyword emitted in codegen (82dcf5e)" {
    try expectOutput("class C { static accessor x = 1; }", "class C{static accessor x=1;}");
}

// ============================================================
// 회귀 테스트: f934292 — static initializer 내 arrow body context 복원
// ============================================================

// fix(parser): restore in_static_initializer in arrow body (f934292)
// 버그: static { () => arguments } 에서 arguments가 허용되었음.
//       arrow는 자체 arguments 바인딩이 없으므로 static initializer 컨텍스트를 상속해야 한다.
test "regression: arguments forbidden in arrow inside static initializer (f934292)" {
    // static initializer 내 arrow에서 arguments는 SyntaxError
    try expectRejected("class C { static { const f = () => arguments; } }", "'arguments' is not allowed in class static initializer");
}

// fix(parser): restore in_static_initializer in arrow body (f934292)
// 검증: static initializer 밖의 일반 함수에서 arrow + arguments는 정상 파싱
test "regression: arguments allowed in arrow inside regular function (f934292)" {
    // 일반 함수 내 arrow에서 arguments는 외부 함수의 arguments를 참조 — 정상
    try expectAccepted("function f() { const g = () => arguments; }");
}

// ============================================================
// 회귀 테스트: c342292 — 표현식 `}` 뒤 `/` division 토큰화
// ============================================================

// fix(parser): correctly tokenize `/` as division after expression `}` (c342292)
// 버그: 함수 표현식의 닫는 `}` 뒤 `/`가 regexp로 잘못 토큰화되었음.
test "regression: division after function expression closing brace (c342292)" {
    try expectOutput("var x = function() {} / 2;", "var x=function(){}/2;");
}

// fix(parser): correctly tokenize `/` as division after object literal `}` (c342292)
// 버그: 객체 리터럴의 `}` 뒤 `/`가 regexp로 잘못 토큰화되었음.
test "regression: division after object literal closing brace (c342292)" {
    try expectOutput("var x = {a: 1} / 2;", "var x={a:1}/2;");
}

// fix(parser): correctly tokenize `/` as division after arrow function body `}` (c342292)
// 버그: 블록 바디 arrow function의 `}` 뒤 `/`가 regexp로 잘못 토큰화되었음.
test "regression: division after arrow function block body (c342292)" {
    try expectOutput("var x = (() => {}) / 2;", "var x=(()=>{})/2;");
    // 화살표 함수는 괄호 없이 나눌 수 없으므로, 줄이 바뀌면 `/`는 다음 문장의 정규식이다
    try expectOutput("var x = () => {}\n/ 2 /g;", "var x=()=>{};/ 2 /g;");
}

// ============================================================
// 회귀 테스트: 3a385b5 — 클래스 이름에 escaped keyword 검증
// ============================================================

// fix(parser): validate escaped keywords in class names (3a385b5)
// 버그: 클래스 컨텍스트는 strict mode이므로 yield를 이름으로 쓸 수 없음.
test "regression: yield as class name is error in strict mode class context (3a385b5)" {
    // ECMAScript: 클래스 body는 strict mode — yield는 reserved word
    try expectRejected("class yield {}", "'yield' cannot be used as identifier in strict mode");
}

// fix(parser): validate escaped keywords in class names (3a385b5)
// 버그: escaped form `yi\u0065ld`도 strict mode에서 에러여야 함.
test "regression: escaped yield as class name is error (3a385b5)" {
    try expectRejected("class yi\\u0065ld {}", "Escaped reserved word cannot be used as identifier in strict mode");
}

// ============================================================
// 회귀 테스트: 70ef2a9 — private name escape sequence 해석
// ============================================================

// fix(semantic): resolve escape sequences in private name comparison (70ef2a9)
// 버그: #\u{6F}와 #o가 같은 private name임을 인식하지 못했었음.
test "regression: private name with unicode escape parses OK (70ef2a9)" {
    // 선언과 사용의 표기가 달라도 같은 이름이다
    try expectAccepted(
        \\class C {
        \\  #\u{6F} = 1;
        \\  get() { return this.#o; }
        \\}
    );
    // 같은 이름이므로 두 번 선언하면 중복이다
    try expectRejected("class C { #o; #\\u{6F}; }", "Private field '#o' has already been declared");
}

// ============================================================
// 회귀 테스트: 22b6a72 — new.target in arrow + await in static initializer
// ============================================================

// fix(parser): new.target in arrow + await in static initializer (22b6a72)
// 버그: global scope의 arrow function 안에서 new.target이 허용되었음.
//       new.target은 함수/메서드 내부에서만 유효.
test "regression: new.target forbidden in top-level arrow function (22b6a72)" {
    // global arrow에서 new.target → SyntaxError
    try expectRejected("const f = () => new.target;", "'new.target' is not allowed outside of functions");
}

// fix(parser): new.target in arrow + await in static initializer (22b6a72)
// 검증: 일반 함수 내 arrow에서 new.target은 외부 함수 컨텍스트를 상속하여 허용.
test "regression: new.target allowed in arrow inside regular function (22b6a72)" {
    // 함수 내 arrow → new.target을 외부 함수에서 상속하므로 정상
    try expectAccepted("function f() { const g = () => new.target; }");
}

// fix(parser): await in static initializer is forbidden (22b6a72)
// 버그: static initializer에서 await 식별자 사용이 허용되었음.
test "regression: await identifier forbidden in static initializer (22b6a72)" {
    // ECMAScript 15.7.14: static initializer에서 await 사용 금지
    try expectRejected("class C { static { let x = await; } }", "'await' is not allowed in class static initializer");
}

// ============================================================
// 회귀 테스트: 558be92 — import.UNKNOWN SyntaxError
// ============================================================

// fix(parser): reject import.UNKNOWN (558be92)
// 버그: import.UNKNOWN이 에러 없이 파싱되었음.
//       import.meta / import.source / import.defer만 유효.
test "regression: import.UNKNOWN is a syntax error (558be92)" {
    try expectRejected("var x = import.UNKNOWN;", "Expected 'import.meta', 'import.source', or 'import.defer'");
}

// fix(parser): import.meta is valid in module code (558be92)
// 검증: import.meta는 module mode에서 정상 파싱되어야 함.
test "regression: import.meta still parses OK in module mode (558be92)" {
    // import.meta는 module code에서만 허용
    try expectDiagnostic(.module, "var x = import.meta;", null);
}

// ============================================================
// 회귀 테스트: da16ea7 — meta_property assignment target
// ============================================================

// fix(parser): reject meta_property as assignment target (da16ea7)
// 버그: [import.meta] = arr 에서 import.meta가 assignment target으로 허용되었음.
test "regression: import.meta cannot be destructuring target (da16ea7)" {
    // script에서는 import.meta 자체가 먼저 거부되므로 module로 확인한다
    try expectDiagnostic(.module, "[import.meta] = arr;", "Invalid assignment target");
}

// fix(parser): reject new.target as assignment target (da16ea7)
// 버그: new.target = 1 이 파싱 에러를 내지 않았음.
test "regression: new.target cannot be assignment target (da16ea7)" {
    try expectRejected("function f() { new.target = 1; }", "Invalid assignment target");
}

// ============================================================
// 회귀 테스트: 834a8c6 — invalid BigInt literals
// ============================================================

// fix(lexer): reject BigInt suffix on float literals (834a8c6)
// 버그: 0.1n, 1.5n 같은 float BigInt가 허용되었음.
test "regression: float bigint literal is rejected (834a8c6)" {
    // ECMAScript: BigInt는 정수형 리터럴에만 허용
    try expectRejected("var x = 0.1n;", "Expression expected");
}

// fix(lexer): reject BigInt suffix on exponent literals (834a8c6)
// 버그: 1e1n 같은 지수 표기 BigInt가 허용되었음.
test "regression: exponent bigint literal is rejected (834a8c6)" {
    try expectRejected("var x = 1e1n;", "Expression expected");
}

// fix(lexer): reject BigInt suffix on legacy octal (834a8c6)
// 버그: 07n 같은 legacy octal BigInt가 허용되었음.
test "regression: legacy octal bigint literal is rejected (834a8c6)" {
    try expectRejected("var x = 07n;", "Expression expected");
}

// 검증: 정상 BigInt 리터럴은 여전히 파싱 가능해야 함.
test "regression: valid bigint literals still parse OK (834a8c6)" {
    try expectAccepted("var x = 42n; var y = 0n; var z = 0x1An;");
}

// ============================================================
// 회귀 테스트: f7653cb — identifier immediately after numeric literal
// ============================================================

// fix(lexer): reject IdentifierStart immediately after numeric literal (f7653cb)
// 버그: 3in 같이 숫자 바로 뒤에 식별자 문자가 오는 경우가 허용되었음.
test "regression: identifier after numeric literal is rejected (f7653cb)" {
    // ECMAScript 12.9.3: 숫자 리터럴 바로 뒤에 IdentifierStart 금지.
    // `in`의 우변까지 써야 띄어쓰기만 다른 올바른 코드와 비교된다.
    try expectAccepted("var x = 3 in [];");
    try expectRejected("var x = 3in [];", "Expression expected");
}

// ============================================================
// 회귀 테스트: 4f4bd92 — ?? mixed with && right operand
// ============================================================

// fix(parser): detect ?? mixed with && when && is in right operand (4f4bd92)
// 버그: `0 ?? 0 && true` 에서 && 가 우측 피연산자로 파싱될 때 혼용이 감지되지 않았음.
test "regression: nullish coalescing mixed with logical AND right operand (4f4bd92)" {
    // ECMAScript: ?? 와 &&/|| 는 괄호 없이 혼용 금지
    try expectRejected("var x = 0 ?? 0 && true;", "Cannot mix '??' with '&&' or '||' without parentheses");
}

// 검증: ?? 와 && 가 괄호로 분리되면 정상.
test "regression: nullish coalescing with parenthesized AND is OK (4f4bd92)" {
    try expectAccepted("var x = 0 ?? (0 && true);");
}

// ============================================================
// 회귀 테스트: b61f2ab — legacy octal retroactive strict mode check
// ============================================================

// fix(lexer/parser): reset has_legacy_octal flag + retroactive prologue check (b61f2ab)
// 버그: 함수 body에서 "use strict" 이전에 octal escape가 있어도 에러가 발생하지 않았음.
test "regression: octal escape before use strict is retroactive error (b61f2ab)" {
    // "use strict" 이전의 octal escape → retroactive SyntaxError
    try expectRejected(
        \\function f() { "\8"; "use strict"; }
    , "Octal escape sequences are not allowed in strict mode");
}

// 검증: octal escape가 "use strict" 없이 sloppy mode에서는 정상.
test "regression: octal escape in sloppy mode is OK (b61f2ab)" {
    try expectAccepted("var x = \"\\8\";");
}

// ============================================================
// 회귀 테스트: 5744bd6 — arrow function validation (ASI, eval, super)
// ============================================================

// fix(parser): strengthen arrow function validation (5744bd6)
// 버그: arrow function 파라미터에 eval/arguments를 strict mode에서 허용했음.
test "regression: eval as arrow param is error in strict mode (5744bd6)" {
    // strict mode에서 eval을 바인딩 이름으로 사용 금지
    try expectRejected("\"use strict\"; var f = eval => eval;", "Assignment to 'eval' or 'arguments' is not allowed in strict mode");
}

// fix(parser): arrow ASI restriction (5744bd6)
// 버그: 파라미터와 `=>` 사이에 줄바꿈이 있어도 arrow function으로 파싱됐었음.
test "regression: arrow function with line terminator before arrow is error (5744bd6)" {
    // [no LineTerminator here] before => — ASI 적용으로 에러
    try expectRejected("var f = x\n=> x;", "Expression expected");
}

// ============================================================
// 회귀 테스트: 93f9448 — decorator on class expression
// ============================================================

// fix(parser): improve decorator validation (93f9448)
// 버그: @decorator class {} 가 표현식 위치에서 파싱 실패했었음.
test "regression: decorator on class expression parses OK (93f9448)" {
    // decorator가 달린 class expression은 정상 파싱
    try expectAccepted("var C = @foo class {};");
}

// ============================================================
// 회귀 테스트: 4bdeeb2 — miscellaneous expression validation
// ============================================================

// fix(parser): CoverInitializedName ({ x = 1 }) in expression statement is error (4bdeeb2)
// 버그: expression statement에서 { x = 1 }이 destructuring으로 소비되지 않아도 에러가 없었음.
// CoverInitializedName은 destructuring 왼쪽에서만 유효.
test "regression: object shorthand with default in expression statement is error (4bdeeb2)" {
    // expression statement 컨텍스트에서 CoverInitializedName 에러 확인
    // { a = 1 }은 destructuring 패턴에서만 유효, 표현식에서는 SyntaxError
    try expectRejected("({ a = 1 });", "Invalid shorthand property initializer");
}

// fix(parser): BigInt property keys in parsePropertyKey (4bdeeb2)
// 버그: BigInt를 object property key로 사용할 때 파싱이 실패했었음.
test "regression: bigint as object property key parses OK (4bdeeb2)" {
    try expectAccepted("var x = { 1n: 'value' };");
}

// fix(parser): function declaration name parsed before enterFunctionContext (4bdeeb2)
// 버그: 함수 선언 이름을 그 함수 자신의 컨텍스트로 파싱해, generator 안에서도 yield를 이름으로 쓸 수 있었음.
//       함수 선언 이름은 외부 컨텍스트에서 파싱되어야 한다.
test "regression: yield as inner function name is error inside generator (4bdeeb2)" {
    // generator 내부에서 yield는 reserved — inner function 이름으로도 금지
    try expectAccepted("function* yield() {}");
    try expectRejected("function* gen() { function yield() {} }", "'yield' cannot be used as identifier in generator");
}

// ============================================================
// 종합 E2E 회귀 테스트
// ============================================================

// 전체 파이프라인 회귀: static initializer + arrow 조합이 E2E로 처리됨
test "regression: e2e static initializer with arrow (f934292 e2e)" {
    try expectOutput("class C { static x = () => 1; }", "class C{static x=()=>1;}");
}

// 전체 파이프라인 회귀: 복잡한 class body (static, accessor, method 조합)
test "regression: e2e complex class body (combined)" {
    try expectOutput(
        \\class MyClass {
        \\  static count = 0;
        \\  accessor name = "hello";
        \\  constructor() { MyClass.count++; }
        \\  greet() { return this.name; }
        \\}
    , "class MyClass{static count=0;accessor name=\"hello\";constructor(){MyClass.count++;}greet(){return this.name;}}");
}
