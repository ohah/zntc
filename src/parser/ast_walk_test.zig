//! ast_walk.ChildIterator 유닛 테스트 — 각 DataKind 레이아웃의 자식 순회 검증.

const std = @import("std");
const Scanner = @import("../lexer/scanner.zig").Scanner;
const Parser = @import("parser.zig").Parser;
const ast_walk = @import("ast_walk.zig");
const ast_mod = @import("ast.zig");
const NodeIndex = ast_mod.NodeIndex;
const Node = ast_mod.Node;

/// source 를 파싱하고 root 의 node_idx 를 반환한다.
fn parseSource(allocator: std.mem.Allocator, source: []const u8) !struct { parser: Parser, scanner: Scanner } {
    var scanner = try Scanner.init(allocator, source);
    errdefer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    errdefer parser.deinit();
    _ = try parser.parse();
    return .{ .parser = parser, .scanner = scanner };
}

fn collectChildren(allocator: std.mem.Allocator, ast: *const ast_mod.Ast, idx: NodeIndex) !std.ArrayList(NodeIndex) {
    var out: std.ArrayList(NodeIndex) = .empty;
    errdefer out.deinit(allocator);
    const node = ast.getNode(idx);
    var it = ast_walk.children(ast, node);
    while (it.next()) |child| {
        try out.append(allocator, child);
    }
    return out;
}

fn findFirstTag(ast: *const ast_mod.Ast, tag: Node.Tag) ?NodeIndex {
    for (ast.nodes.items, 0..) |n, i| {
        if (n.tag == tag) return @fromBackingInt(@intCast(i));
    }
    return null;
}

test "hoistedNames: 블록을 넘는 선언만, 함수·클래스 안은 제외" {
    const a = std.testing.allocator;
    const source =
        \\if (0) {
        \\  var one = 1, { two, x: [three = 0] } = {};
        \\  for (var four of []) { let no1; const no2 = 1; }
        \\  try { function five() { var no3; } } catch (no4) { var six; }
        \\  (() => { var no5; })(); class no6 { static { var no7; } }
        \\}
    ;
    var r = try parseSource(a, source);
    defer r.scanner.deinit();
    defer r.parser.deinit();
    var names = try ast_walk.hoistedNames(a, &r.parser.ast, findFirstTag(&r.parser.ast, .if_statement).?);
    defer names.deinit();
    const ast = &r.parser.ast;
    try std.testing.expectEqual(names.variables.items.len, names.declarations.items.len);
    for ([_][]const u8{ "one", "two", "three", "four", "six" }, names.variables.items) |expected, name|
        try std.testing.expectEqualStrings(expected, ast.getText(ast.getNode(name).span));
    try std.testing.expectEqual(@as(usize, 5), names.variables.items.len);
    try std.testing.expectEqual(@as(usize, 1), names.functions.items.len);
    try std.testing.expectEqualStrings("five", ast.getText(ast.getNode(names.functions.items[0]).span));
}

test "ChildIterator: leaf 노드는 자식 없음" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "x;");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const ref_idx = findFirstTag(&ctx.parser.ast, .identifier_reference) orelse return error.NotFound;
    var children = try collectChildren(a, &ctx.parser.ast, ref_idx);
    defer children.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), children.items.len);
}

test "ChildIterator: binary 노드는 left + right 반환" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "a + b;");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const bin_idx = findFirstTag(&ctx.parser.ast, .binary_expression) orelse return error.NotFound;
    var children = try collectChildren(a, &ctx.parser.ast, bin_idx);
    defer children.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), children.items.len);

    const left_node = ctx.parser.ast.getNode(children.items[0]);
    const right_node = ctx.parser.ast.getNode(children.items[1]);
    try std.testing.expectEqual(Node.Tag.identifier_reference, left_node.tag);
    try std.testing.expectEqual(Node.Tag.identifier_reference, right_node.tag);
}

test "ChildIterator: ternary 노드는 3 개 자식" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "x ? y : z;");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const cond_idx = findFirstTag(&ctx.parser.ast, .conditional_expression) orelse return error.NotFound;
    var children = try collectChildren(a, &ctx.parser.ast, cond_idx);
    defer children.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), children.items.len);
}

test "ChildIterator: list (program) 은 statement 개수만큼" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "a; b; c;");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const prog_idx = findFirstTag(&ctx.parser.ast, .program) orelse return error.NotFound;
    var children = try collectChildren(a, &ctx.parser.ast, prog_idx);
    defer children.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), children.items.len);
}

test "ChildIterator: extra (variable_declaration) 은 declarator 리스트" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "let x = 1, y = 2;");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const decl_idx = findFirstTag(&ctx.parser.ast, .variable_declaration) orelse return error.NotFound;
    var children = try collectChildren(a, &ctx.parser.ast, decl_idx);
    defer children.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), children.items.len);
    for (children.items) |c| {
        try std.testing.expectEqual(Node.Tag.variable_declarator, ctx.parser.ast.getNode(c).tag);
    }
}

test "ChildIterator: extra (call_expression) 은 callee + args" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "f(a, b, c);");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const call_idx = findFirstTag(&ctx.parser.ast, .call_expression) orelse return error.NotFound;
    var children = try collectChildren(a, &ctx.parser.ast, call_idx);
    defer children.deinit(a);
    // callee (f) + 3 args
    try std.testing.expectEqual(@as(usize, 4), children.items.len);
}

test "ChildIterator: runtime enum reaches member initializers" {
    const a = std.testing.allocator;
    const source = "enum Self { Self = 1, Next = Self.Self + 2 }";
    var scanner = try Scanner.init(a, source);
    defer scanner.deinit();
    var parser = Parser.init(a, &scanner);
    defer parser.deinit();
    parser.configureFromExtension(".ts");
    _ = try parser.parse();

    const enum_idx = findFirstTag(&parser.ast, .ts_enum_declaration) orelse return error.NotFound;
    var enum_children = try collectChildren(a, &parser.ast, enum_idx);
    defer enum_children.deinit(a);
    try std.testing.expectEqual(@as(usize, 4), enum_children.items.len);
    try std.testing.expect(enum_children.items[1].isNone());
    try std.testing.expectEqual(Node.Tag.binding_identifier, parser.ast.getNode(enum_children.items[0]).tag);
    try std.testing.expectEqual(Node.Tag.ts_enum_member, parser.ast.getNode(enum_children.items[2]).tag);
    try std.testing.expectEqual(Node.Tag.ts_enum_member, parser.ast.getNode(enum_children.items[3]).tag);

    const next_member = parser.ast.getNode(enum_children.items[3]);
    const initializer = next_member.data.binary.right;
    try std.testing.expectEqual(Node.Tag.binary_expression, parser.ast.getNode(initializer).tag);
    var member_children = try collectChildren(a, &parser.ast, enum_children.items[3]);
    defer member_children.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), member_children.items.len);
    try std.testing.expectEqual(initializer, member_children.items[1]);

    const self_object_start = std.mem.indexOf(u8, source, "Next = Self") orelse return error.NotFound;
    const expected_start: u32 = @intCast(self_object_start + "Next = ".len);
    const root: NodeIndex = @fromBackingInt(@intCast(parser.ast.nodes.items.len - 1));
    const reachable = try ast_walk.collectReachableNodeIndicesFrom(a, &parser.ast, root);
    defer a.free(reachable);
    var found_initializer_reference = false;
    for (reachable) |raw| {
        const candidate: NodeIndex = @fromBackingInt(@intCast(raw));
        const node = parser.ast.getNode(candidate);
        if (node.tag == .identifier_reference and node.span.start == expected_start) {
            found_initializer_reference = true;
            break;
        }
    }
    try std.testing.expect(found_initializer_reference);
}

test "ChildIterator: unary (update) 은 operand 1개" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "x++;");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const upd_idx = findFirstTag(&ctx.parser.ast, .update_expression) orelse return error.NotFound;
    var children = try collectChildren(a, &ctx.parser.ast, upd_idx);
    defer children.deinit(a);
    // update_expression 은 extra layout 이고 child_offsets=&.{0} → 1개
    try std.testing.expectEqual(@as(usize, 1), children.items.len);
}

test "ChildIterator: 같은 노드 두 번 iterate 해도 독립적 (state reset)" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "a + b;");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const bin_idx = findFirstTag(&ctx.parser.ast, .binary_expression) orelse return error.NotFound;
    const node = ctx.parser.ast.getNode(bin_idx);

    var it1 = ast_walk.children(&ctx.parser.ast, node);
    var count1: usize = 0;
    while (it1.next()) |_| count1 += 1;

    var it2 = ast_walk.children(&ctx.parser.ast, node);
    var count2: usize = 0;
    while (it2.next()) |_| count2 += 1;

    try std.testing.expectEqual(count1, count2);
    try std.testing.expectEqual(@as(usize, 2), count1);
}

fn collectBindingNames(
    allocator: std.mem.Allocator,
    ast: *const ast_mod.Ast,
    idx: NodeIndex,
    options: ast_walk.BindingIdentifierWalker.Options,
) !std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    var it = try ast_walk.bindingIdentifiers(allocator, ast, idx, options);
    defer it.deinit();
    while (try it.next()) |leaf_idx| {
        try out.append(allocator, ast.getText(ast.getNode(leaf_idx).span));
    }
    return out;
}

test "bindingIdentifiers: simple variable declarator" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "let x = 1;");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const bind_idx = findFirstTag(&ctx.parser.ast, .binding_identifier) orelse return error.NotFound;
    var names = try collectBindingNames(a, &ctx.parser.ast, bind_idx, .{});
    defer names.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), names.items.len);
    try std.testing.expectEqualStrings("x", names.items[0]);
}

test "bindingIdentifiers: array pattern with rest and default" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "let [x = 1, y, ...rest] = arr;");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const arr_idx = findFirstTag(&ctx.parser.ast, .array_pattern) orelse return error.NotFound;
    var names = try collectBindingNames(a, &ctx.parser.ast, arr_idx, .{});
    defer names.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), names.items.len);
    try std.testing.expectEqualStrings("x", names.items[0]);
    try std.testing.expectEqualStrings("y", names.items[1]);
    try std.testing.expectEqualStrings("rest", names.items[2]);
}

test "bindingIdentifiers: object pattern with shorthand and rename" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "let { a, b: c, ...rest } = obj;");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const obj_idx = findFirstTag(&ctx.parser.ast, .object_pattern) orelse return error.NotFound;
    var names = try collectBindingNames(a, &ctx.parser.ast, obj_idx, .{});
    defer names.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), names.items.len);
    try std.testing.expectEqualStrings("a", names.items[0]);
    try std.testing.expectEqualStrings("c", names.items[1]);
    try std.testing.expectEqualStrings("rest", names.items[2]);
}

test "bindingIdentifiers: formal_parameters 와 nested default" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "function f(a, b = 1, [c, d = 2], { e, f: g }) {}");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const params_idx = findFirstTag(&ctx.parser.ast, .formal_parameters) orelse return error.NotFound;
    var names = try collectBindingNames(a, &ctx.parser.ast, params_idx, .{});
    defer names.deinit(a);
    // 함수 이름 자신의 binding 은 별도 노드라 여기 들어오지 않음
    try std.testing.expectEqual(@as(usize, 6), names.items.len);
    try std.testing.expectEqualStrings("a", names.items[0]);
    try std.testing.expectEqualStrings("b", names.items[1]);
    try std.testing.expectEqualStrings("c", names.items[2]);
    try std.testing.expectEqualStrings("d", names.items[3]);
    try std.testing.expectEqualStrings("e", names.items[4]);
    try std.testing.expectEqualStrings("g", names.items[5]);
}

test "#2473 regression: 500-element array pattern — walker 가 모든 leaf 반환" {
    // 이전 256-stack-cap 시 257번째부터 silently push 무시 → walker leaf 누락.
    // dynamic ArrayList 로 전환 후 500개 모두 yield.
    const a = std.testing.allocator;

    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    try src.appendSlice(a, "var [");
    var i: u32 = 0;
    while (i < 500) : (i += 1) {
        if (i > 0) try src.appendSlice(a, ", ");
        try src.print(a, "a{d}", .{i});
    }
    try src.appendSlice(a, "] = arr;");

    var ctx = try parseSource(a, src.items);
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const arr_idx = findFirstTag(&ctx.parser.ast, .array_pattern) orelse return error.NotFound;
    var names = try collectBindingNames(a, &ctx.parser.ast, arr_idx, .{});
    defer names.deinit(a);
    try std.testing.expectEqual(@as(usize, 500), names.items.len);
    try std.testing.expectEqualStrings("a0", names.items[0]);
    try std.testing.expectEqualStrings("a499", names.items[499]);
}

test "bindingIdentifiers: cover_grammar_assignment 옵션이 arrow param 의 assignment_expression 을 처리" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "const f = (x = 1) => x;");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();

    const params_idx = findFirstTag(&ctx.parser.ast, .formal_parameters) orelse return error.NotFound;

    // 옵션 OFF: cover-grammar 로 남은 assignment_expression 의 LHS 를 못 찾는다.
    var off = try collectBindingNames(a, &ctx.parser.ast, params_idx, .{});
    defer off.deinit(a);

    // 옵션 ON: LHS x 가 보인다.
    var on = try collectBindingNames(a, &ctx.parser.ast, params_idx, .{ .cover_grammar_assignment = true });
    defer on.deinit(a);

    // arrow cover-grammar 결과는 파서 구현에 따라 assignment_pattern 으로 정착할 수도, assignment_expression
    // 으로 남을 수도 있다. 후자라면 옵션 ON 일 때만 x 가 잡혀야 한다.
    try std.testing.expect(on.items.len >= off.items.len);
    var seen_x = false;
    for (on.items) |n| if (std.mem.eql(u8, n, "x")) {
        seen_x = true;
    };
    try std.testing.expect(seen_x);
}

test "parameter expressions distinguish unmapped syntax from split environments" {
    const Case = struct { source: []const u8, expressions: bool };
    for ([_]Case{
        .{ .source = "function read(value){}", .expressions = false },
        .{ .source = "function read({value}){}", .expressions = false },
        .{ .source = "function read({value,...rest}){}", .expressions = false },
        .{ .source = "function read(...rest){}", .expressions = false },
        .{ .source = "function read(value=1){}", .expressions = true },
        .{ .source = "function read({value=1}){}", .expressions = true },
        .{ .source = "function read({[0]:value}){}", .expressions = true },
        .{ .source = "function read(...[value=1]){}", .expressions = true },
        .{ .source = "function read(raw,value=void 0,...tail){}", .expressions = true },
        .{ .source = "function read(raw,...tail){}", .expressions = false },
        .{ .source = "function read(...{length}){}", .expressions = false },
        .{ .source = "function read(...{['length']:length}){}", .expressions = true },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var scanner = try Scanner.init(a, case.source);
        var parser = Parser.init(a, &scanner);
        const root = try parser.parse();
        const statement = parser.ast.readExtraNode(parser.ast.getNode(root).data.list.start, 0);
        const function = parser.ast.getNode(statement);
        const params = parser.ast.readExtraNode(function.data.extra, ast_mod.FunctionExtra.params);
        try std.testing.expectEqual(case.expressions, try ast_walk.parameterListHasExpressions(a, &parser.ast, parser.ast.getNode(params).data.list));
        var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
        try analyzer.analyze();
        const body_scope = analyzer.scope_owner_map.get(@backingInt(statement)).?;
        const parameter_scope = analyzer.scope_owner_map.get(@backingInt(params));
        try std.testing.expectEqual(case.expressions, parameter_scope != null);
        if (parameter_scope) |scope| {
            try std.testing.expect(scope != body_scope);
            try std.testing.expectEqual(@as(u32, @intCast(scope)), @backingInt(analyzer.scopes.items[body_scope].parent));
        }
    }
}

test "lexical TDZ assignment target walker excludes shorthand default expression" {
    const a = std.testing.allocator;
    var ctx = try parseSource(a, "let target, alias; ({target = fallback, other: alias = defaultValue} = input);");
    defer ctx.parser.deinit();
    defer ctx.scanner.deinit();
    const target = findFirstTag(&ctx.parser.ast, .object_assignment_target) orelse return error.NotFound;
    var names = try collectBindingNames(a, &ctx.parser.ast, target, .{});
    defer names.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), names.items.len);
    try std.testing.expectEqualStrings("target", names.items[0]);
    try std.testing.expectEqualStrings("alias", names.items[1]);
}
