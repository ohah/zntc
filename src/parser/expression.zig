//! Expression 파싱
//!
//! 모든 표현식 타입(assignment, binary, unary, call, member access 등)과
//! 프로퍼티 키, 리터럴을 파싱하는 함수들.
//! 바인딩 패턴(destructuring)은 binding.zig, 객체 리터럴은 object.zig로 분리됨.
//! oxc의 js/expression.rs + js/arrow.rs에 대응.
//!
//! 참고:
//! - references/oxc/crates/oxc_parser/src/js/expression.rs
//! - object.zig (js/object.rs 대응)
//! - binding.zig (js/binding.rs 대응)

const std = @import("std");
const ast_mod = @import("ast.zig");
const Node = ast_mod.Node;
const Tag = Node.Tag;
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const token_mod = @import("../lexer/token.zig");
const Kind = token_mod.Kind;
const Span = token_mod.Span;
const Parser = @import("parser.zig").Parser;
const ParseError2 = @import("parser.zig").ParseError2;
const flow = @import("flow.zig");
const legacy_octal = @import("legacy_octal.zig");
const flow_match = @import("flow_match.zig");
const profile = @import("../profile.zig");
const generic_arrow = @import("expression/generic_arrow.zig");
const scan = @import("expression/scan.zig");
const type_args = @import("expression/type_args.zig");

/// 식(expression) 문법의 최대 중첩 깊이 (#4519).
///
/// 식 파서도 타입 파서(#4146)와 똑같은 상호재귀 하강이다:
///   parseAssignmentExpression → parseConditionalExpression → parseBinaryExpression
///     → parseUnaryExpression → parsePostfix → parseCall → parsePrimaryExpression
///     → { 괄호 / 배열 / 객체 / 호출인자 / 첨자 / 템플릿 / arrow body } → (다시) assignment
/// 중첩 1단계마다 이 체인 전체가 스택에 한 겹 더 쌓여, `const x = ((((…1…))))` 같은 입력이
/// 프로세스를 SIGSEGV 로 죽였다.
///
/// **왜 반복(iterative) 변환이 아닌가.** #4123(좌결합 이항 체인)은 `a + a + a …` 처럼
/// **좌-스파인**이라 평탄화가 가능했다(파서는 이미 precedence-climbing 루프라 재귀도 안 한다).
/// 반면 `((((1))))` · `[[[[1]]]]` · `f(f(f(…)))` 는 문법상 **바깥 노드가 안쪽 식 전체를 자식으로
/// 갖는 진짜 트리**라 단일 루프로 접히지 않는다. 게다가 파서를 명시 work-stack 으로 재작성해도
/// **크래시는 사라지지 않는다** — 실측상 `[...[...[…]]]`(스프레드)/객체 중첩은 파서보다
/// **transformer 의 AST visitor**(visitNode↔visitNodeInner 상호재귀)가 먼저 죽는다(Debug
/// 임계: 스프레드 379 · 객체 572 단계). 즉 크래시를 없애려면 파이프라인 **전체**가 감당할 수
/// 있는 중첩 깊이로 입력을 제한해야 하고, 그게 이 상한이다.
///
/// 값 근거 (768) — 양쪽에서 실측해 잡았다. 세는 단위는 **아래 5개 초크포인트의 프레임 수**다:
/// `(`/`[`/`{`/호출/첨자/템플릿 중첩은 1단계당 assignment+binary+unary = **3 프레임**,
/// 스프레드(`[...[…]]`)는 **6 프레임**, ternary·대입·단항·`**`·`new`·JSX 체인은 **1 프레임**.
/// 즉 "파이프라인이 그 중첩 1단계에 쓰는 스택"에 대체로 비례한다 — 실측상 counted 1 프레임당
/// 스택은 어느 형태든 Debug 최악 ~7KB 로 수렴한다(그래서 하나의 상한으로 전부 묶을 수 있다).
///
/// - 안전 쪽(상한): 상한 768 에서 **각 형태가 통과할 수 있는 최대 중첩**을 전부 실측하고,
///   그 깊이의 소스를 **끝까지(파싱→transform→codegen) 돌려 크래시가 없음**을 확인했다:
///     괄호/배열/호출/객체/첨자/템플릿 255단계 · 스프레드 127단계 · ternary/대입/단항/`**`/
///     `new`/arrow/JSX 765단계.
///   수정 전 SIGSEGV 임계(Debug, 8MB 스택) 대비 여유는 **1.48x ~ 4.6x**(스프레드 2.98x,
///   객체 2.24x). fast 는 프레임이 3~4배 작아 같은 상한에서 5배 이상 여유다.
/// - 실코드 쪽(하한): node_modules + 저장소 소스 + test262 **303,399개 실파일**(RN Flow 포함)의
///   최대 식 중첩은 **598 프레임**(google-closure-compiler-js 의 3MB 생성 번들 `jscomp.js`)이고,
///   그 다음이 284(firebase 번들)다. 손으로 쓴 소스는 대부분 30 이하 — 768 은 코퍼스 p100 보다
///   위, 그 다음 순위보다는 2.7배 위다. (상한을 이보다 크게 잡으면 위의 크래시 여유가 1.3배
///   아래로 떨어진다 — 코퍼스 최댓값과 크래시 임계 사이가 그만큼 좁다.)
/// V8 자신도 이 정도 깊이면 "Maximum call stack size exceeded" 로 죽으므로 관용도 손해가 없다.
/// (jsx.zig 도 같은 카운터·같은 상한을 쓴다 — JSX element 중첩 역시 식 중첩이다.)
pub const max_expr_depth: u32 = 768;

/// 중첩 한계 초과: 진단용 span 을 기록하고(첫 지점만) 문제의 식 토큰을 통째로 건너뛴다.
/// 진단 자체는 parse() 종료 시 1건 기록된다 — speculation 이 되돌려지면 이 표시도 함께
/// 되돌려져야 하기 때문(restoreState).
pub fn exprDepthOverflow(self: *Parser) ParseError2!NodeIndex {
    const span = self.currentSpan();
    self.markDepthOverflow(span, .expr_too_deeply_nested);
    try skipDeeplyNestedExpression(self);
    return try self.ast.addNode(.{ .tag = .invalid, .span = span, .data = .{ .none = 0 } });
}

/// 한계를 넘은 식의 토큰을 균형 맞춰 소비한다 (#4519).
///
/// **토큰을 안 먹고 invalid 노드만 돌려주면 크래시가 사라지지 않는다.** 남은 `((((…))))` 는
/// 복구 경로를 타고 다시 식 파서로 흘러들어가 같은 깊이로 재귀한다(타입 쪽 #4146 과 동일한 함정).
///
/// 괄호/브래킷/중괄호 균형을 세고, **균형 0 인 지점의** 닫는 토큰 · `,` · `;` · EOF 에서 멈춘다.
/// 그 토큰들은 바깥 레벨의 소유라 남겨 둬야 바깥이 추가 에러 없이 정상 unwind 한다
/// (`(((…)))` 는 바깥이 소비한 `(` 개수만큼 `)` 가 정확히 남는다).
///
/// ⚠️ 타입 쪽 `skipDeeplyNestedType` 과 달리 **꺾쇠(`<`/`>`)를 괄호로 세면 안 된다** — 식에서
/// `<`/`>` 는 비교 연산자다. `f(((a < b)))` 를 스킵할 때 `<` 를 열림으로 세면 짝이 부풀어
/// 바깥 레벨 소유의 `)` 까지 먹어치운다. 같은 이유로 `=` 도 멈춤 토큰이 아니다(대입 연산자).
fn skipDeeplyNestedExpression(self: *Parser) ParseError2!void {
    var depth: u32 = 0;
    while (self.current() != .eof) {
        switch (self.current()) {
            .l_paren, .l_bracket, .l_curly => {
                depth += 1;
                try self.advance();
            },
            .r_paren, .r_bracket, .r_curly => {
                if (depth == 0) return; // 바깥 레벨 소유 — 남긴다
                depth -= 1;
                try self.advance();
            },
            // `,`(인자/원소 구분자)·`;`(statement 끝)는 균형 0 에서만 멈춤. 균형 안쪽에서는
            // 스킵 대상 식의 일부다 (`f(a, (((…))))` 의 안쪽 `,` 에서 이탈하면 안 된다).
            .comma, .semicolon => {
                if (depth == 0) return;
                try self.advance();
            },
            else => try self.advance(),
        }
    }
}

/// 콤마 연산자(sequence expression)를 포함한 최상위 표현식 파싱.
/// ECMAScript: Expression = AssignmentExpression (',' AssignmentExpression)*
/// 콤마가 없으면 단일 AssignmentExpression을 그대로 반환하고,
/// 콤마가 있으면 sequence_expression 노드로 감싼다.
/// parseExpression과 동일하지만 `...`(rest) 요소도 허용한다.
/// arrow function 파라미터의 cover grammar: `(a, ...b) => {}`.
/// 일반 expression 위치에서 `...`는 invalid이지만, arrow 파라미터로 재해석될 수 있으므로
/// 여기서 parseSpreadOrAssignment을 사용하여 spread_element 노드를 생성한다.
fn parseExpressionOrRest(self: *Parser) ParseError2!NodeIndex {
    const first = try parseSpreadOrAssignment(self);

    if (self.current() != .comma) return first;

    const scratch_top = self.saveScratch();
    try self.scratch.append(self.allocator, first);
    var had_trailing_comma = false;
    while (try self.eat(.comma)) {
        if (self.current() == .r_paren) {
            had_trailing_comma = true;
            break;
        }
        const elem = try parseSpreadOrAssignment(self);
        try self.scratch.append(self.allocator, elem);
    }
    // rest element 뒤 trailing comma 감지: (...a,) → SyntaxError
    // 마지막 요소가 spread이고 while이 trailing comma 때문에 break했으면 플래그 설정
    if (had_trailing_comma) {
        const items = self.scratch.items[scratch_top..];
        if (items.len > 0) {
            const last_idx = items[items.len - 1];
            if (!last_idx.isNone() and self.ast.getNode(last_idx).tag == .spread_element) {
                self.ast.nodes.items[@backingInt(last_idx)].data = .{
                    .unary = .{ .operand = self.ast.getNode(last_idx).data.unary.operand, .flags = Parser.spread_trailing_comma },
                };
            }
        }
    }
    const first_span = self.ast.getNode(first).span;
    const list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);
    return try self.ast.addNode(.{
        .tag = .sequence_expression,
        .span = .{ .start = first_span.start, .end = self.currentSpan().start },
        .data = .{ .list = list },
    });
}

pub fn parseExpression(self: *Parser) ParseError2!NodeIndex {
    const first = try parseAssignmentExpression(self);

    // 콤마가 없으면 단순 표현식
    if (self.current() != .comma) return first;

    // 콤마 연산자 → sequence expression
    const scratch_top = self.saveScratch();
    try self.scratch.append(self.allocator, first);
    while (try self.eat(.comma)) {
        // trailing comma: 콤마 뒤에 )가 오면 arrow function 파라미터 trailing comma
        if (self.current() == .r_paren) break;
        const elem = try parseAssignmentExpression(self);
        try self.scratch.append(self.allocator, elem);
    }
    const first_span = self.ast.getNode(first).span;
    const list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);
    return try self.ast.addNode(.{
        .tag = .sequence_expression,
        .span = .{ .start = first_span.start, .end = self.currentSpan().start },
        .data = .{ .list = list },
    });
}

/// arrow function의 body를 파싱한다.
/// arrow function은 함수이므로 in_function=true, loop/switch 리셋.
/// block body면 parseFunctionBody(), expression body면 parseAssignmentExpression().
pub fn parseArrowBody(self: *Parser, is_async: bool, param_idx: NodeIndex) ParseError2!NodeIndex {
    // arrow function은 generator가 될 수 없으므로 is_generator=false
    const saved_ctx = self.enterFunctionContext(is_async, false);
    // arrow function은 자체 바인딩이 없으므로 외부 컨텍스트를 상속:
    // - in_class_field: arguments 사용 제한 (arrow에는 자체 arguments 없음)
    // - allow_new_target: new.target 허용 여부 (global arrow에서는 false)
    // - allow_super_call/allow_super_property: super 접근 허용 여부 (메서드 내 arrow에서 super 사용)
    // in_static_initializer: arguments 사용 제한을 위해 상속 (arrow에는 자체 arguments 없음)
    // await은 ctx.in_async=true (static block에서 설정)로 별도 처리
    self.in_class_field = saved_ctx.in_class_field;
    self.in_static_initializer = saved_ctx.in_static_initializer;
    self.allow_new_target = saved_ctx.allow_new_target;
    self.allow_super_call = saved_ctx.allow_super_call;
    self.allow_super_property = saved_ctx.allow_super_property;
    // ECMAScript 14.2.1: non-simple params + "use strict" body → SyntaxError
    // cover grammar에서 파라미터가 simple인지 확인하여 parseFunctionBody에서 검증.
    self.has_simple_params = self.isSimpleArrowParams(param_idx);
    const body = if (self.current() == .l_curly)
        try self.parseFunctionBody()
    else blk: {
        // expression body에서는 외부 ternary context를 유지해야 함.
        // enterFunctionContext가 ends_before_colon를 false로 리셋하지만,
        // 화살표 expression body에서 `:` 를 만나면 외부 삼항의 separator일 수 있음.
        // `a ? v => (expr) : v => (expr2)` — `:` 는 외부 삼항의 separator.
        self.ends_before_colon = saved_ctx.ends_before_colon;
        // ConciseBody[?In]: `for (let f = (e) => e in o; ;)` 의 `in` 은 여전히 for-in 키워드.
        self.ctx.allow_in = saved_ctx.ctx.allow_in;
        break :blk try parseAssignmentExpression(self);
    };
    self.restoreFunctionContext(saved_ctx);
    return body;
}

/// 매개변수를 다 읽고 나서야 async 화살표 함수인 줄 알게 되므로, 그 안에서 이름으로 쓴 `await` 를
/// 이제 오류로 알린다 (ECMAScript 15.9.1).
fn finishAsyncArrow(self: *Parser, arrow: NodeIndex) ParseError2!NodeIndex {
    if (self.await_as_name) |span|
        try self.addErrorCode(span, "'await' is not allowed in async arrow function parameters", .await_in_async_arrow_params);
    return arrow;
}

/// 깊이 가드 초크포인트 ① (#4519). 괄호/배열/객체/호출인자/첨자/템플릿/arrow body/ternary/
/// 대입 체인 — 식 중첩의 대부분이 이 함수를 지나 되돌아온다.
pub fn parseAssignmentExpression(self: *Parser) ParseError2!NodeIndex {
    var scope = profile.begin(.parse_expression_assignment);
    defer scope.end();

    if (self.expr_depth >= max_expr_depth) return exprDepthOverflow(self);
    self.expr_depth += 1;
    defer self.expr_depth -= 1;

    // TS 제네릭 arrow function: <T>() => body, <const T>() => body
    // TSX 모드에서는 trailing comma(<T,>), constraint(<T extends X>), default(<T = X>)가
    // 있을 때만 제네릭 arrow로 시도 (oxc arrow.rs:166-197 참고)
    if (self.current() == .l_angle) {
        if (!self.is_jsx or try generic_arrow.isTsxGenericArrow(self)) {
            if (try generic_arrow.tryParseGenericArrow(self, false)) |arrow| return arrow;
        }
    }

    // async arrow function 감지 (2가지 형태)
    if (self.current() == .kw_async) {
        const async_span = self.currentSpan();
        const peek = try self.peekNext();
        const outer_await = self.await_as_name;
        self.await_as_name = null;
        defer self.await_as_name = outer_await;

        if (!peek.has_newline_before) {
            // TS async 제네릭 arrow: async <T>() => body
            // TSX에서는 disambiguating signal이 있을 때만 시도
            if (peek.kind == .l_angle) {
                if (!self.is_jsx or try generic_arrow.isTsxGenericArrowAfterAsync(self)) {
                    const saved = self.saveState();
                    try self.advance(); // skip 'async'
                    if (try generic_arrow.tryParseGenericArrow(self, true)) |arrow| return finishAsyncArrow(self, arrow);
                    self.restoreState(saved);
                }
            }

            // 형태 1: async x => body (단순 식별자)
            if (peek.kind.canBeBindingName()) {
                const saved = self.saveState();
                try self.advance(); // skip 'async'
                const id_span = self.currentSpan();
                const is_reserved = self.is_strict_mode and self.current().isStrictModeReserved();
                try self.advance(); // skip identifier
                if (self.current() == .arrow and !self.scanner.token.has_newline_before) {
                    // ECMAScript 14.2.1: strict mode에서 eval/arguments를 arrow 파라미터로 사용 금지
                    try self.checkStrictBinding(id_span);
                    if (is_reserved) try self.addErrorCode(id_span, "Reserved word in strict mode cannot be used as identifier", .reserved_word_identifier_strict);
                    try self.advance(); // skip =>
                    const param = try self.ast.addNode(.{
                        .tag = .binding_identifier,
                        .span = id_span,
                        .data = .{ .string_ref = id_span },
                    });
                    const params_node = try self.wrapAsFormalParameters(&.{param}, id_span);
                    const body = try parseArrowBody(self, true, params_node);
                    {
                        const ae = try self.ast.addExtras(&.{ @backingInt(params_node), @backingInt(body), 0x01 });
                        return try self.ast.addNode(.{
                            .tag = .arrow_function_expression,
                            .span = .{ .start = async_span.start, .end = self.currentSpan().start },
                            .data = .{ .extra = ae },
                        });
                    }
                }
                self.restoreState(saved);
            }

            // 형태 2: async (...) => body (괄호 형태)
            // async () => {} — 빈 파라미터도 포함
            if (peek.kind == .l_paren) {
                const saved = self.saveState();
                try self.advance(); // skip 'async'

                // TS typed arrow 먼저 시도: async (a: Type): ReturnType => body
                // 빈 파라미터 + 리턴 타입 (async (): void => {})도 isTypedArrowFunction이 감지
                if (try self.isTypedArrowFunction()) {
                    if (try self.parseTypedArrowParams(async_span.start, true)) |arrow| return finishAsyncArrow(self, arrow);
                    self.restoreState(saved);
                } else if (self.current() == .l_paren and try self.peekNextKind() == .r_paren) {
                    // () 빈 파라미터 체크 (타입 없는 경우)
                    const empty_paren_start = self.currentSpan().start;
                    try self.advance(); // skip (
                    try self.advance(); // skip )
                    if (self.current() == .arrow and !self.scanner.token.has_newline_before) {
                        try self.advance(); // skip =>
                        const params_node = try self.wrapAsFormalParameters(&.{}, .{ .start = empty_paren_start, .end = empty_paren_start });
                        const body = try parseArrowBody(self, true, params_node);
                        {
                            const ae = try self.ast.addExtras(&.{ @backingInt(params_node), @backingInt(body), 0x01 });
                            return try self.ast.addNode(.{
                                .tag = .arrow_function_expression,
                                .span = .{ .start = async_span.start, .end = self.currentSpan().start },
                                .data = .{ .extra = ae },
                            });
                        }
                    }
                    self.restoreState(saved);
                } else {
                    // 괄호를 expression으로 파싱 (parenthesized_expression)
                    const params_expr = try parseConditionalExpression(self);
                    if (self.current() == .arrow and !self.scanner.token.has_newline_before) {
                        const normalized_params = try self.coverExpressionToArrowParams(params_expr);
                        try self.advance(); // skip =>
                        const body = try parseArrowBody(self, true, normalized_params);
                        {
                            const ae = try self.ast.addExtras(&.{ @backingInt(normalized_params), @backingInt(body), 0x01 });
                            return finishAsyncArrow(self, try self.ast.addNode(.{
                                .tag = .arrow_function_expression,
                                .span = .{ .start = async_span.start, .end = self.currentSpan().start },
                                .data = .{ .extra = ae },
                            }));
                        }
                    }
                    self.restoreState(saved);
                }
            }
        }
    }

    // 단일 식별자 + => → arrow function (간단한 형태: x => x + 1)
    // PR perf: arrow prefilter — 매 identifier expression 마다 saveState/advance/restoreState
    // (count 44k+) 가 hot. 다음 byte 가 `=` 가 아니면 arrow 가능성 0 → block 자체 skip.
    // `=` 인 경우: arrow (`=>`), assignment (`=`), equality (`==`) — full lookahead 그대로.
    if (self.current() == .identifier and self.scanner.peekIsNextByteSameLine('=')) {
        const id_span = self.currentSpan();
        const saved = self.saveState();

        try self.advance(); // skip identifier
        if (self.current() == .arrow and !self.scanner.token.has_newline_before) {
            // identifier => body
            // ECMAScript 14.2.1: strict mode에서 eval/arguments를 arrow 파라미터로 사용 금지
            try self.checkStrictBinding(id_span);
            try self.advance(); // skip =>
            const param = try self.ast.addNode(.{
                .tag = .binding_identifier,
                .span = id_span,
                .data = .{ .string_ref = id_span },
            });
            // 모든 arrow는 formal_parameters list로 정규화 (ESTree 계약)
            const params_node = try self.wrapAsFormalParameters(&.{param}, id_span);
            const body = try parseArrowBody(self, false, params_node);

            {
                const ae = try self.ast.addExtras(&.{ @backingInt(params_node), @backingInt(body), 0 });
                return try self.ast.addNode(.{
                    .tag = .arrow_function_expression,
                    .span = .{ .start = id_span.start, .end = self.currentSpan().start },
                    .data = .{ .extra = ae },
                });
            }
        }

        // arrow가 아님 → 되돌리기
        self.restoreState(saved);
    }

    // () => body — 빈 파라미터 arrow function
    if (self.current() == .l_paren and try self.peekNextKind() == .r_paren) {
        const arrow_start = self.currentSpan().start;
        const saved = self.saveState();
        try self.advance(); // skip (
        try self.advance(); // skip )
        if (self.current() == .arrow and !self.scanner.token.has_newline_before) {
            try self.advance(); // skip =>
            const params_node = try self.wrapAsFormalParameters(&.{}, .{ .start = arrow_start, .end = arrow_start });
            const body = try parseArrowBody(self, false, params_node);
            {
                const ae = try self.ast.addExtras(&.{ @backingInt(params_node), @backingInt(body), 0 });
                return try self.ast.addNode(.{
                    .tag = .arrow_function_expression,
                    .span = .{ .start = arrow_start, .end = self.currentSpan().start },
                    .data = .{ .extra = ae },
                });
            }
        }
        self.restoreState(saved);
    }

    // yield expression — AssignmentExpression 레벨에서만 유효 (ECMAScript 14.4)
    // UnaryExpression 위치에서는 yield가 IdentifierReference로 해석되어야 함
    if (self.current() == .kw_yield and self.ctx.in_generator) {
        // formal parameter 안에서 yield expression 금지 (ECMAScript 14.1.2)
        if (self.in_formal_parameters) {
            try self.addErrorCode(self.currentSpan(), "'yield' expression is not allowed in formal parameters", .yield_in_parameters);
        }
        const yield_start = self.currentSpan().start;
        try self.advance();
        // yield* delegate — * 전에 줄바꿈이 있으면 delegate 아님
        var yield_flags: u16 = 0;
        if (!self.scanner.token.has_newline_before and try self.eat(.star)) {
            yield_flags = ast_mod.YieldFlags.is_delegate;
        }
        var operand = NodeIndex.none;
        // yield 뒤에 줄바꿈 없이 expression이 오면 yield의 인자
        // 뒤따르는 토큰이 expression 시작이 아니면 bare yield (operand 없음)
        // `yield*` 의 인자는 생략할 수 없고 다음 줄에 있어도 된다.
        if (yield_flags != 0 or !self.scanner.token.has_newline_before and
            self.current() != .semicolon and self.current() != .r_curly and
            self.current() != .r_paren and self.current() != .r_bracket and
            self.current() != .colon and self.current() != .comma and
            self.current() != .kw_in and self.current() != .kw_of and
            self.current() != .template_middle and self.current() != .template_tail and
            self.current() != .eof)
        {
            operand = try parseAssignmentExpression(self);
        }
        return try self.ast.addNode(.{
            .tag = .yield_expression,
            .span = .{ .start = yield_start, .end = self.currentSpan().start },
            .data = .{ .unary = .{ .operand = operand, .flags = yield_flags } },
        });
    }

    var left = try parseConditionalExpression(self);

    // TS typed arrow with return type after ternary alternate:
    // `a ? b : (e = f) : T => g` — the alternate `(e = f)` followed by `: T =>` is a typed arrow.
    // Only try this when NOT inside a ternary consequent (to avoid consuming
    // the outer ternary's `:` separator in nested ternaries).
    // 타입이 없는 JavaScript 의 `case (a): b => c` 는 화살표 함수의 반환 타입이 아니다.
    if (self.current() == .colon and !self.ends_before_colon and self.mayHaveTypes() and !left.isNone()) {
        const left_node = self.ast.getNode(left);
        if (left_node.tag == .parenthesized_expression) {
            if (try tryReinterpretAsTypedArrow(self, left, null)) |arrow| {
                return arrow;
            }
        }
    }

    // => 를 만나면 arrow function (괄호 형태)
    // left가 parenthesized_expression이면 파라미터 리스트로 취급
    // ECMAScript 14.2: [no LineTerminator here] => ConciseBody
    // call_expression 등은 arrow 파라미터가 될 수 없음 (e.g., async() => {})
    if (self.current() == .arrow and !self.scanner.token.has_newline_before and
        self.isValidArrowParamForm(left))
    {
        // arrow 파라미터 cover grammar 검증 + formal_parameters 노드로 정규화
        const left_start = self.ast.getNode(left).span.start;
        const normalized_params = try self.coverExpressionToArrowParams(left);
        try self.advance(); // skip =>
        const body = try parseArrowBody(self, false, normalized_params);

        {
            const ae = try self.ast.addExtras(&.{ @backingInt(normalized_params), @backingInt(body), 0 });
            return try self.ast.addNode(.{
                .tag = .arrow_function_expression,
                .span = .{ .start = left_start, .end = self.currentSpan().start },
                .data = .{ .extra = ae },
            });
        }
    }

    if (self.current().isAssignment()) {
        // cover grammar: expression → assignment target 검증 (ECMAScript 13.15.1)
        // 구조적 유효성 + rest-init + escaped keyword + strict eval/arguments를 단일 walk로 검증
        const operator = self.current();
        if (operator == .eq) _ = try self.coverExpressionToAssignmentTarget(left, true) else try self.coverExpressionToSimpleTarget(left);
        const left_start = self.ast.getNode(left).span.start;
        const flags: u16 = @backingInt(operator);
        const written = left;
        left = if (operator == .eq) self.writtenTarget(left) else self.unwrapWriteTarget(left);
        try self.advance();
        var right = try parseAssignmentExpression(self);
        if (left != written and isParenthesizedName(self, written) and self.ast.isAnonymousFunctionDefinition(right))
            right = try unnamedValue(self, right);

        // Inline scan: CJS pattern detection (module.exports = ..., exports.x = ...)
        if (self.enable_scan and self.scan_dead_depth == 0) {
            scan.scanAssignmentCjs(self, left);
        }

        return try self.ast.addNode(.{
            .tag = .assignment_expression,
            .span = .{ .start = left_start, .end = self.currentSpan().start },
            .data = .{ .binary = .{ .left = left, .right = right, .flags = flags } },
        });
    }

    return left;
}

/// Parentheses around the name stop `(x) ??= function () {}` from naming the
/// function after `x`.
fn isParenthesizedName(self: *const Parser, target: NodeIndex) bool {
    var node = self.ast.getNode(target);
    if (node.tag != .parenthesized_expression) return false;
    while (node.tag == .parenthesized_expression) node = self.ast.getNode(node.data.unary.operand);
    return node.tag == .assignment_target_identifier;
}

/// `(0, function () {})`: a comma expression never names its value.
fn unnamedValue(self: *Parser, value: NodeIndex) ParseError2!NodeIndex {
    const span = self.ast.getNode(value).span;
    const zero_text = try self.ast.addString("0");
    const zero = try self.ast.addNode(.{ .tag = .numeric_literal, .span = zero_text, .data = .{ .none = 0 } });
    return self.ast.addNode(.{
        .tag = .sequence_expression,
        .span = span,
        .data = .{ .list = try self.ast.addNodeList(&.{ zero, value }) },
    });
}

fn parseConditionalExpression(self: *Parser) ParseError2!NodeIndex {
    const expr = try parseBinaryExpression(self, 0);

    if (try self.eat(.question)) {
        const expr_start = self.ast.getNode(expr).span.start;
        // `__DEV__ ? requireA : requireB` 처럼 define 으로 평가되는 ternary 의
        // dead branch 안에서는 inline scan 의 require/import 등록을 차단해야
        // 한다. parseIfStatement 와 동일 패턴. 누락 시 collectDeadIfRanges 가
        // 후처리로 잡아도 graph 는 inline scan 결과를 우선 사용하므로 dead
        // require 가 graph 에 진입한다.
        const known_scan_condition = self.evalScanCondition(expr);

        // ECMAScript: ConditionalExpression[In] →
        //   ... ? AssignmentExpression[+In] : AssignmentExpression[?In]
        // consequent는 항상 `in` 허용, alternate는 외부 context 유지
        const cond_saved = self.enterAllowInContext(true);
        // ternary consequent에서 `(x): T =>` 패턴의 typed arrow 감지를 억제한다.
        // `:` 가 return type annotation인지 ternary separator인지 모호하기 때문.
        // 대신 아래 tryReinterpretAsTypedArrow에서 speculative하게 시도한다.
        const saved_in_ternary = self.ends_before_colon;
        self.ends_before_colon = true;
        if (known_scan_condition == false) self.scan_dead_depth += 1;
        const consequent_start: AstLengths = .{ .nodes = self.ast.nodes.items.len, .extra = self.ast.extra_data.items.len };
        var consequent = try parseAssignmentExpression(self);
        if (known_scan_condition == false) self.scan_dead_depth -= 1;
        self.ends_before_colon = saved_in_ternary;
        self.restoreContext(cond_saved); // alternate는 원래 context로 복원

        // TS typed arrow in ternary consequent:
        // `a ? (b = c) : T => d : (e = f)` → `a ? ((b = c): T => d) : (e = f)`
        // The first `:` is a return type annotation for the typed arrow, not the ternary separator.
        // After parsing the consequent as a parenthesized expression and seeing `:`,
        // speculatively try `: Type => body` to see if it forms a typed arrow.
        // If successful, the arrow becomes the consequent; the next `:` is the ternary separator.
        // 타입이 없는 JavaScript 에서는 언제나 `a ? (b) : c => d` 의 `:` 가 삼항의 것이다.
        if (self.mayHaveTypes() and self.current() == .colon and !consequent.isNone()) {
            const cons_node = self.ast.getNode(consequent);
            if (cons_node.tag == .parenthesized_expression) {
                if (try tryReinterpretAsTypedArrow(self, consequent, consequent_start)) |arrow| {
                    consequent = arrow;
                }
            }
        }

        try self.expect(.colon);
        if (known_scan_condition == true) self.scan_dead_depth += 1;
        const alternate = try parseAssignmentExpression(self);
        if (known_scan_condition == true) self.scan_dead_depth -= 1;
        return try self.ast.addNode(.{
            .tag = .conditional_expression,
            .span = .{ .start = expr_start, .end = self.currentSpan().start },
            .data = .{ .ternary = .{ .a = expr, .b = consequent, .c = alternate } },
        });
    }

    return expr;
}

const AstLengths = struct { nodes: usize, extra: usize };

/// Speculatively try to reinterpret a parenthesized expression followed by `: Type =>`
/// as a typed arrow function. Used in ternary consequent position where `:` is ambiguous
/// between return type annotation and ternary separator.
/// Returns the arrow node on success, null on failure (state fully restored).
///
/// `consequent_start`: 삼항의 가운데 식이면 그 식을 읽기 시작할 때의 AST 길이. `a ? (b) : c => d`
/// 처럼 화살표 함수 뒤에 `:` 가 더 없으면 처음의 `:` 가 삼항의 것이었으므로, 매개변수로 바꾼
/// 노드까지 되돌리고 null 을 준다.
fn tryReinterpretAsTypedArrow(self: *Parser, paren_expr: NodeIndex, consequent_start: ?AstLengths) ParseError2!?NodeIndex {
    const checkpoint = Parser.SpeculationCheckpoint.save(self);

    // Consume `:` (speculatively — might be return type or ternary separator)
    try self.advance(); // skip :

    // Parse the return type. Use disallow_conditional_types to prevent the type
    // parser from consuming `?` that belongs to an outer ternary.
    // parseType 가 ParseError 를 throw 하면 catch — speculative 이므로 caller
    // 로 propagate 시키면 안 된다 (예: `a ? (x) : (y => y)` 에서 `(y =>` 가
    // function type param 파싱 실패).
    const ctx_saved = self.ctx;
    self.ctx.disallow_conditional_types = true;
    const type_result = self.parseType();
    self.ctx = ctx_saved;

    if (type_result == error.OutOfMemory) return error.OutOfMemory;

    const arrow_ok = (type_result catch null) != null and
        self.current() == .arrow and !self.scanner.token.has_newline_before and
        !checkpoint.errorAdded(self);

    if (!arrow_ok) {
        // Not a typed arrow (or parseType errored) — restore and let the caller treat `:` as ternary separator
        checkpoint.rollback(self);
        return null;
    }

    const paren_start = consequent_start orelse AstLengths{ .nodes = checkpoint.nodes_len, .extra = checkpoint.extra_len };
    const nodes_before = try self.allocator.dupe(Node, self.ast.nodes.items[paren_start.nodes..checkpoint.nodes_len]);
    defer self.allocator.free(nodes_before);
    const extra_before = try self.allocator.dupe(u32, self.ast.extra_data.items[paren_start.extra..checkpoint.extra_len]);
    defer self.allocator.free(extra_before);

    // Determine params from the parenthesized expression.
    const paren_node = self.ast.getNode(paren_expr);
    const arrow_start = paren_node.span.start;

    // parenthesized_expression(빈 `()` 포함)을 arrow 파라미터로 정규화.
    // coverExpressionToArrowParams 가 paren 의 operand 를 재귀로 풀고, 빈 괄호는
    // operand 가 NodeIndex.none 이라 자동으로 빈 FormalParameters 로 처리한다.
    // (빈 괄호는 operand=NodeIndex.none(=maxInt), 비-빈은 0 이 될 수 없는 실제
    //  노드 인덱스이므로 `data.none == 0` 으로 empty 를 가르려던 과거 분기는 항상
    //  false 인 죽은 코드였다 — 단일 경로로 일임.)
    const normalized_params = try self.coverExpressionToArrowParams(paren_expr);

    try self.advance(); // skip =>
    const body = try parseArrowBody(self, false, normalized_params);

    if (consequent_start != null and self.current() != .colon) {
        checkpoint.rollback(self);
        @memcpy(self.ast.nodes.items[paren_start.nodes..checkpoint.nodes_len], nodes_before);
        @memcpy(self.ast.extra_data.items[paren_start.extra..checkpoint.extra_len], extra_before);
        return null;
    }

    const ae = try self.ast.addExtras(&.{ @backingInt(normalized_params), @backingInt(body), 0 });
    return try self.ast.addNode(.{
        .tag = .arrow_function_expression,
        .span = .{ .start = arrow_start, .end = self.currentSpan().start },
        .data = .{ .extra = ae },
    });
}

/// 이항 연산자를 precedence climbing으로 파싱.
///
/// 깊이 가드 초크포인트 ② (#4519). 좌결합 체인(`a + a + a …`)은 아래 while 루프라 재귀하지
/// 않지만, **우결합 `**`**(`a ** a ** a …`)은 이 함수가 자기 자신을 재귀 호출한다 —
/// assignment 를 지나지 않는 사이클이라 여기서 따로 세지 않으면 그대로 SIGSEGV (실측 1,130단계).
fn parseBinaryExpression(self: *Parser, min_prec: u8) ParseError2!NodeIndex {
    if (self.expr_depth >= max_expr_depth) return exprDepthOverflow(self);
    self.expr_depth += 1;
    defer self.expr_depth -= 1;

    var left = try parseUnaryExpression(self);

    // ECMAScript: PrivateIdentifier는 독립 표현식이 아니라 `#field in obj` 형태로만 유효.
    // bare #field가 `in` 연산자 없이 사용되면 SyntaxError.
    if (!left.isNone() and self.ast.getNode(left).tag == .private_identifier) {
        if (self.current() != .kw_in or !self.ctx.allow_in) {
            try self.addErrorCode(self.ast.getNode(left).span, "Private name '#' is not valid outside of `in` expression", .private_outside_in);
        }
    }

    // ?? 와 &&/|| 혼합 감지용 — 괄호 없이 혼합하면 SyntaxError
    var has_coalesce = false;
    var has_logical_or_and = false;

    while (true) {
        // allow_in이 false면 `in`을 이항 연산자로 취급하지 않는다.
        // ECMAScript 13.7.4: for 초기화절에서 `in`은 for-in 키워드이지 연산자가 아니다.
        if (self.current() == .kw_in and !self.ctx.allow_in) break;

        const prec = type_args.getBinaryPrecedence(self.current());
        if (prec == 0 or prec <= min_prec) break;

        // ECMAScript 12.6: unary expression ** exponentiation → SyntaxError
        // delete/void/typeof/+/-/~/! 의 결과에 **를 적용할 수 없음
        if (self.current() == .star2 and !left.isNone()) {
            const left_tag = self.ast.getNode(left).tag;
            if (left_tag == .unary_expression) {
                try self.addErrorCode(self.currentSpan(), "Unary expression cannot be the left operand of '**'", .unary_exponentiation);
            }
        }

        const left_start = self.ast.getNode(left).span.start;
        const op_kind = self.current();
        const is_logical = (op_kind == .amp2 or op_kind == .pipe2 or op_kind == .question2);

        // ?? 와 &&/|| 혼합 감지 (ECMAScript: 괄호 없이 혼합 금지)
        if (op_kind == .question2) {
            if (has_logical_or_and) {
                try self.addErrorCode(self.currentSpan(), "Cannot mix '??' with '&&' or '||' without parentheses", .nullish_mix_logical);
            }
            has_coalesce = true;
        } else if (op_kind == .amp2 or op_kind == .pipe2) {
            if (has_coalesce) {
                try self.addErrorCode(self.currentSpan(), "Cannot mix '??' with '&&' or '||' without parentheses", .nullish_mix_logical);
            }
            has_logical_or_and = true;
        }

        try self.advance();

        // ** (star2)는 우결합: prec - 1로 재귀하여 같은 우선순위를 오른쪽에 허용
        const next_prec = if (op_kind == .star2) prec - 1 else prec;
        const right = try parseBinaryExpression(self, next_prec);

        // ECMAScript: `#field in obj` — RHS는 ShiftExpression이어야 함.
        // bare `#field`은 ShiftExpression이 아니므로 RHS에 올 수 없다.
        // 예: `#field in #field in this` → 내부 `#field in #field`의 RHS `#field`이 bare → 에러
        if (op_kind == .kw_in and !right.isNone()) {
            if (self.ast.getNode(right).tag == .private_identifier) {
                try self.addErrorCode(self.ast.getNode(right).span, "Private name '#' is not valid as right-hand side of `in` expression", .private_rhs_in);
            }
        }

        // ?? 의 오른쪽에 괄호 없는 &&/|| 이 있으면 에러 (재귀 호출로 감지 못한 케이스)
        // 예: 0 ?? 0 && true → right = (0 && true) = logical_expression
        if (op_kind == .question2 and !right.isNone()) {
            const right_node = self.ast.getNode(right);
            if (right_node.tag == .logical_expression) {
                const right_op: Kind = @fromBackingInt(@intCast(right_node.data.binary.flags));
                if (right_op == .amp2 or right_op == .pipe2) {
                    try self.addErrorCode(right_node.span, "Cannot mix '??' with '&&' or '||' without parentheses", .nullish_mix_logical);
                }
            }
        }

        const tag: Tag = if (is_logical) .logical_expression else .binary_expression;

        left = try self.ast.addNode(.{
            .tag = tag,
            .span = .{ .start = left_start, .end = self.currentSpan().start },
            .data = .{ .binary = .{ .left = left, .right = right, .flags = @backingInt(op_kind) } },
        });
    }

    return left;
}

/// 깊이 가드 초크포인트 ③ (#4519). 접두 단항 체인(`!!!!x` · `typeof typeof x` ·
/// `await await x` · `- - x`)은 이 함수의 self-recursion 이라 assignment 를 지나지 않는다
/// — 여기서 세지 않으면 그대로 SIGSEGV (실측 1,161단계).
pub fn parseUnaryExpression(self: *Parser) ParseError2!NodeIndex {
    if (self.expr_depth >= max_expr_depth) return exprDepthOverflow(self);
    self.expr_depth += 1;
    defer self.expr_depth -= 1;

    const kind = self.current();
    switch (kind) {
        .bang, .tilde, .minus, .plus, .kw_typeof, .kw_void, .kw_delete => {
            const start = self.currentSpan().start;
            const is_delete = kind == .kw_delete;
            try self.advance();
            const operand = try parseUnaryExpression(self);
            // strict mode: delete identifier → SyntaxError (ECMAScript 12.5.3.1)
            // delete of private field → always SyntaxError (ECMAScript 13.5.1.1)
            // delete (this.#x), delete this?.#x 도 포함
            if (is_delete and !operand.isNone()) {
                var del_target = operand;
                // 괄호 unwrap
                while (!del_target.isNone()) {
                    const dt = self.ast.getNode(del_target);
                    if (dt.tag == .parenthesized_expression) {
                        del_target = dt.data.unary.operand;
                    } else break;
                }
                if (!del_target.isNone()) {
                    const del_node = self.ast.getNode(del_target);
                    if (del_node.tag == .static_member_expression or
                        del_node.tag == .computed_member_expression or
                        del_node.tag == .private_field_expression)
                    {
                        const de = del_node.data.extra;
                        const right_idx: NodeIndex = if (de + 1 < self.ast.extra_data.items.len) @fromBackingInt(@intCast(self.ast.extra_data.items[de + 1])) else NodeIndex.none;
                        if (!right_idx.isNone() and @backingInt(right_idx) < self.ast.nodes.items.len) {
                            if (self.ast.getNode(right_idx).tag == .private_identifier) {
                                try self.addErrorCode(del_node.span, "Private fields cannot be deleted", .private_delete);
                            }
                        }
                    }
                }
            }
            // delete (x) 도 괄호를 통과하여 체크
            if (is_delete and self.is_strict_mode and !operand.isNone()) {
                var target = operand;
                while (!target.isNone()) {
                    const t = self.ast.getNode(target);
                    if (t.tag == .identifier_reference) {
                        try self.addErrorCode(t.span, "Deleting an identifier is not allowed in strict mode", .delete_identifier_strict);
                        break;
                    } else if (t.tag == .parenthesized_expression) {
                        target = t.data.unary.operand;
                    } else break;
                }
            }
            {
                const ue = try self.ast.addExtras(&.{ @backingInt(operand), @backingInt(kind) });
                return try self.ast.addNode(.{
                    .tag = .unary_expression,
                    .span = .{ .start = start, .end = self.currentSpan().start },
                    .data = .{ .extra = ue },
                });
            }
        },
        .plus2, .minus2 => {
            const start = self.currentSpan().start;
            try self.advance();
            const operand = try parseUnaryExpression(self);
            // ++/-- operand는 유효한 assignment target이어야 함
            try self.coverExpressionToSimpleTarget(operand);
            {
                const ue = try self.ast.addExtras(&.{ @backingInt(self.unwrapWriteTarget(operand)), @backingInt(kind) });
                return try self.ast.addNode(.{
                    .tag = .update_expression,
                    .span = .{ .start = start, .end = self.currentSpan().start },
                    .data = .{ .extra = ue },
                });
            }
        },
        .kw_await => {
            // enum 초기값에서 await은 다른 멤버를 참조하는 식별자로 취급한다.
            // 예: enum X { await = 1, y = await } → y의 초기값은 await 멤버 참조
            if (self.in_enum_initializer) {
                return parsePostfixExpression(self);
            }
            // static initializer에서 await 사용 금지 (ECMAScript 15.7.14)
            // module mode에서 await expression으로 파싱되기 전에 체크해야 함
            // The body of an async arrow function in the block may use it.
            if (self.in_static_initializer and !(self.ctx.in_function and self.ctx.in_async)) {
                try self.addErrorCode(self.currentSpan(), "'await' is not allowed in class static initializer", .await_in_static_initializer);
            }
            // formal parameter 안에서 await expression 금지 (ECMAScript 14.1.2)
            if (self.in_formal_parameters and self.ctx.in_async) {
                try self.addErrorCode(self.currentSpan(), "'await' expression is not allowed in formal parameters", .await_in_parameters);
            }
            // async 함수 안에서는 항상 await_expression.
            // module top-level(함수 밖)에서는 top-level await.
            // module 안 일반 함수 body에서는 await을 식별자로 취급 → strict mode 에러.
            // ECMAScript: FunctionBody[~Yield, ~Await] → await은 keyword가 아님.
            if (self.ctx.in_async or (self.is_module and !self.in_namespace and !self.ctx.in_function)) {
                self.noteAwait();
                const start = self.currentSpan().start;
                try self.advance();
                const operand = try parseUnaryExpression(self);
                return try self.ast.addNode(.{
                    .tag = .await_expression,
                    .span = .{ .start = start, .end = self.currentSpan().start },
                    .data = .{ .unary = .{ .operand = operand, .flags = 0 } },
                });
            }
            // module 안 일반 함수에서 await 사용 → strict mode 위반 에러
            if (self.is_module and !self.in_namespace and self.ctx.in_function and !self.ctx.in_async) {
                try self.addErrorCode(self.currentSpan(), "'await' is not allowed in non-async function in module code", .await_in_non_async_module);
            }
            // async 밖 + script mode에서는 식별자로 파싱
            return parsePostfixExpression(self);
        },
        // yield expression은 parseAssignmentExpression에서 처리됨 (ECMAScript 14.4)
        // generator 안에서 여기에 도달하면 identifier reference로 해석 → 에러
        .kw_yield => {
            // generator 가 아닌 함수 본문에서 yield 사용 → 명확한 진단 (#2210).
            // await 패턴 (in_async / in_module 비교) 과 동일하게 in_generator
            // 검사 후 fail 하면 yield 키워드 위치에 진단 emit. fallthrough 로
            // identifier 처리는 유지해 후속 토큰에 cascade 에러가 나지 않도록.
            if (self.is_module and !self.in_namespace and self.ctx.in_function and !self.ctx.in_generator) {
                try self.addErrorCode(self.currentSpan(), "'yield' is not allowed outside generator function", .yield_outside_generator);
            }
            return parsePostfixExpression(self);
        },
        else => return parsePostfixExpression(self),
    }
}

fn parsePostfixExpression(self: *Parser) ParseError2!NodeIndex {
    var expr = try parseCallExpression(self);

    // 후위 ++/--
    if ((self.current() == .plus2 or self.current() == .minus2) and
        !self.scanner.token.has_newline_before)
    {
        // ++/-- operand는 유효한 assignment target이어야 함
        try self.coverExpressionToSimpleTarget(expr);
        const expr_start = self.ast.getNode(expr).span.start;
        const kind = self.current();
        try self.advance();
        {
            const ue = try self.ast.addExtras(&.{ @backingInt(self.unwrapWriteTarget(expr)), @as(u32, @backingInt(kind)) | ast_mod.UnaryFlags.postfix });
            expr = try self.ast.addNode(.{
                .tag = .update_expression,
                .span = .{ .start = expr_start, .end = self.currentSpan().start },
                .data = .{ .extra = ue },
            });
        }
    }

    // TS non-null assertion (expr!) — parseCallExpression 내부에서 처리
    // (체이닝 지원: foo()!.bar!.baz)

    // TS/Flow: as Type / satisfies Type (체이닝 가능: x as A as B)
    // Flow는 as만 지원 (satisfies 없음)
    // ASI: `bar\nas(null)` → 줄바꿈 뒤의 as는 타입 캐스트가 아니라 함수 호출
    while (self.current() == .identifier and !self.scanner.token.has_newline_before) {
        const text = self.tokenText();
        const is_as = std.mem.eql(u8, text, "as");
        // match pattern 안의 `as` 는 type-cast 가 아니라 binding 구분자.
        if (is_as and self.flow_in_match_pattern) break;
        const is_satisfies = !is_as and !self.is_flow and std.mem.eql(u8, text, "satisfies");
        if (!is_as and !is_satisfies) break;
        const expr_start = self.ast.getNode(expr).span.start;
        try self.advance();
        _ = try self.parseType();
        const tag: @import("ast.zig").Node.Tag = if (is_satisfies)
            .ts_satisfies_expression
        else if (self.is_flow)
            .flow_as_expression
        else
            .ts_as_expression;
        // codegen 은 operand 만 출력하고 type annotation 은 스트리핑하므로
        // type 참조는 저장하지 않는다. layout=.unary (ast.zig getLayout 참고).
        expr = try self.ast.addUnaryNode(
            tag,
            .{ .start = expr_start, .end = self.currentSpan().start },
            expr,
            0,
        );
    }

    return expr;
}

pub fn parseCallExpression(self: *Parser) ParseError2!NodeIndex {
    const has_pure_comment = self.scanner.token.has_pure_comment_before;
    var expr = try parsePrimaryExpression(self);

    // optional chain 영역 플래그. `?.` 가 한 번 나오면 그 뒤로 `.x`/`()`/`[i]`/`!` 로 체인이
    // 이어지는 동안 계속 true 로 유지한다 — ECMAScript(13.3.1.1): `?.` 이후 체인 전체가
    // OptionalChain 이고, OptionalChain 위의 tagged template(`a?.b.c`x``)은 SyntaxError.
    // 직전 링크만 보면 중간에 비-optional 링크가 끼는 `a?.b.c`x`` 를 놓친다(node/esbuild 거부).
    // paren 으로 체인이 끊기면(`(a?.b)`x``) 안쪽은 별도 parseCallExpression 호출이라 false 로
    // 시작 → 유효.
    var in_optional_chain = false;
    // optional chain 위 tagged template SyntaxError 는 체인당 1회만(node/esbuild 동형).
    var reported_optional_template = false;
    // argless-new 가 head 인 optional chain 진단은 체인당 1회만 (체인의 head 는 고정이라
    // 매 `?.` 마다 walk 가 같은 argless new 를 재발견 → 중복 방지). V8 도 1개.
    var reported_new_optional = false;

    while (true) {
        const expr_start = self.ast.getNode(expr).span.start;
        switch (self.current()) {
            .l_paren => {
                // super() 호출은 constructor에서만 허용
                if (self.ast.getNode(expr).tag == .super_expression and !self.allow_super_call) {
                    try self.addErrorCode(self.ast.getNode(expr).span, "'super()' is only allowed in a class constructor", .super_call_outside_constructor);
                }
                // 함수 호출
                try self.advance();
                const arg_list = try parseArgumentList(self);
                const call_extra = try self.ast.addExtras(&.{
                    @backingInt(expr), arg_list.start, arg_list.len, 0,
                });

                // Inline scan: require("specifier") → CJS import record
                const call_span = Span{ .start = expr_start, .end = self.currentSpan().start };
                if (self.enable_scan and self.scan_dead_depth == 0) {
                    scan.scanRequireCall(self, expr, arg_list, call_span);
                    scan.scanRequireContextCall(self, expr, arg_list, call_span);
                    scan.scanObjectDefinePropertyCjs(self, expr, arg_list);
                }

                expr = try self.ast.addNode(.{
                    .tag = .call_expression,
                    .span = call_span,
                    .data = .{ .extra = call_extra },
                });
                if (self.enable_scan) scan.scanGlobCall(self, expr);
            },
            .dot => {
                // 멤버 접근: a.b
                try self.advance();
                const prop = try parseIdentifierName(self);
                // super.#private → SyntaxError (ECMAScript: SuperProperty doesn't include PrivateName)
                if (!prop.isNone() and self.ast.getNode(prop).tag == .private_identifier) {
                    const obj_node = self.ast.getNode(expr);
                    if (obj_node.tag == .super_expression) {
                        try self.addErrorCode(self.ast.getNode(prop).span, "Private field access on super is not allowed", .private_super_access);
                    }
                }
                {
                    const prop_end = if (!prop.isNone()) self.ast.getNode(prop).span.end else self.currentSpan().start;
                    const me = try self.ast.addExtras(&.{ @backingInt(expr), @backingInt(prop), 0 });
                    expr = try self.ast.addNode(.{
                        .tag = if (!prop.isNone() and self.ast.getNode(prop).tag == .private_identifier)
                            .private_field_expression
                        else
                            .static_member_expression,
                        .span = .{ .start = expr_start, .end = prop_end },
                        .data = .{ .extra = me },
                    });
                }
            },
            .l_bracket => {
                // decorator 안에서는 computed member access 금지
                // @dec ["method"]() → ["method"]은 다음 class member의 computed key
                if (self.ctx.in_decorator) break;
                // 계산된 멤버 접근: a[b] — `in` 연산자 허용 (ECMAScript: [+In])
                try self.advance();
                const prop = try parseBracketedExpression(self);
                try self.expect(.r_bracket);
                {
                    const me = try self.ast.addExtras(&.{ @backingInt(expr), @backingInt(prop), 0 });
                    expr = try self.ast.addNode(.{
                        .tag = .computed_member_expression,
                        .span = .{ .start = expr_start, .end = self.currentSpan().start },
                        .data = .{ .extra = me },
                    });
                }
            },
            .question_dot => {
                // optional chaining: a?.b, a?.[b], a?.()
                if (self.ast.getNode(expr).tag == .super_expression) {
                    try self.addErrorCode(self.ast.getNode(expr).span, "'super' cannot be used as the base of an optional chain", .super_in_optional_chain);
                }
                // ECMAScript: OptionalChain 의 base 는 MemberExpression/CallExpression 만 가능.
                // base 체인 head 가 인자 없는 new(NewExpression)면 SyntaxError(`new new a()?.b`,
                // `new new a().b?.c`, `new a\`tpl\`?.b`). 인자 있는 new·call·기타 head 는 유효.
                if (!reported_new_optional) {
                    const head_new = optionalChainArglessNewHead(self, expr);
                    if (!head_new.isNone()) {
                        // 단, 그 new 의 callee 에 이미 `?.` 가 있었다면(`new a?.b\`x\`?.c`)
                        // parseNewCallee 가 *같은 new* 로 623 을 이미 보고했다. 여기서 또 내면
                        // 한 new 에 623 이 2번 (#4048). callee_optional_chain 비트로 판별한다 —
                        // callee 의 `?.` 는 복구 과정에서 비-optional 멤버로 소비돼 AST 구조만
                        // 봐서는 알 수 없기 때문.
                        const head_flags = self.ast.readExtra(self.ast.getNode(head_new).data.extra, 3);
                        if ((head_flags & ast_mod.CallFlags.callee_optional_chain) == 0) {
                            try self.addErrorCode(self.ast.getNode(expr).span, "Invalid optional chain in 'new' expression", .optional_chain_new);
                        }
                        // 보고했든 (callee 보고로) 생략했든 이 체인의 argless-new head 는 처리 완료.
                        // 뒤따르는 `?.` 마다 같은 head 를 재발견하므로 여기서 닫는다.
                        reported_new_optional = true;
                    }
                }
                try self.advance(); // skip ?.
                if (self.current() == .l_bracket) {
                    // a?.[expr] — `in` 연산자 허용 (ECMAScript: [+In])
                    try self.advance();
                    const prop = try parseBracketedExpression(self);
                    try self.expect(.r_bracket);
                    {
                        const me = try self.ast.addExtras(&.{ @backingInt(expr), @backingInt(prop), 1 }); // 1 = optional
                        expr = try self.ast.addNode(.{
                            .tag = .computed_member_expression,
                            .span = .{ .start = expr_start, .end = self.currentSpan().start },
                            .data = .{ .extra = me },
                        });
                    }
                } else if (self.current() == .l_paren or self.isAtOpeningAngleBracket()) {
                    // a?.() or a?.<Type>()
                    // TS type arguments: speculatively parse, skip if followed by (
                    if (self.isAtOpeningAngleBracket()) {
                        if (!trySkipTypeArgsSpeculative(self, false, followedByParenOnly)) {
                            // type args failed, fall through to a?.b (identifier)
                            const prop = try parseIdentifierName(self);
                            {
                                const prop_end = if (!prop.isNone()) self.ast.getNode(prop).span.end else self.currentSpan().start;
                                const me = try self.ast.addExtras(&.{ @backingInt(expr), @backingInt(prop), 1 }); // 1 = optional
                                expr = try self.ast.addNode(.{
                                    .tag = .static_member_expression,
                                    .span = .{ .start = expr_start, .end = prop_end },
                                    .data = .{ .extra = me },
                                });
                            }
                            in_optional_chain = true;
                            continue;
                        }
                    }
                    // Now at '(' — parse call
                    try self.advance();
                    const arg_list = try parseArgumentList(self);
                    const oc_extra = try self.ast.addExtras(&.{
                        @backingInt(expr), arg_list.start, arg_list.len, ast_mod.CallFlags.optional_chain,
                    });
                    expr = try self.ast.addNode(.{
                        .tag = .call_expression,
                        .span = .{ .start = expr_start, .end = self.currentSpan().start },
                        .data = .{ .extra = oc_extra },
                    });
                } else {
                    // a?.b (또는 a?.#x)
                    const prop = try parseIdentifierName(self);
                    {
                        const prop_end = if (!prop.isNone()) self.ast.getNode(prop).span.end else self.currentSpan().start;
                        const me = try self.ast.addExtras(&.{ @backingInt(expr), @backingInt(prop), 1 }); // 1 = optional
                        // 비-optional `.` 경로와 동일하게 prop이 private_identifier이면 private_field_expression.
                        // 이 분기 누락 시 `a?.#x` 가 static_member_expression 으로 잘못 태깅되어
                        // private field lowering이 안 돌고 codegen 그대로 `o.#x` 출력 → 런타임 에러 (#1492).
                        expr = try self.ast.addNode(.{
                            .tag = if (!prop.isNone() and self.ast.getNode(prop).tag == .private_identifier)
                                .private_field_expression
                            else
                                .static_member_expression,
                            .span = .{ .start = expr_start, .end = prop_end },
                            .data = .{ .extra = me },
                        });
                    }
                }
                in_optional_chain = true;
                continue;
            },
            .no_substitution_template, .template_head => {
                // tagged template 금지: optional chain 위의 tagged template 은 SyntaxError
                // (ECMAScript 13.3.1.1). `?.` 직후뿐 아니라 그 뒤로 체인이 이어진 경우
                // (`a?.b.c`x``)도 거부 — in_optional_chain 이 체인 동안 sticky. 진단은 1회.
                if (in_optional_chain and !reported_optional_template) {
                    try self.addErrorCode(self.currentSpan(), "Tagged template cannot be used in optional chain", .tagged_template_optional);
                    reported_optional_template = true;
                }
                // tagged template: expr`text` 또는 expr`text${...}...`
                expr = try finishTaggedTemplate(self, expr, expr_start);
            },
            .l_angle, .shift_left => {
                // TS generic type arguments: foo<Type>() or foo<<T>() => T>()
                // Speculative parse: try parsing <Type>, check if followed by ( or `
                // If not, restore state and let binary expression handle < as comparison.
                //
                // 두 단계 가드:
                //   1. literal LHS — generic-call target 불가 (TSC 의
                //      `canTryReparseTypeArguments`). 진입 자체 차단해 일반
                //      `1 << N` 도 빠르게 통과.
                //   2. 이미 outer speculation 안 — inner `<T>(x = expr) => R`
                //      generic function type 의 parameter default 가 다시
                //      expression-mode 로 재진입한 상황. 그 안의 `<<` 가 또
                //      speculation 을 발화하면 O(2^N) nest 폭주
                //      (TSC conformance `parserRealSource2.ts`). esbuild/oxc 는
                //      inner type-parser 가 expression-mode 로 가지 않게 설계.
                if (self.ast.getNode(expr).tag.isLiteralTag()) break;
                if (self.in_type_args_speculation) break;
                if (!trySkipTypeArgsSpeculative(self, true, type_args.canFollowTypeArgumentsInExpression)) break;
            },
            .bang => {
                // TS non-null assertion: expr!
                // `!` 뒤에 `.`, `[`, `(` 가 오면 체이닝 (foo()!.bar)
                // 줄바꿈 뒤의 `!`는 논리 NOT으로 해석해야 하므로 제외
                if (self.scanner.token.has_newline_before) break;
                // non-null assertion은 postfix 연산자이므로 뒤의 `/`는 division이어야 한다.
                // .bang은 slashIsRegex()에서 regex로 판정되므로 .r_paren으로 오버라이드한다.
                self.scanner.prev_token_kind = .r_paren;
                try self.advance();
                expr = try self.ast.addNode(.{
                    .tag = .ts_non_null_expression,
                    .span = .{ .start = expr_start, .end = self.currentSpan().start },
                    .data = .{ .unary = .{ .operand = expr, .flags = 0 } },
                });
            },
            else => break,
        }
    }

    if (has_pure_comment) markPureCall(self, expr);
    return expr;
}

/// A `/* @__PURE__ */` in front of a chain says that nobody misses all of it: the mark goes to its
/// last call (`styled.div.withConfig({})(css)`). The call may stand alone in parentheses, which is
/// how a class for ES5 is written: `(function () { ... }())`. In `(make()).x` it does not.
fn markPureCall(self: *Parser, chain: NodeIndex) void {
    var target = chain;
    var in_parentheses = false;
    var reads_member = false;
    while (!target.isNone()) {
        const node = self.ast.getNode(target);
        switch (node.tag) {
            .call_expression, .new_expression => {
                if (self.ast.hasExtra(node.data.extra, 3)) self.ast.extra_data.items[node.data.extra + 3] |= ast_mod.CallFlags.is_pure;
                return;
            },
            .static_member_expression, .computed_member_expression, .private_field_expression => {
                if (in_parentheses) return;
                reads_member = true;
                target = self.ast.readExtraNode(node.data.extra, 0);
            },
            .parenthesized_expression => {
                if (reads_member) return;
                in_parentheses = true;
                target = node.data.unary.operand;
            },
            else => {
                if (!ast_mod.Node.Tag.isTransparentTypeWrapper(node.tag)) return;
                target = node.data.unary.operand;
            },
        }
    }
}

/// type argument를 speculatively 파싱하고 AST를 롤백한다.
/// 성공하면 스캐너를 type argument 뒤로 전진시킨 채 true 반환.
/// 실패하면 원래 위치로 복원하고 false 반환.
/// strict=true: parseTypeArgumentsInExpression (>=/>>/>>>를 비교로 처리)
/// strict=false: parseTypeArguments (optional chaining 등 모호하지 않은 컨텍스트)
fn trySkipTypeArgsSpeculative(self: *Parser, comptime strict: bool, comptime follow: fn (*const Parser) bool) bool {
    if (!self.isAtOpeningAngleBracket()) return false;
    const checkpoint = Parser.SpeculationCheckpoint.save(self);
    const saved_in_spec = self.in_type_args_speculation;
    self.in_type_args_speculation = true;
    defer self.in_type_args_speculation = saved_in_spec;

    const type_args_ok = blk: {
        _ = (if (strict) self.parseTypeArgumentsInExpression() else self.parseTypeArguments()) catch {
            break :blk false;
        };
        if (checkpoint.errorAdded(self)) break :blk false;
        break :blk follow(self);
    };

    // Flow: `f<T>( name : Type )` 의 `( name :` 는 parenthesized typecast 으로,
    // generic-call argument 로는 유효하지 않다(call arg 에 `name:` 불가). 따라서
    // 이 형태는 generic-call 이 아니라 relational `(f < T) > (name: Type)` 이
    // 유일 해석(babel 동일: type-generics/async-arrow-like 는 BinaryExpression).
    // type-args 확정을 취소해 `<`/`>` 가 비교 연산자로 처리되게 한다.
    if (type_args_ok and self.is_flow and self.current() == .l_paren and
        flowTypecastParenFollows(self))
    {
        checkpoint.rollback(self);
        return false;
    }

    if (type_args_ok) {
        checkpoint.rollbackKeepScanner(self);
    } else {
        checkpoint.rollback(self);
    }
    return type_args_ok;
}

/// 현재 `(` 직후가 `<simple> :` (parenthesized Flow typecast) 인지 — 2-token
/// lookahead. call argument 는 `name:` 로 시작할 수 없으므로, 이 형태면
/// 선행 `<...>` 는 type-args 가 아니라 비교 연산자다. `advance()` 로 전진하나
/// SpeculationCheckpoint + `defer rollback` 으로 전 경로 scanner/parser 복원.
fn flowTypecastParenFollows(self: *Parser) bool {
    const cp = Parser.SpeculationCheckpoint.save(self);
    defer cp.rollback(self);
    self.advance() catch return false; // skip '('
    // typecast 피연산자 시작: identifier / 비예약 keyword / this / string literal
    const t = self.current();
    const operand_ok = t == .identifier or t == .kw_this or t == .string_literal or
        (t.isKeyword() and !t.isReservedKeyword());
    if (!operand_ok) return false;
    self.advance() catch return false; // skip operand
    return self.current() == .colon; // `( name :` → typecast paren
}

fn followedByParenOnly(self: *const Parser) bool {
    return self.current() == .l_paren;
}

/// `?.`(OptionalChain)의 base 체인 head 가 *인자 없는* new(NewExpression)면 그 new 노드를,
/// 아니면 `.none` 을 반환한다.
/// ECMAScript: OptionalChain 의 base 는 MemberExpression/CallExpression 만 가능하므로,
/// 비-optional 멤버 접근(`.x`/`[k]`/`#p`)·tagged template 만 거쳐 인자 없는 new 에 도달하면
/// SyntaxError(`new new a().b?.c`, `new a\`tpl\`?.b` 등). 인자 있는 new(MemberExpression)·
/// call_expression·그 외 head 에서 멈춘다(유효). 즉시 base 가 argless new 인 `new new a()?.b`
/// 도 이 walk 의 첫 step 에서 잡힌다. depth 가드로 무한루프 방지(정상 AST 는 짧다).
/// 노드를 돌려주는 이유: 호출부가 head new 의 `callee_optional_chain` 비트를 보고 "이미
/// parseNewCallee 가 같은 new 로 623 을 보고했는지" 판단해야 하기 때문 (#4048).
///
/// **괄호 없는** TS/Flow 타입 래퍼(`!`/`as T`/`satisfies T`/`<T>x`/`x<T>`)는 투명하게
/// 통과한다 — 타입 소거 후 남는 JS 형태가 같기 때문(`new a\`x\`!?.b` 는 `new a\`x\`?.b` 와
/// 동일하게 SyntaxError). 통과하지 않으면 head 를 못 찾아 진단을 놓쳤다(#4500).
/// 반대로 **괄호는 통과하지 않는다** — `(new a)?.b` 는 base 가 PrimaryExpression 이라 유효.
/// Flow 의 `(x: T)` cast(`flow_type_cast_expression`)는 괄호 그 자체라 `isTransparentTypeWrapper`
/// 가 아니라 `isParenFreeTypeWrapper` 를 써야 한다 — 안 그러면 유효한 `(new a: any)?.b` 를
/// 오거부한다.
fn optionalChainArglessNewHead(self: *const Parser, base: NodeIndex) NodeIndex {
    var cur = base;
    var guard: u32 = 0;
    while (guard < 100_000) : (guard += 1) {
        if (cur.isNone() or @backingInt(cur) >= self.ast.nodes.items.len) return .none;
        const node = self.ast.getNode(cur);
        if (ast_mod.Node.Tag.isParenFreeTypeWrapper(node.tag)) {
            cur = node.data.unary.operand;
            continue;
        }
        switch (node.tag) {
            .static_member_expression,
            .computed_member_expression,
            .private_field_expression,
            .tagged_template_expression,
            => {
                // member 의 object / tagged template 의 tag = extra[0].
                // `.none`/범위 밖은 루프 선두 가드가 잡는다(#4500).
                cur = self.ast.readExtraNode(node.data.extra, 0);
            },
            .new_expression => {
                const had_args = (self.ast.readExtra(node.data.extra, 3) & ast_mod.CallFlags.had_arguments) != 0;
                return if (had_args) .none else cur;
            },
            else => return .none,
        }
    }
    return .none;
}

/// new callee 에서 optional chain(`?.`)을 봤으면 new 노드에 남길 flag 비트.
fn newCalleeOptionalFlag(callee_optional: bool) u32 {
    return if (callee_optional) ast_mod.CallFlags.callee_optional_chain else 0;
}

fn finishNewExpressionWithArgs(self: *Parser, start: u32, callee: NodeIndex, arg_list: NodeList, callee_optional: bool) !NodeIndex {
    // had_arguments: 인자 절(괄호)이 있는 new = MemberExpression → trailing optional chain
    // (`new a()?.b`)의 valid base. 무인자 new 경로는 had_arguments 를 빼두어 `new new a()?.b`/
    // `new new a().b?.c` 등을 optionalChainArglessNewHead 가 잡아낸다.
    const ne = try self.ast.addExtras(&.{
        @backingInt(callee),
        arg_list.start,
        arg_list.len,
        ast_mod.CallFlags.had_arguments | newCalleeOptionalFlag(callee_optional),
    });
    const new_expr = try self.ast.addNode(.{
        .tag = .new_expression,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .extra = ne },
    });
    if (self.enable_scan and self.scan_dead_depth == 0) {
        scan.scanAssetUrl(self, callee, arg_list);
        scan.scanWorkerNewExpression(self, callee, arg_list);
    }
    return new_expr;
}

/// 인자 절(괄호)이 없는 new (`new a`, `new new a()` 의 바깥 new = NewExpression).
/// had_arguments unset → `optionalChainArglessNewHead` 가 이 비트로 trailing
/// `?.`(`new new a()?.b`)를 거부한다.
///
/// extras 레이아웃을 `finishNewExpressionWithArgs` 와 **단일 소스**로 유지한다. 예전엔 두 곳에
/// 복붙돼 있어, 새 플래그를 한쪽에만 넣으면 조용히 유실됐다 (#4048).
fn finishNewExpressionNoArgs(
    self: *Parser,
    start: u32,
    callee: NodeIndex,
    callee_optional: bool,
) !NodeIndex {
    const extra = try self.ast.addExtras(&.{
        @backingInt(callee), 0, 0, newCalleeOptionalFlag(callee_optional),
    });
    return try self.ast.addNode(.{
        .tag = .new_expression,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .extra = extra },
    });
}

/// `tag_expr` 뒤의 template literal 을 소비해 tagged template 노드를 만든다
/// (ECMAScript `MemberExpression: MemberExpression TemplateLiteral`).
/// postfix 루프와 new callee 루프(parseNewCallee)의 공용 구현 — 두 곳의 tagged template
/// 생성이 갈라지면 `new tag\`x\`.B()` 같은 형태가 한쪽에서만 붙는다(#4500).
fn finishTaggedTemplate(self: *Parser, tag_expr: NodeIndex, start: u32) !NodeIndex {
    // tagged template 에서는 잘못된 이스케이프 허용 (cooked 가 undefined)
    const tmpl = if (self.current() == .template_head)
        try parseTemplateLiteral(self, true)
    else blk: {
        const tmpl_span = self.currentSpan();
        try self.advance();
        // no-substitution template — text 는 span 에서 직접 읽으므로
        // 자식 리스트는 비어 있다. layout=.list 에 맞춰 빈 NodeList 저장.
        break :blk try self.ast.addListNode(
            .template_literal,
            tmpl_span,
            .{ .start = 0, .len = 0 },
        );
    };
    const te = try self.ast.addExtras(&.{ @backingInt(tag_expr), @backingInt(tmpl), 0 });
    return try self.ast.addNode(.{
        .tag = .tagged_template_expression,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .extra = te },
    });
}

/// new 표현식의 callee를 파싱한다.
/// member access (.prop, [expr], `tpl`)만 허용하고 호출 ()은 상위에서 처리.
///
/// 중첩 new(`new new a()`)는 **여기서 재귀하지 않는다** — 아래 `parsePrimaryExpression` 의
/// `kw_new` 분기가 만들고, 그 결과를 member 루프로 흘린다 (#4500).
///
/// `out_callee_optional`: **이 callee** 에서 `?.` 를 만나 ZNTC0623 을 보고했으면 true 로 set
/// 한다(set 만 한다 = OR 누적). 호출부는 이 값을 new 노드의 `callee_optional_chain` 비트로
/// 남겨, postfix 루프가 *같은 new* 를 trailing `?.` 로 재보고하지 않게 한다 (#4048).
///
/// 중첩 new 는 각자의 플래그를 갖는다 — 안쪽 new 는 `parsePrimaryExpression` 이 자기 지역
/// 변수로 받아 자기 노드에 찍는다. 즉 안쪽 보고가 바깥 new 로 전파되지 않아, 바깥 new 의
/// 별개 위반이 조용히 사라지는 일이 없다(#4048 리뷰 요구사항이 구조적으로 성립).
/// 깊이 가드 초크포인트 ④ (#4519). `new new new … X` 는 primary → newCallee → primary 로
/// 되돌아오는 사이클이라 assignment/binary/unary 를 지나지 않는다 (실측 1,177단계).
fn parseNewCallee(self: *Parser, out_callee_optional: *bool) ParseError2!NodeIndex {
    if (self.expr_depth >= max_expr_depth) return exprDepthOverflow(self);
    self.expr_depth += 1;
    defer self.expr_depth -= 1;

    // ECMAScript: new import(...) / new import.source(...) / new import.defer(...) は금지
    // 단, new import.meta 는 허용 (import.meta는 MemberExpression)
    if (self.current() == .kw_import) {
        const import_span = self.currentSpan();
        // parsePrimaryExpression이 import를 파싱한 뒤 결과 tag를 확인:
        // - meta_property (import.meta) → 유효
        // - import_expression (import(...)) → 에러
        // - call_expression (import.source/defer(...)) → 에러
        // 미리 에러를 보고하되, import.meta인 경우만 통과시킴
        const next = try self.peekNextKind();
        if (next != .dot) {
            // import( → 동적 import는 new 불가
            try self.addErrorCode(import_span, "'import' cannot be used with 'new'", .import_cannot_new);
        }
        // import. → parsePrimaryExpression에서 처리
        // 결과를 확인하여 import.source/defer면 에러
    }
    // primary expression + member chain (호출 제외).
    // 중첩 new(`new new Inner().C()`)도 parsePrimaryExpression 의 `kw_new` 분기가 그대로
    // 처리한다(new.target 포함) — 여기서 따로 재귀하지 않고 **아래 member 루프로 흘린다**.
    // 안쪽 new 뒤의 `.C`/`[k]`/`` `tpl` `` 는 ECMAScript 상 **바깥 new 의 callee** 에 속하기
    // 때문(`MemberExpression: new MemberExpression Arguments` → `new (new Inner().C)()`).
    // 예전엔 이 자리에서 중첩 new 를 만들고 즉시 return 해 `.C` 가 바깥 new *밖*으로
    // 새어나갔고, argless 로 끝난 바깥 new 에 codegen 이 `()` 를 붙여
    // `new new Inner()().C()` 라는 잘못된 코드를 진단 없이 방출했다(#4500).
    //
    // 이 위임 덕에 안쪽 new 의 callee 보고는 안쪽 `parsePrimaryExpression` 의 지역 플래그로
    // 끝나고, 바깥 `out_callee_optional` 에는 **이 루프가 직접 본 `?.`** 만 기록된다 — #4048 이
    // 별도 `inner_callee_optional` 지역변수로 막던 "안쪽→바깥 전파" 가 구조적으로 불가능해진다.
    var expr = try parsePrimaryExpression(self);
    // import.source(...) / import.defer(...)는 ImportCall (CallExpression)이므로 new 불가
    // parsePrimaryExpression이 전체 호출을 소비하므로 결과 tag를 확인
    if (!expr.isNone()) {
        const result_tag = self.ast.getNode(expr).tag;
        if (result_tag == .import_expression) {
            try self.addErrorCode(self.ast.getNode(expr).span, "'import' cannot be used with 'new'", .import_cannot_new);
        }
    }
    // new callee 에 optional chain(`a?.b`)이 있으면 SyntaxError — 진단은 callee 당 1회만.
    // 보고 여부는 out 파라미터로 new 노드까지 올려보낸다(로컬 플래그로 끝내면 postfix 루프가
    // 같은 new 를 모른 채 623 을 또 낸다 — #4048).
    //
    // `type_args_attempted`: 아래 루프의 `<T>` arm 이 speculation 을 **시도**했는지.
    // 루프 뒤의 마무리 speculation(예전 `kw_new` 자리의 호출)을 중복 실행하지 않기 위한 것 —
    // 시도해서 실패했다면 같은 파서 상태에서 다시 해도 결과가 같다 (#4505).
    var type_args_attempted = false;
    while (true) {
        const expr_start = self.ast.getNode(expr).span.start;
        switch (self.current()) {
            .dot => {
                try self.advance();
                const prop = try parseIdentifierName(self);
                {
                    const prop_end = if (!prop.isNone()) self.ast.getNode(prop).span.end else self.currentSpan().start;
                    const me = try self.ast.addExtras(&.{ @backingInt(expr), @backingInt(prop), 0 });
                    // `new obj.#priv()` — prop 이 private_identifier 면 private_field_expression 태그를
                    // 써야 transformer 가 `_priv.get(obj)` 로 lowering 함. 일반 `.dot` 경로와 동기화 (#1507).
                    expr = try self.ast.addNode(.{
                        .tag = if (!prop.isNone() and self.ast.getNode(prop).tag == .private_identifier)
                            .private_field_expression
                        else
                            .static_member_expression,
                        .span = .{ .start = expr_start, .end = prop_end },
                        .data = .{ .extra = me },
                    });
                }
            },
            .l_bracket => {
                try self.advance();
                // computed-member subscript 는 항상 [+In] (ECMAScript MemberExpression
                // `[ Expression ]`). for-init 등 allow_in=false 컨텍스트에서도 `new a[b in c]`
                // 의 `in` 을 허용해야 한다 — postfix `.l_bracket` 경로와 동일.
                const prop = try parseBracketedExpression(self);
                try self.expect(.r_bracket);
                {
                    const me = try self.ast.addExtras(&.{ @backingInt(expr), @backingInt(prop), 0 });
                    expr = try self.ast.addNode(.{
                        .tag = .computed_member_expression,
                        .span = .{ .start = expr_start, .end = self.currentSpan().start },
                        .data = .{ .extra = me },
                    });
                }
            },
            .question_dot => {
                // ECMAScript: new 의 callee(MemberExpression)는 OptionalExpression 일 수 없다
                // (`new a?.b()` / `new a.b?.c()` = SyntaxError). 진단은 callee 당 1회만 내고
                // (`out_callee_optional`), `?.`와 뒤따르는 멤버를 일반 멤버처럼 소비해 postfix
                // 루프가 `(new ...)?.x` 로 잘못 재해석하는 것을 막는다. paren 으로 감싼
                // `new (a?.b)()` 는 `?.`가 paren 내부라 이 루프에 도달하지 않아 유효 통과.
                if (!out_callee_optional.*) {
                    try self.addErrorCode(self.currentSpan(), "Invalid optional chain in 'new' expression", .optional_chain_new);
                    out_callee_optional.* = true;
                }
                try self.advance(); // consume `?.`
                if (self.current() == .l_bracket) {
                    // `?.[expr]` → computed (subscript 는 [+In]).
                    try self.advance();
                    const prop = try parseBracketedExpression(self);
                    try self.expect(.r_bracket);
                    const me = try self.ast.addExtras(&.{ @backingInt(expr), @backingInt(prop), 0 });
                    expr = try self.ast.addNode(.{
                        .tag = .computed_member_expression,
                        .span = .{ .start = expr_start, .end = self.currentSpan().start },
                        .data = .{ .extra = me },
                    });
                } else if (self.current() == .identifier or self.current() == .escaped_keyword or
                    self.current() == .escaped_strict_reserved or self.current() == .private_identifier or
                    self.current().isKeyword())
                {
                    // `?.name` → 일반 멤버명으로 소비. parseIdentifierName 이 멤버명을 받을 때만
                    // 호출하므로 "Identifier expected" 2차 에러(노이즈)가 안 붙는다.
                    const prop = try parseIdentifierName(self);
                    const prop_end = if (!prop.isNone()) self.ast.getNode(prop).span.end else self.currentSpan().start;
                    const me = try self.ast.addExtras(&.{ @backingInt(expr), @backingInt(prop), 0 });
                    expr = try self.ast.addNode(.{
                        .tag = if (!prop.isNone() and self.ast.getNode(prop).tag == .private_identifier)
                            .private_field_expression
                        else
                            .static_member_expression,
                        .span = .{ .start = expr_start, .end = prop_end },
                        .data = .{ .extra = me },
                    });
                } else {
                    // 멤버명 없음(`?.(` optional call / `?.\`tpl\`` / `?.<T>` / EOF / `;` 등) →
                    // break. 상위가 `(`/template/type-args 를 소비하거나 `new <callee>` 로
                    // 종료한다. 단일 623 진단 유지(2차 에러·dangling `.invalid` prop 없음).
                    break;
                }
            },
            .no_substitution_template, .template_head => {
                // `new tag\`x\`.B()` — tagged template 도 callee(MemberExpression)의 일부다
                // (`MemberExpression: MemberExpression TemplateLiteral`). 즉 callee 는
                // `` tag`x`.B `` 이고, 뒤의 `()` 만 바깥 new 의 Arguments 다. 이 arm 이 없어
                // `else => break` 로 빠지면 tag 가 new 밖에 남아 `` new tag()`x`.B() `` 로
                // 오파싱됐다(#4500).
                expr = try finishTaggedTemplate(self, expr, expr_start);
            },
            .l_angle, .shift_left => {
                // TS type arguments: `new a<T>\`x\`.B()` / `new a<T>.b()` / `new a<T>()`.
                // 타입 인자 **뒤**에 오는 `` `x` ``/`.B` 도 여전히 callee(MemberExpression)의
                // 일부이므로, speculation 을 이 루프 **안**에서 해야 뒤의 체인을 계속 흡수한다.
                // 예전엔 speculation 이 루프 *바깥*(`kw_new`)에 있어 `<T>` 를 건너뛴 뒤 체인이
                // 바깥 new 밖으로 새어나갔고, argless 로 끝난 new 에 codegen 이 `()` 를 붙여
                // `` new a()`x`.B() `` 를 진단 없이 방출했다 (#4505).
                //
                // 두 가드는 postfix 루프와 동일한 이유다: literal LHS 는 generic-call target 이
                // 될 수 없고, 이미 speculation 안이면 재진입이 O(2^N) 로 폭주한다. 가드로
                // break 하는 경우엔 `type_args_attempted` 를 세우지 않아, 루프 뒤 마무리
                // speculation 이 예전 동작을 그대로 이어받는다.
                if (self.ast.getNode(expr).tag.isLiteralTag()) break;
                if (self.in_type_args_speculation) break;
                type_args_attempted = true;
                // 성공: 스캐너가 `<T>` 뒤로 전진(타입 인자는 AST 에 남지 않는다) → 루프 계속.
                // 실패: `<` 는 비교 연산자 → 루프 종료(상위가 이항식으로 처리).
                if (!trySkipTypeArgsSpeculative(self, true, type_args.canFollowTypeArgumentsInExpression)) break;
            },
            .bang => {
                // TS non-null assertion: `new a!.b()` 의 callee 는 `a!.b` 다
                // (`new (a!.b)()`). `!` 는 타입 소거 후 사라지지만, **파싱 시점에** callee 안으로
                // 흡수하지 않으면 뒤의 `.b` 가 new 밖으로 새어나가 `new a().b()` 라는 다른
                // 프로그램이 된다 (#4505). postfix 루프의 `.bang` arm 과 동일한 규칙:
                //   - 줄바꿈 뒤의 `!` 는 논리 NOT 이므로 제외.
                //   - `!` 는 postfix 연산자 → 뒤의 `/` 는 regex 가 아니라 나눗셈.
                if (self.scanner.token.has_newline_before) break;
                self.scanner.prev_token_kind = .r_paren;
                try self.advance();
                expr = try self.ast.addNode(.{
                    .tag = .ts_non_null_expression,
                    .span = .{ .start = expr_start, .end = self.currentSpan().start },
                    .data = .{ .unary = .{ .operand = expr, .flags = 0 } },
                });
            },
            else => break,
        }
    }
    // 루프가 `<T>` 에 닿기 전에 빠져나온 경로(literal LHS·중첩 speculation 가드, `?.` 복구의
    // `new a?.<T>()`)를 위한 마무리 — 예전 `kw_new` 자리의 speculation 을 그대로 옮겼다.
    // 여기서 건너뛴 `<T>` 는 callee 가 아니라 **new 자신의** 타입 인자 위치다(`new a<T>()`).
    if (!type_args_attempted) {
        _ = trySkipTypeArgsSpeculative(self, true, type_args.canFollowTypeArgumentsInExpression);
    }
    return expr;
}

fn parsePrimaryExpression(self: *Parser) ParseError2!NodeIndex {
    const span = self.currentSpan();

    // contextual keyword도 expression 위치에서 식별자로 유효.
    // async는 제외 — async function/arrow에서 특수 처리 (아래 switch에서).
    // literal keyword (true, false, null)는 제외 — 아래 switch에서 boolean_literal/null_literal로 처리.
    if (self.current().canBeBindingName() and
        !self.current().isLiteralKeyword() and self.current() != .kw_async)
    {
        // Flow match expression: match (expr) { Pattern => expr, ... }
        if (self.is_flow and self.isContextual("match") and try flow_match.isStart(self))
            return flow_match.parseExpression(self);

        if (self.current() == .identifier) {
            if (self.in_class_field or self.in_static_initializer) {
                const text = self.resolveIdentifierText(span);
                if (std.mem.eql(u8, text, "arguments")) {
                    if (self.in_static_initializer) {
                        try self.addErrorCode(span, "'arguments' is not allowed in class static initializer", .arguments_class_static);
                    } else {
                        try self.addErrorCode(span, "'arguments' is not allowed in class field initializer", .arguments_class_field);
                    }
                }
            }
        }
        try self.checkIdentifierKeywordUse(span);
        try self.advance();
        return try self.ast.addNode(.{
            .tag = .identifier_reference,
            .span = span,
            .data = .{ .string_ref = span },
        });
    }

    switch (self.current()) {
        .decimal, .float, .hex, .octal, .binary, .positive_exponential, .negative_exponential => {
            return parseNumericLiteral(self);
        },
        .decimal_bigint, .binary_bigint, .octal_bigint, .hex_bigint => {
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .bigint_literal,
                .span = span,
                .data = .{ .none = 0 },
            });
        },
        .string_literal => {
            return parseStringLiteral(self);
        },
        .kw_true, .kw_false => {
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .boolean_literal,
                .span = span,
                .data = .{ .none = 0 },
            });
        },
        .kw_null => {
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .null_literal,
                .span = span,
                .data = .{ .none = 0 },
            });
        },
        .kw_this => {
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .this_expression,
                .span = span,
                .data = .{ .none = 0 },
            });
        },
        .kw_new => {
            // new expression: new Callee(args)
            // new는 중첩 가능: new new Foo()()
            try self.advance(); // skip 'new'

            // new.target — 메타 프로퍼티 (함수 안에서만 유효)
            if (self.current() == .dot) {
                const peek = try self.peekNextKind();
                if (peek == .kw_target) {
                    try self.advance(); // skip '.'
                    const target_span = self.currentSpan();
                    try self.advance(); // skip 'target'
                    // ECMAScript 15.1.1: new.target은 함수 본문 안에서만 허용
                    // arrow function은 외부의 allow_new_target을 상속
                    if (!self.allow_new_target) {
                        try self.addErrorCode(.{ .start = span.start, .end = target_span.end }, "'new.target' is not allowed outside of functions", .new_target_outside_function);
                    }
                    return try self.ast.addNode(.{
                        .tag = .meta_property,
                        .span = .{ .start = span.start, .end = target_span.end },
                        .data = .{ .none = 1 }, // 1 = new.target (0 = import.meta)
                    });
                }
            }

            // callee: 재귀적으로 new 또는 primary + member chain
            // callee 에 `?.` 가 있어 623 을 보고했으면 그 사실을 new 노드 flag 로 보존한다 (#4048).
            //
            // TS/Flow type argument(`new X<T>()`)의 skip 도 parseNewCallee 안에서 끝낸다 —
            // 여기(루프 바깥)에서 하면 `<T>` 뒤에 이어지는 callee 체인(`` new a<T>`x`.B() ``)을
            // 흡수할 수 없다 (#4505).
            var callee_optional = false;
            const callee = try parseNewCallee(self, &callee_optional);

            // 인자: (args) — 있으면 소비, 없으면 인자 없는 new (new Foo)
            if (self.current() == .l_paren) {
                try self.advance(); // skip (
                const arg_list = try parseArgumentList(self);
                return try finishNewExpressionWithArgs(self, span.start, callee, arg_list, callee_optional);
            }

            // 인자 없는 new: new Foo
            return try finishNewExpressionNoArgs(self, span.start, callee, callee_optional);
        },
        .kw_super => {
            // super expression: super() 또는 super.prop 또는 super[expr]
            // ECMAScript 12.3.7: super는 메서드 안에서만 허용
            // allow_super_property는 메서드 진입 시 true, 일반 함수 진입 시 false로 리셋
            // arrow function은 외부의 allow_super_property를 상속
            if (!self.allow_super_property and !self.allow_super_call) {
                try self.addErrorCode(span, "'super' is not allowed outside of a method", .super_outside_method);
            }
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .super_expression,
                .span = span,
                .data = .{ .none = 0 },
            });
        },
        .l_paren => {
            // 괄호 표현식 또는 arrow function 파라미터 리스트.
            // 괄호 안에서는 `in` 연산자가 항상 허용된다 (ECMAScript: [+In] 컨텍스트).
            // `in_decorator` 도 괄호 안에서는 해제 — `@(inst["foo"])` 같은 패턴에서
            // 안쪽 computed member access 가 다음 멤버 key 와 혼동될 일 없음.

            // TS 모드: `(a: Type, b?: Type) => body` — 타입 어노테이션이 있는 arrow function.
            // lookahead로 감지: `(` 뒤에 identifier + `:` 또는 `?` 패턴이면 speculative 파싱.
            if (try self.isTypedArrowFunction()) {
                if (try self.parseTypedArrowParams(span.start, false)) |arrow| return arrow;
            }

            try self.advance(); // skip (

            // 빈 괄호: () → arrow function의 빈 파라미터 리스트 (operand 없음).
            if (self.current() == .r_paren) {
                // Only the parameters of an arrow function can be empty.
                const end = self.currentSpan();
                try self.advance(); // skip )
                if (self.current() != .arrow and self.current() != .colon)
                    try self.addErrorCode(end, "Expression expected", .expression_expected);
                return try self.ast.addUnaryNode(
                    .parenthesized_expression,
                    .{ .start = span.start, .end = self.currentSpan().start },
                    .none,
                    0,
                );
            }

            // `(a, ...b) => {}` 형태의 rest 파라미터를 cover grammar으로 지원.
            // `...`는 일반 expression에서는 나올 수 없으므로 arrow 파라미터로만 해석된다.
            const paren_saved = self.enterAllowInContext(true);
            const saved_in_decorator = self.ctx.in_decorator;
            self.ctx.in_decorator = false;
            // D22: parenthesized expression 안은 새 expression 컨텍스트 — 바깥
            // ternary separator 무관 (oxc allow_return_type 복원). isTypedArrowFunction
            // 이 false 라 여기 도달했으므로 이 `(`는 arrow params 가 아님. 안의
            // `((b): T => b)` 같은 inner arrow 가 D22 commit gate 에 잘못 걸리지
            // 않도록 reset.
            const saved_paren_ternary = self.ends_before_colon;
            self.ends_before_colon = false;
            const expr = try parseExpressionOrRest(self);
            self.ends_before_colon = saved_paren_ternary;
            self.ctx.in_decorator = saved_in_decorator;
            self.restoreContext(paren_saved);

            // Flow TypeCast: (expr: Type) — 괄호 안에서 expression 뒤에 `: Type`이 오면
            if (self.is_flow and self.current() == .colon) {
                try self.advance(); // skip ':'
                // 타입을 파싱하여 스캐너 위치를 진행시킴 (AST 노드는 스트리핑됨)
                _ = try self.parseType();
                try self.expect(.r_paren);
                return try self.ast.addNode(.{
                    .tag = .flow_type_cast_expression,
                    .span = .{ .start = span.start, .end = self.currentSpan().start },
                    .data = .{ .unary = .{ .operand = expr, .flags = 0 } },
                });
            }

            try self.expect(.r_paren);
            return try self.ast.addNode(.{
                .tag = .parenthesized_expression,
                .span = .{ .start = span.start, .end = self.currentSpan().start },
                .data = .{ .unary = .{ .operand = expr, .flags = 0 } },
            });
        },
        .kw_class => return self.parseClassExpression(),
        // Decorator on class expression: @decorator class {}
        // ECMAScript: ClassExpression includes optional DecoratorList
        .at => {
            const scratch_top = self.saveScratch();
            while (self.current() == .at) {
                const dec = try self.parseDecorator();
                try self.scratch.append(self.allocator, dec);
            }
            const decorators = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            self.restoreScratch(scratch_top);
            if (self.current() != .kw_class) {
                try self.addErrorCode(self.currentSpan(), "Class expected after decorator", .class_after_decorator);
            }
            return self.parseClassWithDecorators(.class_expression, decorators);
        },
        .kw_function => return self.parseFunctionExpression(),
        .l_angle => {
            if (self.is_jsx) {
                return self.parseJSXElement();
            }
            // .ts: TS type assertion <T>expr → expr (타입 스트리핑)
            return try parseTSTypeAssertion(self);
        },
        .kw_import => {
            try self.advance(); // skip 'import'
            if (self.current() == .dot) {
                try self.advance(); // skip '.'
                const prop_span = self.currentSpan();
                const prop_name = try parseIdentifierName(self);
                _ = prop_name;

                // import.meta — module code에서만 허용
                // import.source(...), import.defer(...) — script에서도 허용 (dynamic import)
                const prop_text = self.ast.source[prop_span.start..prop_span.end];
                if (std.mem.eql(u8, prop_text, "meta")) {
                    if (self.is_unambiguous) self.has_module_syntax = true;
                    if (!self.is_module) {
                        try self.addErrorCode(.{ .start = span.start, .end = prop_span.end }, "'import.meta' is only allowed in module code", .import_meta_in_script);
                    }
                    return try self.ast.addNode(.{
                        .tag = .meta_property,
                        .span = .{ .start = span.start, .end = prop_span.end },
                        .data = .{ .none = 0 },
                    });
                }

                // import.source / import.defer — source phase imports (Stage 3)
                // 그 외 import.UNKNOWN은 SyntaxError (ECMAScript ImportCall 문법)
                const is_source = std.mem.eql(u8, prop_text, "source");
                const is_defer = std.mem.eql(u8, prop_text, "defer");
                if (!is_source and !is_defer) {
                    try self.addErrorCode(.{ .start = span.start, .end = prop_span.end }, "Expected 'import.meta', 'import.source', or 'import.defer'", .import_meta_expected);
                    return try self.ast.addNode(.{
                        .tag = .meta_property,
                        .span = .{ .start = span.start, .end = prop_span.end },
                        .data = .{ .none = 0 },
                    });
                }

                // import.source(...) / import.defer(...) — dynamic import 변형
                if (self.current() == .l_paren) {
                    const call = try self.parseImportCallArgs(span.start);
                    const records = self.scan_import_records.items;
                    if (is_defer and records.len > 0 and records[records.len - 1].call_node == call) records[records.len - 1].is_deferred = true;
                    return call;
                }

                // import.source/defer without () → 에러
                try self.addErrorCode(.{ .start = span.start, .end = prop_span.end }, "'import.source'/'import.defer' requires arguments", .import_source_requires_args);
                return try self.ast.addNode(.{
                    .tag = .meta_property,
                    .span = .{ .start = span.start, .end = prop_span.end },
                    .data = .{ .none = 0 },
                });
            }
            // dynamic import: import("module") or import("module", options)
            return self.parseImportCallArgs(span.start);
        },
        .no_substitution_template => {
            // 보간 없는 템플릿 리터럴: `text`
            // untagged template에서 잘못된 이스케이프는 SyntaxError (ECMAScript 13.2.8.1)
            if (self.scanner.token.has_invalid_escape) {
                try self.addErrorCode(span, "Invalid escape sequence in template literal", .template_invalid_escape);
            }
            try self.advance();
            // no-substitution template — text 는 span 에서 직접 읽으므로
            // 자식 리스트는 비어 있다. layout=.list 에 맞춰 빈 NodeList 저장.
            return try self.ast.addListNode(
                .template_literal,
                span,
                .{ .start = 0, .len = 0 },
            );
        },
        .template_head => {
            // 보간 있는 템플릿 리터럴: `text${expr}...`
            // untagged template에서 잘못된 이스케이프는 SyntaxError
            if (self.scanner.token.has_invalid_escape) {
                try self.addErrorCode(span, "Invalid escape sequence in template literal", .template_invalid_escape);
            }
            return parseTemplateLiteral(self, false);
        },
        // 렉서는 바로 앞 토큰만 보고 `/` 를 나눗셈으로 읽는다. 식이 시작될 자리에는
        // 나눌 값이 없으므로 언제나 정규식이다.
        .slash, .slash_eq => {
            self.scanner.rescanAsRegexp();
            return parsePrimaryExpression(self);
        },
        .regexp_literal => {
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .regexp_literal,
                .span = span,
                .data = .{ .string_ref = span },
            });
        },
        .l_bracket => {
            // 배열 리터럴 — 내부에서 `in` 연산자 항상 허용
            const arr_saved = self.enterAllowInContext(true);
            const arr = try parseArrayExpression(self);
            self.restoreContext(arr_saved);
            return arr;
        },
        .l_curly => {
            // 객체 리터럴 — 내부에서 `in` 연산자 항상 허용
            const obj_saved = self.enterAllowInContext(true);
            const obj = try object.parseObjectExpression(self);
            self.restoreContext(obj_saved);
            return obj;
        },
        .private_identifier => {
            // ECMAScript Ergonomic Brand Checks: `#field in obj`
            // private identifier가 `in` 연산자의 좌변으로 사용되는 경우.
            // 예: `#foo in obj` — obj에 private field #foo가 존재하는지 확인.
            // 멤버 표현식(this.#foo, obj.#foo)이 아닌 독립적인 #identifier를
            // primary expression으로 파싱하면, 이후 parseBinaryExpression에서
            // `in` 연산자와 자연스럽게 결합된다.
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .private_identifier,
                .span = span,
                .data = .{ .string_ref = span },
            });
        },
        .kw_async => {
            // async function expression 또는 async arrow
            const peek = try self.peekNext();
            if (peek.kind == .kw_function and !peek.has_newline_before) {
                // async function expression
                try self.advance(); // skip 'async'
                return self.parseFunctionExpressionWithFlags(ast_mod.FunctionFlags.is_async);
            }
            // async를 일반 식별자로 취급 (async arrow는 parseAssignmentExpression에서 처리)
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .identifier_reference,
                .span = span,
                .data = .{ .string_ref = span },
            });
        },
        else => {
            // escaped strict reserved → strict mode에서 에러, non-strict에서 identifier
            if (self.current() == .escaped_strict_reserved) {
                if (self.is_strict_mode) {
                    try self.addErrorCode(span, "Escaped reserved word cannot be used as identifier in strict mode", .escaped_reserved_word_strict);
                }
                _ = try self.checkYieldAwaitUse(span, "identifier");
                try self.advance();
                return try self.ast.addNode(.{
                    .tag = .identifier_reference,
                    .span = span,
                    .data = .{ .string_ref = span },
                });
            }
            // contextual keyword, strict mode reserved, TS keyword는
            // expression에서 식별자로 사용 가능 (reserved keyword만 불가)
            if (self.current().isKeyword() and
                (!self.current().isReservedKeyword() or self.current() == .kw_await or self.current() == .kw_yield))
            {
                if (self.is_strict_mode and self.current().isStrictModeReserved() and !self.in_enum_initializer) {
                    try self.addErrorCode(span, "Reserved word in strict mode cannot be used as identifier", .reserved_word_identifier_strict);
                } else {
                    _ = try self.checkYieldAwaitUse(span, "identifier");
                }
                try self.advance();
                return try self.ast.addNode(.{
                    .tag = .identifier_reference,
                    .span = span,
                    .data = .{ .string_ref = span },
                });
            }
            // 에러 복구: 알 수 없는 토큰 → 에러 노드 생성 후 건너뜀
            try self.addErrorCode(span, "Expression expected", .expression_expected);
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .invalid,
                .span = span,
                .data = .{ .none = 0 },
            });
        },
    }
}

/// 보간이 있는 템플릿 리터럴을 파싱한다: `head${expr}middle${expr}tail`
/// is_tagged가 true이면 tagged template이므로 잘못된 이스케이프를 허용한다.
fn parseTemplateLiteral(self: *Parser, is_tagged: bool) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    const scratch_top = self.saveScratch();

    // template_head: `text${
    try self.scratch.append(self.allocator, try self.ast.addNode(.{
        .tag = .template_element,
        .span = self.currentSpan(),
        .data = .{ .none = 0 },
    }));
    try self.advance(); // skip template_head

    while (true) {
        // expression inside ${} — `in` 연산자 항상 허용 (ECMAScript: TemplateMiddleList[+In])
        // D22: template substitution 도 새 expression 컨텍스트 — 바깥 ternary
        // separator 무관 (oxc allow_return_type 복원).
        const tmpl_saved = self.enterAllowInContext(true);
        const saved_tmpl_ternary = self.ends_before_colon;
        self.ends_before_colon = false;
        const expr = try parseExpression(self);
        self.ends_before_colon = saved_tmpl_ternary;
        self.restoreContext(tmpl_saved);
        try self.scratch.append(self.allocator, expr);

        // template_middle: }text${ 또는 template_tail: }text`
        if (self.current() == .template_middle) {
            // untagged template에서 잘못된 이스케이프는 SyntaxError
            if (!is_tagged and self.scanner.token.has_invalid_escape) {
                try self.addErrorCode(self.currentSpan(), "Invalid escape sequence in template literal", .template_invalid_escape);
            }
            try self.scratch.append(self.allocator, try self.ast.addNode(.{
                .tag = .template_element,
                .span = self.currentSpan(),
                .data = .{ .none = 0 },
            }));
            try self.advance();
        } else if (self.current() == .template_tail) {
            // untagged template에서 잘못된 이스케이프는 SyntaxError
            if (!is_tagged and self.scanner.token.has_invalid_escape) {
                try self.addErrorCode(self.currentSpan(), "Invalid escape sequence in template literal", .template_invalid_escape);
            }
            try self.scratch.append(self.allocator, try self.ast.addNode(.{
                .tag = .template_element,
                .span = self.currentSpan(),
                .data = .{ .none = 0 },
            }));
            try self.advance();
            break;
        } else {
            // 에러 복구: 닫히지 않은 템플릿
            try self.addErrorCode(self.currentSpan(), "Expected template continuation", .template_continuation_expected);
            break;
        }
    }

    const list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);

    return try self.ast.addNode(.{
        .tag = .template_literal,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .list = list },
    });
}

/// 숫자 리터럴. 옛 8진수 표기는 느슨한 모드에서만 되고(ECMAScript 12.8.3.1), 요즘 표기로 바꾼다.
fn parseNumericLiteral(self: *Parser) ParseError2!NodeIndex {
    var span = self.currentSpan();
    if (self.scanner.token.has_legacy_octal) {
        if (self.is_strict_mode) {
            try self.addErrorCode(span, "Octal literals are not allowed in strict mode", .octal_literal_strict);
        } else {
            const text = try legacy_octal.number(self.allocator, self.ast.source[span.start..span.end]);
            defer self.allocator.free(text);
            span = try self.ast.addString(text);
        }
    }
    try self.advance();
    return self.ast.addNode(.{ .tag = .numeric_literal, .span = span, .data = .{ .none = 0 } });
}

/// 문자열 리터럴. 옛 8진수 escape 도 같은 규칙이다 (ECMAScript 12.8.4.1).
fn parseStringLiteral(self: *Parser) ParseError2!NodeIndex {
    var span = self.currentSpan();
    if (self.scanner.token.has_legacy_octal) {
        if (self.is_strict_mode) {
            try self.addErrorCode(span, "Octal escape sequences are not allowed in strict mode", .octal_escape_strict);
        } else {
            const text = try legacy_octal.string(self.allocator, self.ast.source[span.start..span.end]);
            defer self.allocator.free(text);
            span = try self.ast.addString(text);
        }
    }
    try self.advance();
    return self.ast.addNode(.{ .tag = .string_literal, .span = span, .data = .{ .string_ref = span } });
}

/// 괄호 안의 식. 바깥 문맥(`for (… in …)` 의 `in` 금지, 삼항의 `:`)과 무관하다.
fn parseBracketedExpression(self: *Parser) ParseError2!NodeIndex {
    const saved = self.enterAllowInContext(true);
    defer self.restoreContext(saved);
    const outer = self.ends_before_colon;
    self.ends_before_colon = false;
    defer self.ends_before_colon = outer;
    return parseExpression(self);
}

fn parseArrayExpression(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    try self.advance(); // skip [

    // D22: array element 는 새 expression 컨텍스트 — 바깥 ternary separator `:`
    // 무관 (oxc allow_return_type 복원). `cond ? [(b): T => b] : 0` 의 element
    // arrow 가 D22 commit gate 에 잘못 걸리지 않도록 reset (call-args/paren 과 동일).
    const saved_in_ternary = self.ends_before_colon;
    self.ends_before_colon = false;
    defer self.ends_before_colon = saved_in_ternary;

    var elements: std.ArrayList(NodeIndex) = .empty;
    defer elements.deinit(self.allocator);

    while (self.current() != .r_bracket and self.current() != .eof) {
        if (self.current() == .comma) {
            // elision (빈 슬롯)
            const hole_span = self.currentSpan();
            try elements.append(self.allocator, try self.ast.addNode(.{
                .tag = .elision,
                .span = hole_span,
                .data = .{ .none = 0 },
            }));
            try self.advance();
            continue;
        }
        const elem = try parseSpreadOrAssignment(self);
        try elements.append(self.allocator, elem);
        if (!try self.eat(.comma)) break;
        // spread 뒤에 trailing comma가 있고 바로 ]가 오면 플래그를 설정.
        // 이 정보는 coverArrayExpressionToTarget에서 rest trailing comma 에러에 사용된다.
        if (!elem.isNone() and self.ast.getNode(elem).tag == .spread_element and self.current() == .r_bracket) {
            self.ast.nodes.items[@backingInt(elem)].data.unary.flags = Parser.spread_trailing_comma;
        }
    }

    const end = self.currentSpan().end;
    try self.expect(.r_bracket);

    const list = try self.ast.addNodeList(elements.items);
    return try self.ast.addNode(.{
        .tag = .array_expression,
        .span = .{ .start = start, .end = end },
        .data = .{ .list = list },
    });
}

const object = @import("object.zig");

pub fn parseIdentifierName(self: *Parser) ParseError2!NodeIndex {
    const span = self.currentSpan();
    if (self.current() == .identifier or self.current() == .escaped_keyword or
        self.current() == .escaped_strict_reserved or self.current().isKeyword())
    {
        // IdentifierName: 예약어도 property name으로 사용 가능 (escaped 포함)
        try self.advance();
        return try self.ast.addNode(.{
            .tag = .identifier_reference,
            .span = span,
            .data = .{ .string_ref = span },
        });
    }
    if (self.current() == .private_identifier) {
        try self.advance();
        return try self.ast.addNode(.{
            .tag = .private_identifier,
            .span = span,
            .data = .{ .string_ref = span },
        });
    }
    try self.addErrorCode(span, "Identifier expected", .identifier_expected);
    try self.advance();
    return try self.ast.addNode(.{ .tag = .invalid, .span = span, .data = .{ .none = 0 } });
}

/// ModuleExportName을 파싱한다.
/// ECMAScript: ModuleExportName = IdentifierName | StringLiteral
/// export { "☿" }, import { "☿" as x } 등에서 사용.
/// StringLiteral의 경우 IsStringWellFormedUnicode 검사를 수행한다 (lone surrogate 금지).
pub fn parseModuleExportName(self: *Parser) ParseError2!NodeIndex {
    if (self.current() == .string_literal) {
        const span = self.currentSpan();
        // lone surrogate 검사: \uD800-\uDFFF가 쌍을 이루지 않으면 에러
        const str_content = self.ast.source[span.start + 1 .. if (span.end > 0) span.end - 1 else span.end];
        if (containsLoneSurrogate(str_content)) {
            try self.addErrorCode(span, "String literal contains lone surrogate", .string_lone_surrogate);
        }
        try self.advance();
        return try self.ast.addNode(.{
            .tag = .string_literal,
            .span = span,
            .data = .{ .string_ref = span },
        });
    }
    return parseIdentifierName(self);
}

/// 문자열에 lone surrogate escape (\uD800-\uDFFF)가 있는지 검사한다.
/// \uHHHH 형태의 escape만 체크 (raw UTF-8은 이미 인코딩됨).
fn containsLoneSurrogate(s: []const u8) bool {
    var i: usize = 0;
    while (i + 5 < s.len) : (i += 1) {
        if (s[i] == '\\' and s[i + 1] == 'u' and s[i + 2] != '{') {
            // \uHHHH — 4자리 hex 파싱
            if (i + 5 < s.len) {
                const codepoint = parseHex4(s[i + 2 .. i + 6]) orelse continue;
                if (codepoint >= 0xD800 and codepoint <= 0xDBFF) {
                    // high surrogate — 뒤에 \uDC00-\uDFFF가 있으면 쌍
                    if (i + 11 < s.len and s[i + 6] == '\\' and s[i + 7] == 'u') {
                        const low = parseHex4(s[i + 8 .. i + 12]) orelse {
                            return true; // invalid low → lone
                        };
                        if (low >= 0xDC00 and low <= 0xDFFF) {
                            i += 11; // skip surrogate pair
                            continue;
                        }
                    }
                    return true; // lone high surrogate
                } else if (codepoint >= 0xDC00 and codepoint <= 0xDFFF) {
                    return true; // lone low surrogate
                }
            }
        }
    }
    // 위 loop 가 `i+5 < s.len`(i ≤ s.len-6)로 완전한 `\uHHHH`(6 byte)가 시작 가능한 모든 위치를
    // 빠짐없이 검사한다 — 6 byte 가 안 남는 끝부분엔 escape 가 시작될 수 없으므로 추가 검사 불필요.
    // (과거 "마지막 몇 바이트" 보조 loop 는 inner 가드 `i+5<s.len` 가 i≥s.len-5 에서 절대 참이 될
    //  수 없어 dead code 였다 — 제거. #4365)
    return false;
}

/// 4자리 hex 문자열을 u16으로 파싱한다.
fn parseHex4(s: []const u8) ?u16 {
    if (s.len < 4) return null;
    var result: u16 = 0;
    for (s[0..4]) |c| {
        const digit: u16 = if (c >= '0' and c <= '9')
            c - '0'
        else if (c >= 'a' and c <= 'f')
            c - 'a' + 10
        else if (c >= 'A' and c <= 'F')
            c - 'A' + 10
        else
            return null;
        result = result * 16 + digit;
    }
    return result;
}

/// 객체 프로퍼티 키를 파싱한다.
/// 허용: identifier, string literal, numeric literal, computed [expr].
/// spread (...expr) 또는 assignment expression을 파싱. ...가 있으면 spread_element로 감싼다.
/// 인자 리스트를 파싱한다: (arg1, arg2, ...) → NodeList
/// 여는 괄호 `(`는 이미 소비된 상태에서 호출.
/// 닫는 괄호 `)`까지 소비한다.
fn parseArgumentList(self: *Parser) ParseError2!NodeList {
    // D22: call/new argument 는 새 expression 컨텍스트 — 바깥 ternary 의 separator
    // `:` 영향을 받지 않는다 (oxc allow_return_type_in_arrow_function 복원).
    // `cond ? f((b): T => b) : 0` 에서 인자 arrow 의 `: T` 는 return type 이고
    // body 다음은 `)` 이므로, ends_before_colon 를 reset 하지 않으면 D22
    // commit gate 가 잘못 rollback 한다.
    const saved_in_ternary = self.ends_before_colon;
    self.ends_before_colon = false;
    defer self.ends_before_colon = saved_in_ternary;

    const scratch_top = self.saveScratch();
    while (self.current() != .r_paren and self.current() != .eof) {
        const arg = try parseSpreadOrAssignment(self);
        try self.scratch.append(self.allocator, arg);
        if (!try self.eat(.comma)) break;
    }
    try self.expect(.r_paren);
    const list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);
    return list;
}

/// 함수 인자 하나를 파싱한다. `in` 연산자 허용 (ECMAScript: Arguments[+In]).
fn parseSpreadOrAssignment(self: *Parser) ParseError2!NodeIndex {
    const arg_saved = self.enterAllowInContext(true);
    defer self.restoreContext(arg_saved);
    if (self.current() == .dot3) {
        const start = self.currentSpan().start;
        try self.advance(); // skip ...
        const arg = try parseAssignmentExpression(self);
        return try self.ast.addNode(.{
            .tag = .spread_element,
            .span = .{ .start = start, .end = self.currentSpan().start },
            .data = .{ .unary = .{ .operand = arg, .flags = 0 } },
        });
    }
    return parseAssignmentExpression(self);
}

pub fn parsePropertyKey(self: *Parser) ParseError2!NodeIndex {
    const span = self.currentSpan();
    switch (self.current()) {
        .identifier, .escaped_keyword, .escaped_strict_reserved => {
            // property key: 예약어도 사용 가능 (obj.let, class { yield() {} })
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .identifier_reference,
                .span = span,
                .data = .{ .string_ref = span },
            });
        },
        .private_identifier => {
            // #private 필드/메서드
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .private_identifier,
                .span = span,
                .data = .{ .string_ref = span },
            });
        },
        .string_literal => return parseStringLiteral(self),
        .decimal, .float, .hex, .octal, .binary, .positive_exponential, .negative_exponential => return parseNumericLiteral(self),
        .decimal_bigint, .binary_bigint, .octal_bigint, .hex_bigint => {
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .bigint_literal,
                .span = span,
                .data = .{ .none = 0 },
            });
        },
        .l_bracket => {
            // computed property: [expr] — `in` 연산자 허용 (ECMAScript: ComputedPropertyName[+In])
            try self.advance();
            const cpk_saved = self.enterAllowInContext(true);
            const expr = try parseAssignmentExpression(self);
            self.restoreContext(cpk_saved);
            try self.expect(.r_bracket);
            return try self.ast.addNode(.{
                .tag = .computed_property_key,
                .span = .{ .start = span.start, .end = self.currentSpan().start },
                .data = .{ .unary = .{ .operand = expr, .flags = 0 } },
            });
        },
        else => {
            // 다른 키워드도 프로퍼티 키로 허용 (class, return 등)
            if (self.current().isKeyword()) {
                try self.advance();
                return try self.ast.addNode(.{
                    .tag = .identifier_reference,
                    .span = span,
                    .data = .{ .string_ref = span },
                });
            }
            try self.addErrorCode(span, "Property key expected", .property_key_expected);
            try self.advance();
            return try self.ast.addNode(.{ .tag = .invalid, .span = span, .data = .{ .none = 0 } });
        },
    }
}

/// TS type assertion: <T>expr → expr (타입 스트리핑)
/// .ts 파일에서만 호출 (TSX에서는 JSX가 우선)
/// oxc parse_ts_type_assertion 대응
///
/// esbuild 호환: <{}>() => {} 및 <[]>(y, z) => {} 같은 패턴에서
/// <Type>이 type assertion이고 뒤따르는 () => {} 가 arrow function인 경우,
/// type assertion은 스트리핑되므로 arrow function만 반환한다.
/// esbuild는 parsePrefix를 호출해서 arrow를 직접 감지하지만, ZNTC는
/// arrow 감지가 parseAssignmentExpression 레벨에서 일어나므로
/// 여기서 직접 감지해야 한다.
fn parseTSTypeAssertion(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    try self.advance(); // skip <
    _ = try self.parseType();
    try self.expectClosingAngleBracket();

    // esbuild 호환: <Type> 뒤에 arrow function이 오는 경우 감지.
    // <{}>() => {}, <[]>(y, z) => {} 등 — type assertion + arrow function.
    // type assertion은 변환 시 스트리핑되므로 arrow function만 반환.
    if (self.current() == .l_paren) {
        const saved = self.saveState();
        const err_count = self.errors.items.len;

        // typed arrow 먼저 시도: <Type>(a: T): R => body
        if (try self.isTypedArrowFunction()) {
            if (try self.parseTypedArrowParams(self.currentSpan().start, false)) |arrow| return arrow;
            self.restoreState(saved);
            self.rollbackErrors(err_count);
        }

        // 빈 파라미터 arrow: <Type>() => body
        if (self.current() == .l_paren and try self.peekNextKind() == .r_paren) {
            try self.advance(); // skip (
            try self.advance(); // skip )
            if (self.current() == .arrow and !self.scanner.token.has_newline_before) {
                try self.advance(); // skip =>
                const body = try parseArrowBody(self, false, .none);
                const ae = try self.ast.addExtras(&.{ @backingInt(NodeIndex.none), @backingInt(body), 0 });
                return try self.ast.addNode(.{
                    .tag = .arrow_function_expression,
                    .span = .{ .start = start, .end = self.currentSpan().start },
                    .data = .{ .extra = ae },
                });
            }
            self.restoreState(saved);
            self.rollbackErrors(err_count);
        }

        // 파라미터가 있는 arrow: <Type>(x, y) => body
        // 괄호 표현식을 파싱하고 => 가 따르면 arrow로 변환
        {
            const paren_expr = try parseUnaryExpression(self);
            if (self.current() == .arrow and !self.scanner.token.has_newline_before and
                self.isValidArrowParamForm(paren_expr))
            {
                const normalized_params = try self.coverExpressionToArrowParams(paren_expr);
                try self.advance(); // skip =>
                const body = try parseArrowBody(self, false, normalized_params);
                const ae = try self.ast.addExtras(&.{ @backingInt(normalized_params), @backingInt(body), 0 });
                return try self.ast.addNode(.{
                    .tag = .arrow_function_expression,
                    .span = .{ .start = start, .end = self.currentSpan().start },
                    .data = .{ .extra = ae },
                });
            }
            // arrow가 아니면 일반 type assertion
            return try self.ast.addNode(.{
                .tag = .ts_type_assertion,
                .span = .{ .start = start, .end = self.currentSpan().start },
                .data = .{ .unary = .{ .operand = paren_expr, .flags = 0 } },
            });
        }
    }

    // 괄호가 아닌 경우: 기존 동작 — <T>expr
    const expr = try parseUnaryExpression(self);
    return try self.ast.addNode(.{
        .tag = .ts_type_assertion,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .unary = .{ .operand = expr, .flags = 0 } },
    });
}
