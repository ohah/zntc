//! Codegen helpers for template literals, functions, and classes.

const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const debug_metadata = @import("debug_metadata.zig");
const statement_emit = @import("statements.zig");
const call_emit = @import("calls.zig");
const ExprFlags = @import("precedence.zig").ExprFlags;
const keep_names = @import("keep_names.zig");

fn emitNestedExecutionBody(self: anytype, body: NodeIndex) !void {
    const saved_for_init = self.in_for_init;
    const saved_skip_var_init = self.skip_var_init;
    self.in_for_init = false;
    self.skip_var_init = false;
    defer {
        self.in_for_init = saved_for_init;
        self.skip_var_init = saved_skip_var_init;
        self.next_block_is_function_body = false;
    }
    self.next_block_is_function_body = true;
    try self.emitNode(body);
}

/// template literal을 child node 단위로 emit.
/// rename/mangling이 적용되려면 expression을 개별 emitNode로 처리해야 한다.
pub fn emitTemplateLiteral(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    // raw-span shorthand (#2957): emotion / styled_components 의 transformer 가
    // `.data = .{ .list = .{ .start = 0, .len = 0 } }` 로 만든 template literal.
    // 이 경우만 raw span path 로 출력. parser-created template literal 은 list.start
    // 가 우연히 0 이어도 list.len > 0 이라 이 분기를 피한다 (이전엔 `data.none == 0`
    // 으로 검사해 list.start = 0 인 정상 template literal 의 expression 이 mangle
    // 되지 않고 source span 그대로 출력 — `${code}` 같은 매개변수 reference 가
    // 깨지는 회귀).
    if (node.data.list.len == 0) {
        try self.writeNodeSpan(node);
        return;
    }
    const items = self.ast.extra_data.items[node.data.list.start .. node.data.list.start + node.data.list.len];
    for (items) |item_idx| {
        const child: NodeIndex = @fromBackingInt(@intCast(item_idx));
        const child_node = self.ast.nodes.items[@backingInt(child)];
        if (child_node.tag == .template_element) {
            try self.writeNodeSpan(child_node);
        } else {
            // `${}` substitution 은 괄호 안 → .lowest (esbuild ETemplate part = LLowest)
            try self.emitExpr(child, .lowest, .{});
        }
    }
}

pub fn emitTaggedTemplate(self: anytype, node: Node, flags: ExprFlags) !void {
    try self.addSourceMapping(node.span);
    const e = node.data.extra;
    const extras = self.ast.extra_data.items;
    if (e + 1 >= extras.len) return;
    // flags 슬롯 (extras[e+2]) 의 `is_pure` bit 가 켜져 있으면 `/* @__PURE__ */`
    // annotation emit. minifier (Terser/esbuild/rolldown) 가 미사용 tagged template
    // 호출을 dead-code elimination 가능 (styled-components `pure` 옵션 등).
    if (e + 2 < extras.len) {
        const TaggedTemplateFlags = ast_mod.TaggedTemplateFlags;
        const tt_flags = extras[e + 2];
        const is_pure = (tt_flags & TaggedTemplateFlags.is_pure) != 0;
        if (is_pure and !self.options.minify_whitespace) try self.write("/* @__PURE__ */ ");
    }
    // tag 는 .postfix (esbuild ETemplate tag = LPostfix). 단 tag 가 optional chain 이면
    // ECMAScript 상 tagged template tag 로 불가(`a?.b`x`` = SyntaxError) → 괄호로 감싼다
    // (esbuild `IsOptionalChain(tag)` 분기). 투명 paren 이 사라져도 체인이 끊긴 채 보존된다.
    const tag: NodeIndex = @fromBackingInt(@intCast(extras[e]));
    if (call_emit.isImportedMember(self, tag)) {
        try call_emit.emitImportedCallee(self, tag);
    } else if (call_emit.isOptionalChainExpr(self, tag)) {
        try self.writeByte('(');
        try self.emitExpr(tag, .lowest, .{});
        try self.writeByte(')');
    } else {
        // forbid_call 은 tag 로 전파한다(member 의 object 와 동일 — expressions.emitStaticMember).
        // 이 tagged template 이 new 의 callee 인데(`` new (f())`x` ``) tag 안의 call 을 괄호로
        // 안 감싸면 `` new f()`x`() `` 로 방출돼, 재파싱 시 `f` 가 *생성*되고 template 결과가
        // *호출*되는 다른 프로그램이 된다(#4500).
        try self.emitExpr(tag, .postfix, .{ .forbid_call = flags.forbid_call });
    }
    try self.emitNode(@fromBackingInt(@intCast(extras[e + 1])));
}

pub fn emitFunction(self: anytype, node: Node) !void {
    const saved_module_await = self.options.module_await_as_yield;
    self.options.module_await_as_yield = false;
    defer self.options.module_await_as_yield = saved_module_await;
    try self.addSourceMapping(node.span);
    const e = node.data.extra;
    // function_expression은 ret_type 없이 4 slots, function_declaration/function은 5 slots.
    // 공통 [name(0), params(1), body(2), flags(3)]만 읽는다.
    const extras = self.ast.extra_data.items[e .. e + 4];
    const name: NodeIndex = @fromBackingInt(@intCast(extras[0]));
    const params_list = self.ast.functionParamsList(node);
    const params_start = params_list.start;
    const params_len = params_list.len;
    const body: NodeIndex = @fromBackingInt(@intCast(extras[2]));
    const flags = extras[3];

    // function map: contextual name 소비 후 진입. saved_pending 은 owned 를 보관하다가
    // 종료 시 ownership 복원만 한다 (free 책임은 set 한 caller scope 에 있다).
    const saved_pending = self.pending_fn_name;
    self.pending_fn_name = null;
    defer self.pending_fn_name = saved_pending;
    if (self.fn_map_builder != null) {
        const fn_name: []const u8 = if (!name.isNone())
            self.ast.getText(self.ast.getNode(name).data.string_ref)
        else
            saved_pending orelse "<anonymous>";
        try debug_metadata.fnMapEnter(self, fn_name);
    }
    defer if (self.fn_map_builder != null) {
        debug_metadata.fnMapExit(self) catch {}; // defer는 오류 전파 불가 — OOM 시 상위 emit이 이미 실패했으므로 무시
    };

    // strict execution order: function declaration → 할당식으로 변환.
    // `function foo() {...}` → `foo = function() {...};`
    // var foo; 선언은 esm_wrap에서 hoisted_var_names로 이미 top-level에 배치됨.
    const convert_fn_to_assign = self.options.esm_var_assign_only and
        node.tag == .function_declaration and !name.isNone() and
        self.indent_level == 0 and self.namespace_body_depth == 0;
    const suppress_name = self.suppress_next_function_name;
    self.suppress_next_function_name = false;
    // An anonymous `export default function` emitted as a declaration (#5670).
    const default_name = if (name.isNone() and node.tag == .function_declaration) self.default_function_name else null;
    self.default_function_name = null;

    // The assignment runs in place, so name the value it assigns.
    const assigned_original = if (convert_fn_to_assign) keep_names.renamedOriginal(self, name) else null;
    if (convert_fn_to_assign) {
        try self.emitNode(name);
        try self.write(" = ");
        if (assigned_original != null) {
            try self.write(keep_names.helperName(self));
            try self.writeByte('(');
        }
    }

    if (flags & ast_mod.FunctionFlags.is_async != 0) try self.write("async ");
    try self.write("function");
    if (flags & ast_mod.FunctionFlags.is_generator != 0) try self.writeByte('*');
    if (!name.isNone() and !convert_fn_to_assign and !suppress_name) {
        try self.writeByte(' ');
        try self.emitNode(name);
    } else if (default_name) |text| {
        try self.writeByte(' ');
        try self.write(text);
    }
    try self.writeByte('(');
    try self.emitNodeList(params_start, params_len, ",");
    try self.writeByte(')');
    try emitNestedExecutionBody(self, body);
    if (assigned_original) |original| {
        try self.writeByte(',');
        try self.writeSpace();
        try keep_names.writeQuoted(self, original);
        try self.writeByte(')');
        self.keep_names_used = true;
    }

    // #1751: assignment 로 변환된 form 은 expression statement 라서 `;` 종결 필요.
    // 다음 statement 가 directive ("use strict") 처럼 ASI 로 구분 안 되는 경우
    // 문법 오류 유발. function declaration 원형은 `}` 로 충분하지만 변환형은 아님.
    if (convert_fn_to_assign) try self.writeByte(';');
}

/// arrow_function_expression: extra = [params, body, flags]
pub fn emitArrow(self: anytype, node: Node) !void {
    const saved_module_await = self.options.module_await_as_yield;
    self.options.module_await_as_yield = false;
    defer self.options.module_await_as_yield = saved_module_await;
    try self.addSourceMapping(node.span);
    const e = node.data.extra;
    const extras = self.ast.extra_data.items;
    if (e + 2 >= extras.len) return;
    const params: NodeIndex = @fromBackingInt(@intCast(extras[e]));
    const body: NodeIndex = @fromBackingInt(@intCast(extras[e + 1]));
    const flags = extras[e + 2];

    // function map: 화살표 함수는 항상 익명 — contextual name 사용
    const saved_pending = self.pending_fn_name;
    self.pending_fn_name = null;
    defer self.pending_fn_name = saved_pending;
    if (self.fn_map_builder != null) {
        try debug_metadata.fnMapEnter(self, saved_pending orelse "<anonymous>");
    }
    defer if (self.fn_map_builder != null) {
        debug_metadata.fnMapExit(self) catch {}; // defer는 오류 전파 불가 — OOM 시 상위 emit이 이미 실패했으므로 무시
    };

    if (flags & ast_mod.ArrowFlags.is_async != 0) try self.write("async ");

    // params 출력 — #1283 이후 항상 formal_parameters 노드. 괄호는 codegen이 부착.
    // #3096: minify 시 단일 plain identifier 파라미터는 괄호 생략 (`x => ...`).
    if (params.isNone()) {
        try self.write("()");
    } else if (self.options.minify_whitespace and arrowParamsOmittable(self, params)) {
        try self.emitNode(params);
    } else {
        try self.writeByte('(');
        try self.emitNode(params);
        try self.writeByte(')');
    }
    try self.writeSpace();
    try self.write("=>");
    // block body는 emitBlock이 { 앞 공백을 관리, non-block은 여기서 추가
    const is_block_body = !body.isNone() and self.ast.getNode(body).tag == .block_statement;
    if (!is_block_body) try self.writeSpace();

    // arrow expression body: leftmost token 이 `{`(object literal)이면 block body 로
    // 오파싱되는 것을 막아야 한다 (`x => ({obj})`). arrow_expr_start 를 body 출력 직전
    // 위치로 마킹하면, leftmost object literal 이 그 위치에서 EObject wrap(exprNeedsParens)
    // 으로 괄호를 친다 — member/binary/conditional left-chain 을 타고 내려간 object 도
    // 그 사이 아무것도 안 써서 자동 커버 (esbuild EArrow: `p.arrowExprStart = len(p.js)`).
    // body level = .comma (esbuild EArrow body = LComma).
    if (is_block_body) return emitNestedExecutionBody(self, body);
    const saved_for_init = self.in_for_init;
    const saved_skip_var_init = self.skip_var_init;
    self.in_for_init = false;
    self.skip_var_init = false;
    defer {
        self.in_for_init = saved_for_init;
        self.skip_var_init = saved_skip_var_init;
    }
    if (body.isNone()) {
        try self.emitNode(body);
    } else {
        self.arrow_expr_start = self.buf.items.len;
        try self.emitExpr(body, .comma, .{});
    }
}

/// 파라미터 노드가 단순 식별자 1개(이름만 출력) 인지 — `binding_identifier` 또는
/// 파서 cover-grammar 변환 산물인 `assignment_target_identifier`. destructuring / rest /
/// default 패턴은 여기 해당 안 함.
fn isPlainIdentifierParam(tag: ast_mod.Node.Tag) bool {
    return tag == .binding_identifier or tag == .assignment_target_identifier;
}

/// arrow 파라미터를 괄호 없이 출력해도 되는지 — 정확히 1개의 plain identifier 파라미터
/// (default / rest / destructuring 없음)일 때만. `emitFormalParam` / 식별자 emit 이 그
/// 경우 이름만 출력하므로 `x => ...` 가 valid arrow 가 된다.
fn arrowParamsOmittable(self: anytype, params_idx: NodeIndex) bool {
    const pnode = self.ast.getNode(params_idx);
    if (pnode.tag != .formal_parameters) return false;
    const list = pnode.data.list;
    if (list.len != 1 or list.start >= self.ast.extra_data.items.len) return false;
    const elem = self.ast.getNode(@fromBackingInt(@intCast(self.ast.extra_data.items[list.start])));
    if (isPlainIdentifierParam(elem.tag)) return true;
    if (elem.tag != .formal_parameter) return false;
    const FP = ast_mod.FormalParameterExtra;
    if (!self.ast.hasExtra(elem.data.extra, FP.default)) return false;
    if (!self.ast.readExtraNode(elem.data.extra, FP.default).isNone()) return false; // (x = 1) => — 괄호 필수
    return isPlainIdentifierParam(self.ast.getNode(self.ast.readExtraNode(elem.data.extra, FP.pattern)).tag);
}

// (expressionStartsWithBrace 제거: arrow expression body 의 `{` 모호성은 이제
//  arrow_expr_start 마킹 + EObject wrap(precedence)이 처리한다 — #4042 PR7.)

/// class: extra = [name, super, body, type_params, impl_start, impl_len, deco_start, deco_len]
pub fn emitClass(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    const e = node.data.extra;
    const name: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
    const super_class: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + 1]));
    const body: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + 2]));
    const deco_start = self.ast.extra_data.items[e + 6];
    const deco_len = self.ast.extra_data.items[e + 7];

    // function map: class도 frame (Metro는 Class를 Function처럼 처리)
    const saved_pending = self.pending_fn_name;
    self.pending_fn_name = null;
    defer self.pending_fn_name = saved_pending;
    if (self.fn_map_builder != null) {
        const class_name: []const u8 = if (!name.isNone())
            self.ast.getText(self.ast.getNode(name).data.string_ref)
        else
            saved_pending orelse "<anonymous>";
        try debug_metadata.fnMapEnter(self, class_name);
    }
    defer if (self.fn_map_builder != null) {
        debug_metadata.fnMapExit(self) catch {}; // defer는 오류 전파 불가 — OOM 시 상위 emit이 이미 실패했으므로 무시
    };

    const class_hint = self.pending_class_hint;
    self.pending_class_hint = null;
    const inferred_name: ?[]const u8 = if (!name.isNone()) keep_names.renamedClassOriginal(self, name) else class_hint;
    const keep_name = if (inferred_name != null and keep_names.classHasStaticName(self, body)) null else inferred_name;

    // class는 block-scoped → __esm 콜백 밖 __export getter가 접근 불가.
    // variable_declaration과 동일하게 할당문으로 변환. (emitter가 var 선언을 밖에 배치)
    const convert_to_assign = self.options.esm_var_assign_only and
        node.tag == .class_declaration and
        !name.isNone() and
        self.indent_level == 0 and self.namespace_body_depth == 0;

    // #2198: cycle 모듈의 top-level class declaration → `var X = class { ... }`.
    // class declaration 자체가 block-scoped 라 `var` 강등으로는 부족, class
    // expression 으로 변환해야 hoist 가능 (esbuild 호환). decorator 가 있으면
    // 출력 순서가 `var X = ` → decorator → `class` → body 라 결과는
    // `var X = @dec class {...}` — Stage 3 decorator spec 의 inline class
    // expression decorator 가 valid 라서 syntax 깨지지 않음.
    const convert_to_var_class_expr = self.options.force_var_for_cycle and
        !convert_to_assign and
        node.tag == .class_declaration and
        !name.isNone() and
        self.indent_level == 0 and self.namespace_body_depth == 0;

    if (convert_to_assign) {
        try self.emitNode(name);
        try self.write(" = ");
    } else if (convert_to_var_class_expr) {
        try self.write("var ");
        try self.emitNode(name);
        try self.writeSpace();
        try self.writeByte('=');
        try self.writeSpace();
    }

    // decorator 출력: @log @validate class Foo {} (esbuild 호환: 공백 구분)
    if (deco_len > 0) {
        const deco_indices = self.ast.extra_data.items[deco_start .. deco_start + deco_len];
        for (deco_indices) |raw_idx| {
            try self.emitNode(@fromBackingInt(@intCast(raw_idx)));
            try self.writeByte(' ');
        }
    }

    try self.write("class");
    // var X = class { ... } 으로 변환 시 inner name 은 emit 안 함 (anonymous expression).
    // .name 프로퍼티는 spec 의 NamedEvaluation 으로 외부 var 이름 ("X") 으로 fallback.
    if (!name.isNone() and !convert_to_var_class_expr) {
        try self.writeByte(' ');
        try self.emitNode(name);
    }
    if (!super_class.isNone()) {
        try self.write(" extends ");
        // extends 절은 LeftHandSideExpression 만 허용 → .postfix(esbuild LNew-1)로 emit해
        // yield/conditional/logical/sequence 등 그 아래 결합강도는 괄호로 감싼다
        // (`class C extends (yield 0)`, `extends (a?B:C)`). member/call/new 는 그대로.
        try self.emitExpr(super_class, .postfix, .{});
    }
    // Set after `extends` and decorators: classes nested there come first.
    if (self.options.keep_names_static_block) self.pending_class_static_name = keep_name;
    try emitNestedExecutionBody(self, body);

    if (convert_to_assign or convert_to_var_class_expr) {
        try self.writeByte(';');
    }

    // Without static blocks a renamed declaration is named right after it
    // (an expression is wrapped by emitExpr instead).
    if (keep_name != null and !self.options.keep_names_static_block and
        node.tag == .class_declaration and !name.isNone())
    {
        try self.writeSpace();
        try keep_names.emitNameStatement(self, name, keep_name.?);
    }
}

pub fn emitClassBody(self: anytype, node: Node) !void {
    try statement_emit.emitBracedList(self, node);
}

// static_block: unary = { operand = body(block_statement) }
//
// **항상 AST 로 출력한다** (#4468). 예전엔 파서 원본 노드(span != 0)를 non-minify
// 경로에서 `writeNodeSpan` 으로 **소스 원문 복사**했는데, 그러면 AST 에 가해진 변형이
// static block 안에서만 통째로 유실된다:
//
//   - 번들 deconflict rename: `class Node` → `Node$1` 로 바뀌어도 블록 안의 자기참조
//     `new Node(...)` 는 옛 이름으로 남는다. 번들에 `Node` 선언이 없으므로 그 참조는
//     **전역 바인딩을 탈취**한다 — 브라우저에서 `new Node()` 는 DOM `Node` 를 잡아
//     `TypeError: Illegal constructor` 로 죽는다 (monaco-editor 가 이 패턴을 쓴다).
//   - `--define` 치환: `static { this.m = __MODE__; }` 의 `__MODE__` 가 그대로 남아
//     런타임 ReferenceError.
//   - 그 밖의 모든 transform(TS strip, JSX, 다운레벨)도 동일하게 무시된다.
//
// minify 경로가 이미 AST 로 출력하고 있었고 그쪽은 정상이었다 — 즉 AST 출력은 이미
// 검증된 경로다. 소스 복사는 원본 공백/주석을 보존하는 것 외에 이점이 없다.
pub fn emitStaticBlock(self: anytype, node: Node) !void {
    const saved_module_await = self.options.module_await_as_yield;
    self.options.module_await_as_yield = false;
    defer self.options.module_await_as_yield = saved_module_await;
    try self.addSourceMapping(node.span);
    try self.write("static");
    try self.writeSpace();
    try emitNestedExecutionBody(self, node.data.unary.operand);
}

/// `module() {}` 의 `module` 은 이름일 뿐이다. 노드는 변수를 읽는 것과 같은 태그라서, `emitNode` 는 래퍼의
/// 짧은 매개변수 이름이나 `void 0` 을 쓴다.
fn emitMemberKey(self: anytype, key: NodeIndex) !void {
    if (key.isNone()) return;
    const node = self.ast.getNode(key);
    if (node.tag != .identifier_reference) return self.emitNode(key);
    if (node.span.start & ast_mod.Ast.STRING_TABLE_BIT == 0) try statement_emit.emitComments(self, node.span.start);
    try self.addSourceMapping(node.span);
    try self.writeIdentifierSpan(node.data.string_ref);
}

pub fn emitMethodDef(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    const e = node.data.extra;
    const extras = self.ast.extra_data.items[e .. e + 6];
    const key: NodeIndex = @fromBackingInt(@intCast(extras[ast_mod.MethodExtra.key]));
    const params_list = self.ast.functionParamsList(node);
    const params_start = params_list.start;
    const params_len = params_list.len;
    const body: NodeIndex = @fromBackingInt(@intCast(extras[ast_mod.MethodExtra.body]));
    const flags = extras[ast_mod.MethodExtra.flags];
    const deco_start = extras[ast_mod.MethodExtra.deco_start];
    const deco_len = extras[ast_mod.MethodExtra.deco_len];

    // function map: ClassName#method / ClassName.method / get__name / set__name
    if (self.fn_map_builder != null) {
        const method_name = try debug_metadata.resolveMethodName(self, key, flags);
        defer self.allocator.free(method_name);
        try debug_metadata.fnMapEnter(self, method_name);
    }
    defer if (self.fn_map_builder != null) {
        debug_metadata.fnMapExit(self) catch {}; // defer는 오류 전파 불가 — OOM 시 상위 emit이 이미 실패했으므로 무시
    };

    try emitMemberDecorators(self, deco_start, deco_len);

    if (flags & ast_mod.MethodFlags.is_static != 0) try self.write("static ");
    if (flags & ast_mod.MethodFlags.is_async != 0) try self.write("async ");
    if (flags & ast_mod.MethodFlags.is_getter != 0) {
        try self.write("get ");
    } else if (flags & ast_mod.MethodFlags.is_setter != 0) {
        try self.write("set ");
    }
    if (flags & ast_mod.MethodFlags.is_generator != 0) try self.writeByte('*');

    try emitMemberKey(self, key);
    try self.writeByte('(');
    const saved_module_await = self.options.module_await_as_yield;
    self.options.module_await_as_yield = false;
    defer self.options.module_await_as_yield = saved_module_await;
    try self.emitNodeList(params_start, params_len, ",");
    try self.writeByte(')');
    try emitNestedExecutionBody(self, body);
}

pub fn emitPropertyDef(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    const e = node.data.extra;
    const extras = self.ast.extra_data.items[e .. e + 5];
    const key: NodeIndex = @fromBackingInt(@intCast(extras[ast_mod.PropertyExtra.key]));
    const value: NodeIndex = @fromBackingInt(@intCast(extras[ast_mod.PropertyExtra.init]));
    const flags = extras[ast_mod.PropertyExtra.flags];
    const deco_start = extras[ast_mod.PropertyExtra.deco_start];
    const deco_len = extras[ast_mod.PropertyExtra.deco_len];

    try emitMemberDecorators(self, deco_start, deco_len);

    if (flags & ast_mod.PropertyFlags.is_static != 0) try self.write("static ");
    try emitMemberKey(self, key);
    if (!value.isNone()) {
        const saved_module_await = self.options.module_await_as_yield;
        self.options.module_await_as_yield = false;
        defer self.options.module_await_as_yield = saved_module_await;
        try self.writeSpace();
        try self.writeByte('=');
        try self.writeSpace();
        // init level = .comma (esbuild class field init = LComma): 최상위 sequence
        // (`f = (a,b)`)가 괄호로 감싸진다 — class field init 은 AssignmentExpression 이라
        // 콤마를 직접 못 받는다(`f = a,b` 는 SyntaxError).
        // contextual name: class property = function-like → key 이름 사용
        if (self.fn_map_builder != null and self.isFunctionLike(value)) {
            const saved = self.pending_fn_name;
            self.pending_fn_name = try self.ast.staticKeyName(self.allocator, key);
            defer {
                if (self.pending_fn_name) |s| self.allocator.free(s);
                self.pending_fn_name = saved;
            }
            try self.emitExpr(value, .comma, .{});
        } else {
            try self.emitExpr(value, .comma, .{});
        }
    }
    try self.writeByte(';');
}

pub fn emitDecorator(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    try self.writeByte('@');
    try self.emitNode(node.data.unary.operand);
}

/// decorator 리스트 출력 (member decorator 공용 헬퍼).
/// deco_len > 0이면 각 decorator를 출력 후 줄바꿈 + 들여쓰기.
fn emitMemberDecorators(self: anytype, deco_start: u32, deco_len: u32) !void {
    if (deco_len == 0) return;
    const deco_indices = self.ast.extra_data.items[deco_start .. deco_start + deco_len];
    for (deco_indices) |raw_idx| {
        try self.emitNode(@fromBackingInt(@intCast(raw_idx)));
        try self.writeByte('\n');
        try self.writeIndent();
    }
}

pub fn emitAccessorProp(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    const e = node.data.extra;
    const extras = self.ast.extra_data.items[e .. e + 5];
    const key: NodeIndex = @fromBackingInt(@intCast(extras[ast_mod.PropertyExtra.key]));
    const value: NodeIndex = @fromBackingInt(@intCast(extras[ast_mod.PropertyExtra.init]));
    const flags = extras[ast_mod.PropertyExtra.flags];
    const deco_start = extras[ast_mod.PropertyExtra.deco_start];
    const deco_len = extras[ast_mod.PropertyExtra.deco_len];

    try emitMemberDecorators(self, deco_start, deco_len);

    if (flags & ast_mod.PropertyFlags.is_static != 0) try self.write("static ");
    try self.write("accessor ");
    try emitMemberKey(self, key);
    if (!value.isNone()) {
        const saved_module_await = self.options.module_await_as_yield;
        self.options.module_await_as_yield = false;
        defer self.options.module_await_as_yield = saved_module_await;
        try self.writeSpace();
        try self.writeByte('=');
        try self.writeSpace();
        // init level = .comma: 최상위 sequence 가 콤마 구분과 안 섞이게 (위 emitPropertyDef 참조).
        try self.emitExpr(value, .comma, .{});
    }
    try self.writeByte(';');
}
