//! Flow `match`. 파서가 읽으면서 바로 평범한 JavaScript 로 바꾼다.
//!
//! - 식은 조건식이 된다. 갈래가 변수를 만들면 바로 실행하는 화살표 함수가 된다.
//! - 문장은 라벨 붙은 블록이 되고, 갈래 끝에서 `break 라벨` 로 빠져나온다.
//!
//! 뒤 단계는 match 를 몰라도 되고, 갈래 안의 return·break·this·await 도 원래 뜻 그대로다.

const std = @import("std");
const ast_mod = @import("ast.zig");
const ast_walk = @import("ast_walk.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Kind = @import("../lexer/token.zig").Kind;
const Span = @import("../lexer/token.zig").Span;
const Parser = @import("parser.zig").Parser;
const ParseError2 = @import("parser.zig").ParseError2;
const VariableDeclarationKind = ast_mod.VariableDeclarationKind;

/// 견줄 값에서 한 칸 들어가는 길: `.name` 이나 `["key"]`, `[0]`.
const Step = struct { key: NodeIndex, is_name: bool };
const Place = []const Step;

const Condition = union(enum) {
    equals: struct { at: Place, value: NodeIndex },
    is_nan: Place,
    is_array: struct { at: Place, length: usize, exact: bool },
    is_object: Place,
    is_instance: struct { at: Place, constructor: NodeIndex },
    has_property: struct { at: Place, key: Step },
    any: []const []const Condition,
};

const Binding = struct {
    kind: VariableDeclarationKind,
    name: NodeIndex,
    at: Place,
    /// `...const rest` 가 빼고 담는 것: 배열이면 앞의 개수, 객체면 이미 쓴 키.
    rest: union(enum) { none, after: usize, except: []const Step } = .none,
};

const Pattern = struct {
    conditions: std.ArrayList(Condition) = .empty,
    bindings: std.ArrayList(Binding) = .empty,
};

const Case = struct { pattern: Pattern, guard: NodeIndex, body: NodeIndex };

/// 견줄 값. 여러 번 읽어도 되는 식은 그대로 쓰고, 아니면 변수에 담아 쓴다.
const Subject = union(enum) { argument: NodeIndex, name: Span };

/// 현재 위치의 `match` 가 문법인지, 그냥 `match` 라는 이름인지. `match (x) {` 가 한 줄에 있어야 한다.
pub fn isStart(self: *Parser) ParseError2!bool {
    const saved = self.saveState();
    defer self.restoreState(saved);
    try self.scanner.next(); // skip 'match'
    if (self.current() != .l_paren or self.scanner.token.has_newline_before) return false;
    var depth: u32 = 1;
    while (depth > 0) {
        try self.scanner.next();
        switch (self.current()) {
            .eof => return false,
            .l_paren => depth += 1,
            .r_paren => depth -= 1,
            else => {},
        }
    }
    try self.scanner.next();
    return self.current() == .l_curly and !self.scanner.token.has_newline_before;
}

/// `match (x) { 1 => "a", _ => "b" }`
pub fn parseExpression(self: *Parser) ParseError2!NodeIndex {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var match: Match = .{ .parser = self, .arena = arena.allocator(), .span = self.currentSpan() };
    const argument = try match.readHead();
    const cases = try match.readCases(.expression);
    return match.buildExpression(argument, cases);
}

/// `match (x) { 1 => { … } _ => { … } }`
pub fn parseStatement(self: *Parser) ParseError2!NodeIndex {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var match: Match = .{ .parser = self, .arena = arena.allocator(), .span = self.currentSpan() };
    const argument = try match.readHead();
    const cases = try match.readCases(.statement);
    return match.buildStatement(argument, cases);
}

/// 만든 코드가 쓰는 전역 `Array`·`Number` 와 같은 이름을 파일이 직접 만들었으면, 그 이름에
/// 가려지지 않는 표기로 바꾼다. 선언은 match 뒤에도 올 수 있어 파일을 다 읽은 다음에 부른다.
pub fn protectGlobals(self: *Parser) ParseError2!void {
    if (!self.flow_match_uses_globals) return;
    inline for (.{ .{ "Array", "[]" }, .{ "Number", "0" } }) |global| {
        if (declares(self, global[0])) for (0..self.ast.nodes.items.len) |i| {
            const node = self.ast.nodes.items[i];
            if (node.tag != .identifier_reference or node.span.start & ast_mod.Ast.STRING_TABLE_BIT == 0) continue;
            if (!std.mem.eql(u8, self.ast.getText(node.span), global[0])) continue;
            const literal: Node = if (global[1].len == 2)
                .{ .tag = .array_expression, .span = node.span, .data = .{ .list = try self.ast.addNodeList(&.{}) } }
            else
                .{ .tag = .numeric_literal, .span = try self.ast.addString(global[1]), .data = .{ .none = 0 } };
            const name = try self.ast.addString("constructor");
            const object = try self.ast.addNode(literal);
            const property = try self.ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
            const extra = try self.ast.addExtras(&.{ @backingInt(object), @backingInt(property), 0 });
            self.ast.nodes.items[i] = .{ .tag = .static_member_expression, .span = node.span, .data = .{ .extra = extra } };
        };
    }
}

fn declares(self: *const Parser, name: []const u8) bool {
    for (self.ast.nodes.items) |node| {
        const declared = switch (node.tag) {
            .binding_identifier => self.ast.identifierNameText(node),
            .import_default_specifier, .import_namespace_specifier => self.ast.getText(node.span),
            .import_specifier => self.ast.identifierNameText(self.ast.getNode(if (node.data.binary.right.isNone()) node.data.binary.left else node.data.binary.right)),
            else => continue,
        };
        if (std.mem.eql(u8, declared, name)) return true;
    }
    return false;
}

const Match = struct {
    parser: *Parser,
    arena: std.mem.Allocator,
    span: Span,

    // ---------------------------------------------------------------- 읽기

    fn readHead(m: *Match) ParseError2!NodeIndex {
        const p = m.parser;
        try p.advance(); // skip 'match'
        try p.expect(.l_paren);
        const start = p.currentSpan().start;
        const first = try p.parseAssignmentExpression();
        if (p.current() != .comma) {
            try p.expect(.r_paren);
            return first;
        }
        // `match (a, b)` 는 `match ([a, b])` 와 같다.
        var items: std.ArrayList(NodeIndex) = .empty;
        try items.append(m.arena, first);
        while (try p.eat(.comma)) {
            if (p.current() == .r_paren) break;
            try items.append(m.arena, try p.parseAssignmentExpression());
        }
        const span: Span = .{ .start = start, .end = p.currentSpan().start };
        try p.expect(.r_paren);
        return p.ast.addListNode(.array_expression, span, try p.ast.addNodeList(items.items));
    }

    fn readCases(m: *Match, form: enum { expression, statement }) ParseError2![]Case {
        const p = m.parser;
        var cases: std.ArrayList(Case) = .empty;
        try p.expect(.l_curly);
        while (p.current() != .r_curly and p.current() != .eof) {
            const position = p.scanner.token.span.start;
            var case: Case = .{ .pattern = .{}, .guard = .none, .body = .none };
            try m.readPattern(&.{}, &case.pattern);
            if (try p.eat(.kw_if)) {
                try p.expect(.l_paren);
                case.guard = try p.parseExpression();
                try p.expect(.r_paren);
            }
            try p.expect(.arrow);
            if (form == .statement and p.current() == .l_curly) {
                case.body = try p.parseBlockStatement();
                _ = try p.eat(.comma);
            } else {
                case.body = try p.parseAssignmentExpression();
                if (p.current() != .r_curly) try p.expect(.comma);
            }
            try cases.append(m.arena, case);
            if (try p.ensureLoopProgress(position)) break;
        }
        try p.expect(.r_curly);
        return cases.items;
    }

    /// `a | b as x`
    fn readPattern(m: *Match, at: Place, out: *Pattern) ParseError2!void {
        const p = m.parser;
        const outer = p.flow_in_match_pattern;
        p.flow_in_match_pattern = true;
        defer p.flow_in_match_pattern = outer;

        const start = p.currentSpan().start;
        _ = try p.eat(.pipe);
        var first: Pattern = .{};
        try m.readAlternative(at, &first);
        if (p.current() == .pipe) {
            var alternatives: std.ArrayList([]const Condition) = .empty;
            var matches_all = first.conditions.items.len == 0;
            var binds = first.bindings.items.len > 0;
            try alternatives.append(m.arena, first.conditions.items);
            while (try p.eat(.pipe)) {
                var next: Pattern = .{};
                try m.readAlternative(at, &next);
                matches_all = matches_all or next.conditions.items.len == 0;
                binds = binds or next.bindings.items.len > 0;
                try alternatives.append(m.arena, next.conditions.items);
            }
            if (binds) try p.addError(.{ .start = start, .end = p.currentSpan().start }, "Bindings are not allowed in a match pattern with '|'");
            if (!matches_all) try out.conditions.append(m.arena, .{ .any = alternatives.items });
        } else {
            try out.conditions.appendSlice(m.arena, first.conditions.items);
            try out.bindings.appendSlice(m.arena, first.bindings.items);
        }
        if (p.isContextual("as")) {
            try p.advance();
            const kind = try m.eatBindingKind() orelse .@"const";
            try out.bindings.append(m.arena, .{ .kind = kind, .name = try p.parseSimpleIdentifier(), .at = at });
        }
    }

    fn eatBindingKind(m: *Match) ParseError2!?VariableDeclarationKind {
        const kind: VariableDeclarationKind = switch (m.parser.current()) {
            .kw_const => .@"const",
            .kw_let => .let,
            .kw_var => .@"var",
            else => return null,
        };
        try m.parser.advance();
        return kind;
    }

    fn readAlternative(m: *Match, at: Place, out: *Pattern) ParseError2!void {
        const p = m.parser;
        if (try m.eatBindingKind()) |kind| {
            try out.bindings.append(m.arena, .{ .kind = kind, .name = try p.parseSimpleIdentifier(), .at = at });
            return;
        }
        switch (p.current()) {
            .l_paren => {
                try p.advance();
                try m.readPattern(at, out);
                try p.expect(.r_paren);
                return;
            },
            .l_curly => {
                try out.conditions.append(m.arena, .{ .is_object = at });
                return m.readProperties(at, out);
            },
            .l_bracket => return m.readElements(at, out),
            else => {},
        }
        if (p.isContextual("_")) return p.advance();
        // 이름·멤버·리터럴. 단항식까지만 읽어서 뒤따르는 `|` 나 `{` 를 남긴다.
        const value = try p.parseUnaryExpression();
        if (p.current() == .l_curly) {
            try out.conditions.append(m.arena, .{ .is_instance = .{ .at = at, .constructor = value } });
            return m.readProperties(at, out);
        }
        const node = p.ast.getNode(value);
        const is_nan = node.tag == .identifier_reference and std.mem.eql(u8, p.ast.getText(node.span), "NaN");
        try out.conditions.append(m.arena, if (is_nan) .{ .is_nan = at } else .{ .equals = .{ .at = at, .value = value } });
    }

    /// `{ key: pattern, const name, ...const rest }`
    fn readProperties(m: *Match, at: Place, out: *Pattern) ParseError2!void {
        const p = m.parser;
        var keys: std.ArrayList(Step) = .empty;
        try p.expect(.l_curly);
        while (p.current() != .r_curly and p.current() != .eof) {
            const position = p.scanner.token.span.start;
            if (try p.eat(.dot3)) {
                if (try m.eatBindingKind()) |kind|
                    try out.bindings.append(m.arena, .{ .kind = kind, .name = try p.parseSimpleIdentifier(), .at = at, .rest = .{ .except = keys.items } });
                _ = try p.eat(.comma);
                break;
            }
            var property: Pattern = .{};
            // `const x` 는 `x: const x` 를 줄인 것이다.
            const shorthand = try m.eatBindingKind();
            const step = try m.readKey();
            try keys.append(m.arena, step);
            const inner = try m.enter(at, step);
            if (shorthand) |kind| {
                const span = p.ast.getNode(step.key).span;
                const name = try p.ast.addNode(.{ .tag = .binding_identifier, .span = span, .data = .{ .string_ref = span } });
                try property.bindings.append(m.arena, .{ .kind = kind, .name = name, .at = inner });
            } else {
                try p.expect(.colon);
                try m.readPattern(inner, &property);
            }
            // 값이 undefined 여도 맞는 무늬는 속성이 있는지부터 본다.
            if (m.acceptsUndefined(property.conditions.items))
                try out.conditions.append(m.arena, .{ .has_property = .{ .at = at, .key = step } });
            try out.conditions.appendSlice(m.arena, property.conditions.items);
            try out.bindings.appendSlice(m.arena, property.bindings.items);
            if (!try p.eat(.comma)) break;
            if (try p.ensureLoopProgress(position)) break;
        }
        try p.expect(.r_curly);
    }

    fn readKey(m: *Match) ParseError2!Step {
        const p = m.parser;
        const span = p.currentSpan();
        const kind = p.current();
        if (kind == .string_literal) {
            try p.advance();
            return .{ .key = try p.ast.addNode(.{ .tag = .string_literal, .span = span, .data = .{ .string_ref = span } }), .is_name = false };
        }
        if (kind.isNumericLiteral()) {
            try p.advance();
            const tag: Node.Tag = if (kind.isBigIntLiteral()) .bigint_literal else .numeric_literal;
            return .{ .key = try p.ast.addNode(.{ .tag = tag, .span = span, .data = .{ .none = 0 } }), .is_name = false };
        }
        return .{ .key = try p.parseIdentifierName(), .is_name = true };
    }

    /// `[pattern, pattern, ...const rest]`
    fn readElements(m: *Match, at: Place, out: *Pattern) ParseError2!void {
        const p = m.parser;
        const check = out.conditions.items.len;
        try out.conditions.append(m.arena, .{ .is_array = .{ .at = at, .length = 0, .exact = true } });
        var length: usize = 0;
        try p.expect(.l_bracket);
        while (p.current() != .r_bracket and p.current() != .eof) {
            const position = p.scanner.token.span.start;
            if (try p.eat(.dot3)) {
                out.conditions.items[check].is_array.exact = false;
                if (try m.eatBindingKind()) |kind|
                    try out.bindings.append(m.arena, .{ .kind = kind, .name = try p.parseSimpleIdentifier(), .at = at, .rest = .{ .after = length } });
                _ = try p.eat(.comma);
                break;
            }
            try m.readPattern(try m.enter(at, .{ .key = try m.number(length), .is_name = false }), out);
            length += 1;
            if (!try p.eat(.comma)) break;
            if (try p.ensureLoopProgress(position)) break;
        }
        try p.expect(.r_bracket);
        out.conditions.items[check].is_array.length = length;
    }

    fn enter(m: *Match, at: Place, step: Step) ParseError2!Place {
        const place = try m.arena.alloc(Step, at.len + 1);
        @memcpy(place[0..at.len], at);
        place[at.len] = step;
        return place;
    }

    fn acceptsUndefined(m: *Match, conditions: []const Condition) bool {
        if (conditions.len == 0) return true;
        return switch (conditions[0]) {
            .equals => |test_value| switch (m.parser.ast.getNode(test_value.value).tag) {
                .numeric_literal, .bigint_literal, .string_literal, .boolean_literal, .null_literal, .unary_expression => false,
                else => true,
            },
            .any => |alternatives| for (alternatives) |alternative| {
                if (m.acceptsUndefined(alternative)) break true;
            } else false,
            else => false,
        };
    }

    // ---------------------------------------------------------------- 만들기

    fn buildExpression(m: *Match, argument: NodeIndex, cases: []const Case) ParseError2!NodeIndex {
        if (!hasBindings(cases) and m.isRepeatable(argument)) {
            const subject: Subject = .{ .argument = argument };
            const reachable = untilWildcard(cases);
            var result = if (endsWithWildcard(reachable))
                reachable[reachable.len - 1].body
            else
                try m.callNow(&.{try m.throwUnmatched(subject)}, null, .none);
            var i = if (endsWithWildcard(reachable)) reachable.len - 1 else reachable.len;
            while (i > 0) {
                i -= 1;
                const case = reachable[i];
                result = try m.add(.conditional_expression, .{ .ternary = .{
                    .a = try m.testOf(subject, case.pattern.conditions.items, case.guard),
                    .b = case.body,
                    .c = result,
                } });
            }
            return result;
        }

        const name = try m.uniqueName();
        const subject: Subject = .{ .name = name };
        var statements: std.ArrayList(NodeIndex) = .empty;
        for (untilWildcard(cases)) |case| {
            const result = try m.add(.return_statement, .{ .unary = .{ .operand = case.body, .flags = 0 } });
            try statements.append(m.arena, try m.caseStatement(subject, case, &.{result}));
        }
        if (!endsWithWildcard(untilWildcard(cases))) try statements.append(m.arena, try m.throwUnmatched(subject));
        return m.callNow(statements.items, name, argument);
    }

    fn buildStatement(m: *Match, argument: NodeIndex, cases: []const Case) ParseError2!NodeIndex {
        const label = try m.uniqueName();
        var statements: std.ArrayList(NodeIndex) = .empty;
        const subject: Subject = if (!hasBindings(cases) and m.isRepeatable(argument)) .{ .argument = argument } else blk: {
            const name = try m.uniqueName();
            try statements.append(m.arena, try m.declare(.@"const", try m.identifier(.binding_identifier, name), argument));
            break :blk .{ .name = name };
        };
        for (untilWildcard(cases)) |case| {
            var body: std.ArrayList(NodeIndex) = .empty;
            const node = m.parser.ast.getNode(case.body);
            if (node.tag != .block_statement) {
                try body.append(m.arena, try m.add(.expression_statement, .{ .unary = .{ .operand = case.body, .flags = 0 } }));
            } else if (case.pattern.bindings.items.len > 0) {
                // 무늬가 만든 변수를 본문이 다시 선언할 수 있으므로 블록을 유지한다.
                try body.append(m.arena, case.body);
            } else {
                for (m.parser.ast.extra_data.items[node.data.list.start..][0..node.data.list.len]) |raw| try body.append(m.arena, @fromBackingInt(raw));
            }
            if (!m.neverContinues(body.items))
                try body.append(m.arena, try m.add(.break_statement, .{ .unary = .{ .operand = try m.identifier(.identifier_reference, label), .flags = 0 } }));
            try statements.append(m.arena, try m.caseStatement(subject, case, body.items));
        }
        if (!endsWithWildcard(untilWildcard(cases))) try statements.append(m.arena, try m.throwUnmatched(subject));
        return m.add(.labeled_statement, .{ .binary = .{
            .left = try m.identifier(.identifier_reference, label),
            .right = try m.block(statements.items),
            .flags = 0,
        } });
    }

    /// `if (조건) { 변수 선언; if (guard) { 본문 } }`
    fn caseStatement(m: *Match, subject: Subject, case: Case, body: []const NodeIndex) ParseError2!NodeIndex {
        const conditions = case.pattern.conditions.items;
        const bindings = case.pattern.bindings.items;
        if (bindings.len == 0) {
            if (conditions.len == 0 and case.guard.isNone()) return m.block(body);
            return m.ifThen(try m.testOf(subject, conditions, case.guard), body);
        }
        var statements: std.ArrayList(NodeIndex) = .empty;
        for (bindings) |binding| try statements.append(m.arena, try m.declareBinding(subject, binding));
        if (case.guard.isNone())
            try statements.appendSlice(m.arena, body)
        else
            try statements.append(m.arena, try m.ifThen(case.guard, body));
        if (conditions.len == 0) return m.block(statements.items);
        return m.ifThen(try m.testOf(subject, conditions, .none), statements.items);
    }

    fn declareBinding(m: *Match, subject: Subject, binding: Binding) ParseError2!NodeIndex {
        const value = try m.read(subject, binding.at);
        switch (binding.rest) {
            .none => return m.declare(binding.kind, binding.name, value),
            .after => |count| return m.declare(binding.kind, binding.name, try m.call(try m.member(value, "slice"), &.{try m.number(count)})),
            .except => |keys| {
                var properties: std.ArrayList(NodeIndex) = .empty;
                for (keys) |step| try properties.append(m.arena, try m.add(.binding_property, .{ .binary = .{
                    .left = try m.copy(step.key),
                    .right = try m.identifier(.binding_identifier, try m.uniqueName()),
                    .flags = 0,
                } }));
                try properties.append(m.arena, try m.add(.rest_element, .{ .unary = .{ .operand = binding.name, .flags = 0 } }));
                const pattern = try m.add(.object_pattern, .{ .list = try m.parser.ast.addNodeList(properties.items) });
                return m.declare(binding.kind, pattern, value);
            },
        }
    }

    fn testOf(m: *Match, subject: Subject, conditions: []const Condition, guard: NodeIndex) ParseError2!NodeIndex {
        var result: NodeIndex = .none;
        for (conditions) |condition| result = try m.join(.amp2, result, try m.testCondition(subject, condition));
        if (!guard.isNone()) result = try m.join(.amp2, result, guard);
        return result;
    }

    fn testCondition(m: *Match, subject: Subject, condition: Condition) ParseError2!NodeIndex {
        return switch (condition) {
            .equals => |c| m.binary(.eq3, try m.read(subject, c.at), c.value),
            .is_nan => |at| m.call(try m.member(try m.global("Number"), "isNaN"), &.{try m.read(subject, at)}),
            .is_array => |c| m.join(
                .amp2,
                try m.call(try m.member(try m.global("Array"), "isArray"), &.{try m.read(subject, c.at)}),
                try m.binary(if (c.exact) .eq3 else .gt_eq, try m.member(try m.read(subject, c.at), "length"), try m.number(c.length)),
            ),
            .is_object => |at| m.join(.pipe2, try m.join(
                .amp2,
                try m.typeIs(subject, at, "\"object\""),
                try m.binary(.neq2, try m.read(subject, at), try m.text(.null_literal, "null")),
            ), try m.typeIs(subject, at, "\"function\"")),
            .is_instance => |c| m.binary(.kw_instanceof, try m.read(subject, c.at), c.constructor),
            .has_property => |c| m.binary(.kw_in, try m.keyText(c.key), try m.read(subject, c.at)),
            .any => |alternatives| blk: {
                var result: NodeIndex = .none;
                for (alternatives) |alternative| result = try m.join(.pipe2, result, try m.testOf(subject, alternative, .none));
                break :blk result;
            },
        };
    }

    fn typeIs(m: *Match, subject: Subject, at: Place, comptime name: []const u8) ParseError2!NodeIndex {
        const extra = try m.parser.ast.addExtras(&.{ @backingInt(try m.read(subject, at)), @backingInt(Kind.kw_typeof) });
        return m.binary(.eq3, try m.add(.unary_expression, .{ .extra = extra }), try m.text(.string_literal, name));
    }

    /// 맞는 갈래가 없으면 던진다. 타입 검사기가 빠진 경우를 미리 알리므로 보통은 실행되지 않는다.
    fn throwUnmatched(m: *Match, subject: Subject) ParseError2!NodeIndex {
        const message = "\"Match: No case succesfully matched. Make exhaustive or add a wildcard case using '_'. Argument: \"";
        const value = try m.binary(.plus, try m.text(.string_literal, message), try m.read(subject, &.{}));
        return m.add(.throw_statement, .{ .unary = .{ .operand = value, .flags = 0 } });
    }

    /// `((name) => { … })(argument)`. 갈래에 await 나 yield 가 있으면 함수도 거기에 맞춘다.
    fn callNow(m: *Match, statements: []const NodeIndex, name: ?Span, argument: NodeIndex) ParseError2!NodeIndex {
        const p = m.parser;
        const none = @backingInt(NodeIndex.none);
        const body = try m.block(statements);
        const params = try p.ast.addFormalParameters(try p.ast.addNodeList(if (name) |text_span| &.{try m.identifier(.binding_identifier, text_span)} else &.{}), m.span);
        const arguments: []const NodeIndex = if (argument.isNone()) &.{} else &.{argument};
        const waits = try m.contains(body, .await_expression);
        if (!try m.contains(body, .yield_expression)) {
            const flags: u32 = if (waits) 0x01 else 0;
            const arrow = try m.add(.arrow_function_expression, .{ .extra = try p.ast.addExtras(&.{ @backingInt(params), @backingInt(body), flags }) });
            const result = try m.call(arrow, arguments);
            return if (waits) m.add(.await_expression, .{ .unary = .{ .operand = result, .flags = 0 } }) else result;
        }
        var flags: u32 = ast_mod.FunctionFlags.is_generator;
        if (waits) flags |= ast_mod.FunctionFlags.is_async;
        const generator = try m.add(.function_expression, .{ .extra = try p.ast.addExtras(&.{ none, @backingInt(params), @backingInt(body), flags, none }) });
        var with_this: std.ArrayList(NodeIndex) = .empty;
        try with_this.append(m.arena, try m.add(.this_expression, .{ .none = 0 }));
        try with_this.appendSlice(m.arena, arguments);
        const result = try m.call(try m.member(generator, "call"), with_this.items);
        return m.add(.yield_expression, .{ .unary = .{ .operand = result, .flags = ast_mod.YieldFlags.is_delegate } });
    }

    /// `root` 안에 `tag` 가 있는지. 안쪽 함수의 것은 그 함수의 것이라 세지 않는다.
    fn contains(m: *Match, root: NodeIndex, tag: Node.Tag) ParseError2!bool {
        const Search = struct {
            tag: Node.Tag,
            found: bool = false,

            fn visit(search: *@This(), _: NodeIndex, node: Node) ast_walk.WalkAction {
                if (node.tag == search.tag) {
                    search.found = true;
                    return .stop;
                }
                return switch (node.tag) {
                    .function_declaration, .function_expression, .arrow_function_expression, .method_definition, .property_definition, .accessor_property, .static_block => .skip_children,
                    else => .descend,
                };
            }
        };
        var search: Search = .{ .tag = tag };
        try ast_walk.walkPreorderIterative(m.arena, &m.parser.ast, root, &search, Search.visit);
        return search.found;
    }

    /// 여러 번 읽어도 결과가 같은 식인지: 이름, 그리고 이름에서 이어지는 멤버.
    fn isRepeatable(m: *Match, expression: NodeIndex) bool {
        var current = expression;
        while (true) {
            const node = m.parser.ast.getNode(current);
            switch (node.tag) {
                .identifier_reference, .this_expression => return true,
                .static_member_expression => {},
                .computed_member_expression => switch (m.parser.ast.getNode(m.operand(node, 1)).tag) {
                    .string_literal, .numeric_literal => {},
                    else => return false,
                },
                else => return false,
            }
            if (m.memberFlags(node) != 0) return false;
            current = m.operand(node, 0);
        }
    }

    fn operand(m: *Match, node: Node, slot: u32) NodeIndex {
        return @fromBackingInt(m.parser.ast.extra_data.items[node.data.extra + slot]);
    }

    fn memberFlags(m: *Match, node: Node) u32 {
        return m.parser.ast.extra_data.items[node.data.extra + 2];
    }

    fn neverContinues(m: *Match, statements: []const NodeIndex) bool {
        if (statements.len == 0) return false;
        return switch (m.parser.ast.getNode(statements[statements.len - 1]).tag) {
            .return_statement, .throw_statement, .break_statement, .continue_statement => true,
            else => false,
        };
    }

    // ---------------------------------------------------------------- 노드

    fn add(m: *Match, tag: Node.Tag, data: Node.Data) ParseError2!NodeIndex {
        return m.parser.ast.addNode(.{ .tag = tag, .span = m.span, .data = data });
    }

    fn block(m: *Match, statements: []const NodeIndex) ParseError2!NodeIndex {
        return m.add(.block_statement, .{ .list = try m.parser.ast.addNodeList(statements) });
    }

    fn ifThen(m: *Match, condition: NodeIndex, statements: []const NodeIndex) ParseError2!NodeIndex {
        return m.add(.if_statement, .{ .ternary = .{ .a = condition, .b = try m.block(statements), .c = .none } });
    }

    fn binary(m: *Match, operator: Kind, left: NodeIndex, right: NodeIndex) ParseError2!NodeIndex {
        return m.add(.binary_expression, .{ .binary = .{ .left = left, .right = right, .flags = @backingInt(operator) } });
    }

    fn join(m: *Match, operator: Kind, left: NodeIndex, right: NodeIndex) ParseError2!NodeIndex {
        if (left.isNone()) return right;
        return m.add(.logical_expression, .{ .binary = .{ .left = left, .right = right, .flags = @backingInt(operator) } });
    }

    fn call(m: *Match, callee: NodeIndex, arguments: []const NodeIndex) ParseError2!NodeIndex {
        const list = try m.parser.ast.addNodeList(arguments);
        return m.add(.call_expression, .{ .extra = try m.parser.ast.addExtras(&.{ @backingInt(callee), list.start, list.len, 0 }) });
    }

    fn member(m: *Match, object: NodeIndex, comptime name: []const u8) ParseError2!NodeIndex {
        return m.memberOf(.static_member_expression, object, try m.identifier(.identifier_reference, try m.parser.ast.addString(name)));
    }

    fn memberOf(m: *Match, tag: Node.Tag, object: NodeIndex, property: NodeIndex) ParseError2!NodeIndex {
        return m.add(tag, .{ .extra = try m.parser.ast.addExtras(&.{ @backingInt(object), @backingInt(property), 0 }) });
    }

    fn declare(m: *Match, kind: VariableDeclarationKind, name: NodeIndex, value: NodeIndex) ParseError2!NodeIndex {
        const ast = &m.parser.ast;
        const declarator = try m.add(.variable_declarator, .{ .extra = try ast.addExtras(&.{ @backingInt(name), @backingInt(NodeIndex.none), @backingInt(value) }) });
        const list = try ast.addNodeList(&.{declarator});
        return m.add(.variable_declaration, .{ .extra = try ast.addExtras(&.{ @backingInt(kind), list.start, list.len }) });
    }

    fn identifier(m: *Match, tag: Node.Tag, name: Span) ParseError2!NodeIndex {
        return m.parser.ast.addNode(.{ .tag = tag, .span = name, .data = .{ .string_ref = name } });
    }

    fn global(m: *Match, comptime name: []const u8) ParseError2!NodeIndex {
        m.parser.flow_match_uses_globals = true;
        return m.identifier(.identifier_reference, try m.parser.ast.addString(name));
    }

    fn text(m: *Match, tag: Node.Tag, comptime source: []const u8) ParseError2!NodeIndex {
        const span = try m.parser.ast.addString(source);
        return m.parser.ast.addNode(.{ .tag = tag, .span = span, .data = if (tag == .string_literal) .{ .string_ref = span } else .{ .none = 0 } });
    }

    fn number(m: *Match, value: usize) ParseError2!NodeIndex {
        const span = try m.parser.ast.addString(try std.fmt.allocPrint(m.arena, "{d}", .{value}));
        return m.parser.ast.addNode(.{ .tag = .numeric_literal, .span = span, .data = .{ .none = 0 } });
    }

    /// `key in object` 의 왼쪽에 쓸 문자열이나 숫자.
    fn keyText(m: *Match, step: Step) ParseError2!NodeIndex {
        if (!step.is_name) return m.copy(step.key);
        const name = m.parser.ast.getText(m.parser.ast.getNode(step.key).span);
        const span = try m.parser.ast.addString(try std.fmt.allocPrint(m.arena, "\"{s}\"", .{name}));
        return m.parser.ast.addNode(.{ .tag = .string_literal, .span = span, .data = .{ .string_ref = span } });
    }

    fn read(m: *Match, subject: Subject, at: Place) ParseError2!NodeIndex {
        var value = switch (subject) {
            .name => |name| try m.identifier(.identifier_reference, name),
            .argument => |argument| try m.copy(argument),
        };
        for (at) |step| value = try m.memberOf(if (step.is_name) .static_member_expression else .computed_member_expression, value, try m.copy(step.key));
        return value;
    }

    /// `isRepeatable` 인 식과 키는 노드를 새로 만들어 여러 자리에 놓는다.
    fn copy(m: *Match, source: NodeIndex) ParseError2!NodeIndex {
        const node = m.parser.ast.getNode(source);
        switch (node.tag) {
            .static_member_expression, .computed_member_expression => {
                const object = try m.copy(m.operand(node, 0));
                return m.memberOf(node.tag, object, try m.copy(m.operand(node, 1)));
            },
            else => return m.parser.ast.addNode(node),
        }
    }

    /// 소스 어디에도 없는 이름.
    fn uniqueName(m: *Match) ParseError2!Span {
        const p = m.parser;
        while (true) {
            p.flow_match_names += 1;
            const name = try std.fmt.allocPrint(m.arena, "_m{d}", .{p.flow_match_names});
            if (std.mem.indexOf(u8, p.ast.source, name) == null) return p.ast.addString(name);
        }
    }
};

fn hasBindings(cases: []const Case) bool {
    for (cases) |case| if (case.pattern.bindings.items.len > 0) return true;
    return false;
}

fn isWildcard(case: Case) bool {
    return case.pattern.conditions.items.len == 0 and case.guard.isNone();
}

/// 무엇이든 받는 갈래까지. 그 뒤의 갈래는 실행되지 않는다.
fn untilWildcard(cases: []const Case) []const Case {
    for (cases, 0..) |case, i| if (isWildcard(case)) return cases[0 .. i + 1];
    return cases;
}

fn endsWithWildcard(cases: []const Case) bool {
    return cases.len > 0 and isWildcard(cases[cases.len - 1]);
}
