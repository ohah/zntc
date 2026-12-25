//! JSX 파싱
//!
//! JSX element, fragment, attribute를 파싱하는 함수들.
//! oxc의 jsx/mod.rs에 대응.
//!
//! 참고: references/oxc/crates/oxc_parser/src/jsx/mod.rs

const std = @import("std");
const ast_mod = @import("ast.zig");
const Node = ast_mod.Node;
const Tag = Node.Tag;
const NodeIndex = ast_mod.NodeIndex;
const Parser = @import("parser.zig").Parser;
const ParseError2 = @import("parser.zig").ParseError2;
const Kind = @import("../lexer/token.zig").Kind;
const Span = @import("../lexer/token.zig").Span;
const expression = @import("expression.zig");

/// JSX children 루프: <tag>...</tag> 또는 <>...</> 내부의 자식 노드들을 파싱.
/// element와 fragment에서 공유.
fn parseJSXChildren(self: *Parser) ParseError2!ast_mod.NodeList {
    const children_top = self.saveScratch();
    while (self.current() != .eof) {
        const loop_guard_pos = self.scanner.token.span.start;
        if (self.current() == .l_angle) {
            if (try self.peekNextKindJSX() == .slash) break;
            const child = try parseJSXElementAsChild(self);
            try self.scratch.append(self.allocator, child);
        } else if (self.current() == .l_curly) {
            const expr_start = self.currentSpan().start;
            try self.advance(); // skip {
            // 빈 expression container: {} — children에서 유효
            if (self.current() == .r_curly) {
                const container = try self.ast.addNode(.{
                    .tag = .jsx_expression_container,
                    .span = .{ .start = expr_start, .end = self.currentSpan().end },
                    .data = .{ .unary = .{ .operand = .none, .flags = 0 } },
                });
                try self.scratch.append(self.allocator, container);
                try self.scanner.nextJSXChild();
                continue;
            }
            // JSX spread child: {...expr} — React 16+ spread children syntax
            if (self.current() == .dot3) {
                try self.advance(); // skip ...
                const spread_expr = try self.parseAssignmentExpression();
                if (self.current() != .r_curly) {
                    try self.errors.append(self.allocator, .{
                        .span = self.currentSpan(),
                        .message = Kind.r_curly.symbol(),
                        .found = self.current().symbol(),
                    });
                }
                const spread_child = try self.ast.addNode(.{
                    .tag = .jsx_spread_child,
                    .span = .{ .start = expr_start, .end = self.currentSpan().end },
                    .data = .{ .unary = .{ .operand = spread_expr, .flags = 0 } },
                });
                try self.scratch.append(self.allocator, spread_child);
                try self.scanner.nextJSXChild();
                continue;
            }
            const expr = try self.parseExpression();
            // expect(.r_curly) 대신 수동 체크: JSX children에서는 nextJSXChild()로 스캔해야 함
            if (self.current() != .r_curly) {
                try self.errors.append(self.allocator, .{
                    .span = self.currentSpan(),
                    .message = Kind.r_curly.symbol(),
                    .found = self.current().symbol(),
                });
            }
            const container = try self.ast.addNode(.{
                .tag = .jsx_expression_container,
                .span = .{ .start = expr_start, .end = self.currentSpan().start },
                .data = .{ .unary = .{ .operand = expr, .flags = 0 } },
            });
            try self.scratch.append(self.allocator, container);
            try self.scanner.nextJSXChild();
        } else if (self.current() == .jsx_text) {
            const text_span = self.currentSpan();
            try self.scratch.append(self.allocator, try self.ast.addNode(.{
                .tag = .jsx_text,
                .span = text_span,
                .data = .{ .string_ref = text_span },
            }));
            try self.scanner.nextJSXChild();
        } else {
            break;
        }

        if (try self.ensureLoopProgress(loop_guard_pos)) break;
    }
    const children = try self.ast.addNodeList(self.scratch.items[children_top..]);
    self.restoreScratch(children_top);
    return children;
}

/// children 내부에서 호출되는 JSX element.
/// closing tag 뒤에 nextJSXChild()로 JSX children 모드를 복원한다.
fn parseJSXElementAsChild(self: *Parser) ParseError2!NodeIndex {
    return parseJSXElementImpl(self, .child);
}

/// <Tag ...>children</Tag> 또는 <Tag ... /> 또는 <>...</>
pub fn parseJSXElement(self: *Parser) ParseError2!NodeIndex {
    return parseJSXElementImpl(self, .expression);
}

/// JSX element 가 놓인 자리. 닫는 태그 다음을 어떻게 읽을지 정한다.
const Place = enum { expression, child, attribute };

/// JSX element/fragment closing tag 이후 스캐너 모드 복원.
inline fn advanceAfterJSXClose(self: *Parser, place: Place) !void {
    switch (place) {
        .expression => try self.scanner.next(),
        .child => try self.scanner.nextJSXChild(),
        .attribute => try self.scanner.nextInsideJSXElement(),
    }
}

/// 깊이 가드 초크포인트 ⑤ (#4519). JSX element 도 식이다 — `<a><a>…</a></a>` 의 중첩은
/// children → parseJSXElementAsChild → 여기로 되돌아오는 사이클이라 expression.zig 의 4개
/// 초크포인트(assignment/binary/unary/newCallee)를 하나도 지나지 않는다. 같은 카운터
/// (`expr_depth`) 로 여기서도 세지 않으면 깊은 JSX 트리가 그대로 SIGSEGV.
fn parseJSXElementImpl(self: *Parser, place: Place) ParseError2!NodeIndex {
    if (self.expr_depth >= expression.max_expr_depth) return expression.exprDepthOverflow(self);
    self.expr_depth += 1;
    defer self.expr_depth -= 1;

    self.ast.has_jsx = true;
    const start = self.currentSpan().start;
    try self.scanner.nextInsideJSXElement(); // '<' 이후 JSX 모드

    // Fragment: <>
    if (self.current() == .r_angle) {
        try self.scanner.nextJSXChild(); // '>' 이후 children 모드
        return parseJSXFragment(self, start, place);
    }

    // Opening tag: <TagName
    const tag_name = try parseJSXTagName(self);

    // TS JSX type arguments: <Foo<T> ... /> or <Foo<<T>(x:T)=>T> ... />
    // 태그 이름 뒤에 '<'가 오면 type arguments로 파싱하여 스트리핑.
    // type args 파싱은 일반 scanner 모드를 쓰므로, 끝난 후 JSX 모드로 재스캔.
    if (self.source_mode == .ts and self.current() == .l_angle) {
        _ = try self.parseTypeArguments();
        // type args 닫는 > 이후 토큰은 parseTypeArguments() 내부의 일반 스캐너가 이미
        // 하나 읽어둔 상태다. 여기서 nextInsideJSXElement()를 바로 호출하면 첫 JSX
        // 속성 이름을 건너뛴다. 현재 토큰 시작점으로 되돌려 JSX 스캐너로 같은 토큰을
        // 다시 읽어야 `data-value` 같은 JSX 전용 식별자까지 보존된다.
        self.scanner.current = self.currentSpan().start;
        try self.scanner.nextInsideJSXElement();
    }

    // Attributes
    const scratch_top = self.saveScratch();
    // `{...p} key={k}` 패턴에서 parseJSXAttribute 가 Ast.has_jsx_key_after_spread 를 세팅.
    // (jsx_lowering 의 `_createElement` fallback → bundler 의 react import 주입 신호).
    var saw_spread = false;
    while (self.current() != .r_angle and self.current() != .slash and self.current() != .eof) {
        const loop_guard_pos = self.scanner.token.span.start;
        const attr = try parseJSXAttribute(self, &saw_spread);
        try self.scratch.append(self.allocator, attr);
        if (try self.ensureLoopProgress(loop_guard_pos)) break;
    }
    const attrs = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);

    // Self-closing: />
    if (self.current() == .slash) {
        try self.scanner.nextInsideJSXElement(); // skip /
        try advanceAfterJSXClose(self, place);

        // 항상 5 fields: [tag, attrs_start, attrs_len, children_start, children_len]
        // self-closing은 children_len=0으로 통일하여 transformer에서 heuristic 불필요
        const extra_start = try self.ast.addExtra(@backingInt(tag_name));
        _ = try self.ast.addExtra(attrs.start);
        _ = try self.ast.addExtra(attrs.len);
        _ = try self.ast.addExtra(0); // children_start (unused)
        _ = try self.ast.addExtra(0); // children_len = 0

        return try self.ast.addNode(.{
            .tag = .jsx_element,
            .span = .{ .start = start, .end = self.currentSpan().start },
            .data = .{ .extra = extra_start },
        });
    }

    // > children </tag>
    try self.scanner.nextJSXChild(); // '>' 이후 children 모드

    const children = try parseJSXChildren(self);

    // Closing tag: </TagName> or </a.b.c>
    try self.scanner.nextInsideJSXElement(); // skip <
    try self.scanner.nextInsideJSXElement(); // skip /
    // skip tag name — member expression (a.b.c) 포함
    if (isAtJSXName(self)) {
        try self.scanner.nextInsideJSXElement();
        // `svg:path`, `a.b.c`
        while (self.current() == .colon or self.current() == .dot) {
            try self.scanner.nextInsideJSXElement();
            if (isAtJSXName(self)) try self.scanner.nextInsideJSXElement();
        }
    }
    try advanceAfterJSXClose(self, place);

    const extra_start = try self.ast.addExtra(@backingInt(tag_name));
    _ = try self.ast.addExtra(attrs.start);
    _ = try self.ast.addExtra(attrs.len);
    _ = try self.ast.addExtra(children.start);
    _ = try self.ast.addExtra(children.len);

    return try self.ast.addNode(.{
        .tag = .jsx_element,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .extra = extra_start },
    });
}

fn parseJSXFragment(self: *Parser, start: u32, place: Place) ParseError2!NodeIndex {
    const children = try parseJSXChildren(self);

    // </>
    try self.scanner.nextInsideJSXElement(); // <
    try self.scanner.nextInsideJSXElement(); // /
    try advanceAfterJSXClose(self, place);

    return try self.ast.addNode(.{
        .tag = .jsx_fragment,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .list = children },
    });
}

/// JSX 이름: identifier, jsx_identifier, 키워드 모두 허용 (JS 예약어 제한 없음).
fn isAtJSXName(self: *const Parser) bool {
    return self.current() == .jsx_identifier or self.current() == .identifier or self.current().isKeyword();
}

/// `svg:path`, `xlink:href` 의 콜론부터 뒤쪽 이름까지 읽는다. 콜론이 없으면 null.
/// 이름 전체의 글자를 가리키는 span 을 돌려준다. 콜론 둘레의 공백은 이름에 들어가지 않는다.
fn parseJSXNameAfterColon(self: *Parser, namespace: Span) ParseError2!?struct { local: Span, joined: Span } {
    if (self.current() != .colon) return null;
    try self.scanner.nextInsideJSXElement(); // skip ':'
    const local = self.currentSpan();
    if (!isAtJSXName(self)) {
        try self.addErrorCode(local, "Identifier expected", .identifier_expected);
        return null;
    }
    try self.scanner.nextInsideJSXElement();
    if (local.start == namespace.end + 1) return .{ .local = local, .joined = .{ .start = namespace.start, .end = local.end } };
    const text = try std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ self.ast.getText(namespace), self.ast.getText(local) });
    defer self.allocator.free(text);
    return .{ .local = local, .joined = try self.ast.addString(text) };
}

fn parseJSXTagName(self: *Parser) ParseError2!NodeIndex {
    const span = self.currentSpan();
    // 예: <div>, <const>, <in>, <return>, <svg:path>
    if (isAtJSXName(self)) {
        try self.scanner.nextInsideJSXElement();
        var result = try self.ast.addNode(.{
            .tag = .jsx_identifier,
            .span = span,
            .data = .{ .string_ref = span },
        });
        if (try parseJSXNameAfterColon(self, span)) |name| {
            const local = try self.ast.addNode(.{
                .tag = .jsx_identifier,
                .span = name.local,
                .data = .{ .string_ref = name.local },
            });
            return self.ast.addNode(.{
                .tag = .jsx_namespaced_name,
                .span = name.joined,
                .data = .{ .binary = .{ .left = result, .right = local, .flags = 0 } },
            });
        }
        // JSX member expression: <Foo.Bar.Baz>
        while (self.current() == .dot) {
            try self.scanner.nextInsideJSXElement(); // skip '.'
            const member_span = self.currentSpan();
            if (isAtJSXName(self)) {
                try self.scanner.nextInsideJSXElement();
                const member = try self.ast.addNode(.{
                    .tag = .jsx_identifier,
                    .span = member_span,
                    .data = .{ .string_ref = member_span },
                });
                result = try self.ast.addNode(.{
                    .tag = .jsx_member_expression,
                    .span = .{ .start = span.start, .end = member_span.end },
                    .data = .{ .binary = .{ .left = result, .right = member, .flags = 0 } },
                });
            } else {
                try self.addErrorCode(member_span, "Identifier expected", .identifier_expected);
                break;
            }
        }
        return result;
    }
    try self.addErrorCode(span, "JSX tag name expected", .jsx_tag_expected);
    return NodeIndex.none;
}

fn parseJSXAttribute(self: *Parser, saw_spread: *bool) ParseError2!NodeIndex {
    const start = self.currentSpan().start;

    // spread attribute: {...expr}
    if (self.current() == .l_curly) {
        try self.advance();
        if (self.current() == .dot3) {
            try self.advance();
            const expr = try self.parseAssignmentExpression();
            // 다음 속성 이름에는 하이픈이 올 수 있으므로 JSX 모드로 스캔해야 함
            if (self.current() != .r_curly) {
                try self.errors.append(self.allocator, .{
                    .span = self.currentSpan(),
                    .message = Kind.r_curly.symbol(),
                    .found = self.current().symbol(),
                });
            }
            try self.scanner.nextInsideJSXElement();
            saw_spread.* = true;
            return try self.ast.addNode(.{
                .tag = .jsx_spread_attribute,
                .span = .{ .start = start, .end = self.currentSpan().start },
                .data = .{ .unary = .{ .operand = expr, .flags = 0 } },
            });
        }
        try self.addErrorCode(self.currentSpan(), "Spread expected", .jsx_spread_expected);
        return NodeIndex.none;
    }

    // name="value" or name={expr}
    var name_span = self.currentSpan();
    if (!isAtJSXName(self)) try self.addErrorCode(name_span, "Identifier expected", .identifier_expected);
    try self.scanner.nextInsideJSXElement(); // skip attribute name
    if (try parseJSXNameAfterColon(self, name_span)) |name| name_span = name.joined;

    if (saw_spread.* and std.mem.eql(u8, self.ast.getText(name_span), "key")) {
        self.ast.has_jsx_key_after_spread = true;
    }

    const name = try self.ast.addNode(.{
        .tag = .jsx_identifier,
        .span = name_span,
        .data = .{ .string_ref = name_span },
    });

    var value = NodeIndex.none;
    var flags: u16 = 0;
    if (self.current() == .eq) {
        try self.scanner.nextInsideJSXElement(); // skip =
        if (self.current() == .string_literal) {
            const val_span = self.currentSpan();
            try self.scanner.nextInsideJSXElement();
            value = try self.ast.addNode(.{
                .tag = .string_literal,
                .span = val_span,
                .data = .{ .string_ref = val_span },
            });
            flags = ast_mod.JsxAttributeFlags.quoted;
        } else if (self.current() == .l_angle) {
            value = try parseJSXElementImpl(self, .attribute);
        } else if (self.current() == .l_curly) {
            try self.advance();
            value = try self.parseAssignmentExpression();
            // 다음 속성 이름에는 하이픈이 올 수 있으므로 JSX 모드로 스캔해야 함
            if (self.current() != .r_curly) {
                try self.errors.append(self.allocator, .{
                    .span = self.currentSpan(),
                    .message = Kind.r_curly.symbol(),
                    .found = self.current().symbol(),
                });
            }
            try self.scanner.nextInsideJSXElement();
        }
    }

    return try self.ast.addNode(.{
        .tag = .jsx_attribute,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .binary = .{ .left = name, .right = value, .flags = flags } },
    });
}
