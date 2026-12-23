//! AST scan helpers for ES2015 generator lowering.

const std = @import("std");
const ast_mod = @import("../../parser/ast.zig");
const Scanner = @import("../../lexer/scanner.zig").Scanner;
const NodeIndex = ast_mod.NodeIndex;

fn pushNode(self: anytype, stack: *std.ArrayList(NodeIndex), child: NodeIndex) bool {
    stack.append(self.allocator, child) catch return false;
    return true;
}

fn createsFunctionVariable(self: anytype, declaration: NodeIndex) bool {
    const name = self.ast.readExtraNode(self.ast.getNode(declaration).data.extra, ast_mod.FunctionExtra.name);
    if (name.isNone() or self.getSymbolIdAt(name) == null) return false;
    const symbols = if (self.semantic_editor) |*editor| editor.symbols.items else self.symbols;
    const role = @import("../../semantic/annex_b_function.zig").forDeclaration(self.ast, self.symbol_ids.items, symbols, declaration) catch return false;
    return role != null;
}

/// AST 서브트리에 yield_expression 또는 generator labeled jump가 있는지 체크.
///
/// 명시 stack DFS — recursive 였을 때 deep AST 에서 stack overflow 위험. children
/// enumeration 은 기존 switch 구조 그대로 유지 (behavior 100% 보존). short-circuit
/// `or` 는 children 을 모두 push 한 뒤 다음 iteration 에서 자연 종료.
///
/// OOM 시 보수적으로 true 반환 — state machine 변환을 안 하는 것보다 하는 게 안전
/// (호출부가 더 보수적 변환 path 선택).
pub fn containsYield(self: anytype, root_idx: NodeIndex) bool {
    if (root_idx.isNone()) return false;
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    stack.append(self.allocator, root_idx) catch return true;

    while (stack.items.len > 0) {
        const idx = stack.pop() orelse break;
        if (idx.isNone()) continue;
        const node = self.ast.getNode(idx);

        if (node.tag == .yield_expression or node.tag == .await_expression) return true;
        // `await using` 은 낮추면 finally 에 `await __callDispose(…)` 가 생긴다 — 원본엔
        // await 가 없어도 상태 기계가 수집해야 한다(안 하면 raw await 가 남는다, #4730).
        if (node.tag == .variable_declaration and self.options.unsupported.using and
            self.ast.hasExtra(node.data.extra, 3) and self.ast.variableDeclarationKind(node) == .await_using) return true;
        if (node.tag == .for_await_of_statement and self.options.unsupported.needsForAwaitOfDownlevel()) return true;
        if (node.tag == .break_statement or node.tag == .continue_statement) {
            if (node.data.unary.operand.isNone()) {
                if (self.generator_label_stack.items.len > 0) return true;
            } else if (self.generator_label_stack.items.len > 0) {
                const label_node = self.ast.getNode(node.data.unary.operand);
                const label_text = self.ast.getText(label_node.span);
                for (self.generator_label_stack.items) |entry| {
                    if (Scanner.identifierNamesEqual(entry.name, label_text)) return true;
                }
            }
        }
        // A block function that also creates a `var` must be stored in the
        // wrapper: a statement kept whole would lose it after the next state.
        if (node.tag == .function_declaration and createsFunctionVariable(self, idx)) return true;
        // function/arrow 경계: nested generator/arrow 의 yield 는 다른 스코프
        if (node.tag == .function_declaration or node.tag == .function_expression or
            node.tag == .arrow_function_expression) continue;

        switch (node.tag) {
            .block_statement,
            .function_body,
            .array_expression,
            .object_expression,
            .array_pattern,
            .object_pattern,
            .array_assignment_target,
            .object_assignment_target,
            .sequence_expression,
            .template_literal,
            .formal_parameters,
            .class_body,
            .jsx_fragment,
            => {
                const members = self.ast.extra_data.items[node.data.list.start .. node.data.list.start + node.data.list.len];
                for (members) |raw_idx| {
                    if (!pushNode(self, &stack, @fromBackingInt(@intCast(raw_idx)))) return true;
                }
            },
            .expression_statement,
            .return_statement,
            .throw_statement,
            .spread_element,
            .rest_element,
            .binding_rest_element,
            .assignment_target_rest,
            // ⚠️ computed key 는 `computed_property_key` 래퍼에 싸여 있다. 여기 없으면
            // `{ [yield 1]: 2 }` / `class { [yield k]() {} }` 의 yield 를 못 보고,
            // 추출이 시작되지 않아 raw `yield` 가 남아 **산출물이 파싱조차 안 된다**. (#4721)
            .computed_property_key,
            .chain_expression,
            .parenthesized_expression,
            .ts_as_expression,
            .ts_satisfies_expression,
            .ts_non_null_expression,
            .ts_type_assertion,
            .ts_instantiation_expression,
            .flow_as_expression,
            .flow_type_cast_expression,
            .jsx_expression_container,
            .jsx_spread_attribute,
            .jsx_spread_child,
            => {
                if (!pushNode(self, &stack, node.data.unary.operand)) return true;
            },
            .jsx_attribute => {
                if (!pushNode(self, &stack, node.data.binary.right)) return true;
            },
            .jsx_element => {
                // extra = [tag, attrs_start, attrs_len, children_start, children_len]
                const extras = self.ast.extra_data.items;
                const e = node.data.extra;
                if (e + 4 >= extras.len) continue;
                for ([_]u32{ 1, 3 }) |slot| {
                    const items = extras[extras[e + slot] .. extras[e + slot] + extras[e + slot + 1]];
                    for (items) |raw_idx| {
                        if (!pushNode(self, &stack, @fromBackingInt(@intCast(raw_idx)))) return true;
                    }
                }
            },
            .unary_expression, .update_expression => {
                const extras = self.ast.extra_data.items;
                const e = node.data.extra;
                if (e >= extras.len) continue;
                if (!pushNode(self, &stack, @fromBackingInt(@intCast(extras[e])))) return true;
            },
            .assignment_expression,
            .assignment_pattern,
            .assignment_target_with_default,
            .binding_property,
            .assignment_target_property_identifier,
            .assignment_target_property_property,
            .import_expression,
            .binary_expression,
            .logical_expression,
            .object_property,
            => {
                if (!pushNode(self, &stack, node.data.binary.left)) return true;
                if (!pushNode(self, &stack, node.data.binary.right)) return true;
            },
            .static_member_expression,
            .computed_member_expression,
            .private_field_expression,
            .tagged_template_expression,
            => {
                const extras = self.ast.extra_data.items;
                const e = node.data.extra;
                if (!pushNode(self, &stack, @fromBackingInt(@intCast(extras[e])))) return true;
                if (!pushNode(self, &stack, @fromBackingInt(@intCast(extras[e + 1])))) return true;
            },
            .conditional_expression,
            .if_statement,
            .for_in_statement,
            .for_of_statement,
            .for_await_of_statement,
            .try_statement,
            => {
                if (!pushNode(self, &stack, node.data.ternary.a)) return true;
                if (!pushNode(self, &stack, node.data.ternary.b)) return true;
                if (!pushNode(self, &stack, node.data.ternary.c)) return true;
            },
            .catch_clause,
            .while_statement,
            .do_while_statement,
            .labeled_statement,
            => {
                if (!pushNode(self, &stack, node.data.binary.left)) return true;
                if (!pushNode(self, &stack, node.data.binary.right)) return true;
            },
            .class_expression, .class_declaration => {
                // 클래스 **헤더**(extends 식 · computed 키)는 둘러싼 generator 의 문맥에서
                // 평가되므로 yield 가 올 수 있다. 메서드 본문·필드 초기화는 별도 스코프라
                // 여기서 내려가지 않는다(멤버는 key 만 push). (#4723)
                const extras = self.ast.extra_data.items;
                const e = node.data.extra;
                if (e + 2 >= extras.len) continue;
                if (!pushNode(self, &stack, @fromBackingInt(@intCast(extras[e + 1])))) return true; // super
                if (!pushNode(self, &stack, @fromBackingInt(@intCast(extras[e + 2])))) return true; // body
            },
            .method_definition, .property_definition, .accessor_property => {
                const extras = self.ast.extra_data.items;
                const e = node.data.extra;
                if (e >= extras.len) continue;
                if (!pushNode(self, &stack, @fromBackingInt(@intCast(extras[e])))) return true; // key
            },
            .for_statement => {
                // init/test/update 도 봐야 한다 — 헤더에만 yield 가 있으면 루프가
                // 상태 기계를 아예 안 타고 raw `yield` 가 남는다. (#4721)
                const extras = self.ast.extra_data.items;
                const e = node.data.extra;
                if (e + 3 >= extras.len) continue;
                for (0..4) |slot| {
                    if (!pushNode(self, &stack, @fromBackingInt(@intCast(extras[e + slot])))) return true;
                }
            },
            .switch_statement => {
                const e = node.data.extra;
                const extras = self.ast.extra_data.items;
                if (e + 2 >= extras.len) continue;
                if (!pushNode(self, &stack, @fromBackingInt(extras[e]))) return true;
                const start = extras[e + 1];
                const len = extras[e + 2];
                for (extras[start .. start + len]) |raw| {
                    if (!pushNode(self, &stack, @fromBackingInt(raw))) return true;
                }
            },
            .variable_declaration => {
                // extra = [_, list_start, list_len]
                const extras = self.ast.extra_data.items;
                const e = node.data.extra;
                if (e + 2 >= extras.len) continue;
                const list_start = extras[e + 1];
                const list_len = extras[e + 2];
                const items = extras[list_start .. list_start + list_len];
                for (items) |raw_idx| {
                    if (!pushNode(self, &stack, @fromBackingInt(@intCast(raw_idx)))) return true;
                }
            },
            .switch_case => {
                // Case tests are arbitrary expressions evaluated in the enclosing function.
                const extras = self.ast.extra_data.items;
                const e = node.data.extra;
                if (e + 2 >= extras.len) continue;
                if (!pushNode(self, &stack, @fromBackingInt(extras[e]))) return true;
                const stmts_start = extras[e + 1];
                const stmts_len = extras[e + 2];
                const stmts = extras[stmts_start .. stmts_start + stmts_len];
                for (stmts) |raw_idx| {
                    if (!pushNode(self, &stack, @fromBackingInt(@intCast(raw_idx)))) return true;
                }
            },
            .call_expression, .new_expression => {
                // extra = [callee, args_start, args_len, flags]
                const extras = self.ast.extra_data.items;
                const e = node.data.extra;
                if (e + 2 >= extras.len) continue;
                if (!pushNode(self, &stack, @fromBackingInt(@intCast(extras[e])))) return true;
                const args_start = extras[e + 1];
                const args_len = extras[e + 2];
                const args = extras[args_start .. args_start + args_len];
                for (args) |raw_idx| {
                    if (!pushNode(self, &stack, @fromBackingInt(@intCast(raw_idx)))) return true;
                }
            },
            .variable_declarator => {
                const extras = self.ast.extra_data.items;
                const e = node.data.extra;
                if (e + 2 >= extras.len) continue;
                // Pattern defaults and computed keys execute in this function,
                // after the initializer and before subsequent declarators.
                if (!pushNode(self, &stack, @fromBackingInt(extras[e]))) return true; // binding
                if (!pushNode(self, &stack, @fromBackingInt(@intCast(extras[e + 2])))) return true; // init
            },
            else => {},
        }
    }
    return false;
}

/// async/generator state-machine 의 fast-path skip 여부 단일 진입점.
/// `yield` 가 있으면 lowering 필수이고, sync `return` 도 `[2, value]`
/// instruction 으로 변환해야 하므로 마찬가지. statement sub-tree 에 대한
/// 새 fast-path 분기를 추가할 때 이 helper 를 사용하면 `containsYield` +
/// `containsReturn` 둘 다 검사하는 invariant 가 누락되지 않는다.
///
/// 호출처는 모두 statement (블록/loop body, try/catch/finally body 등) 에
/// 한정. expression sub-tree (loop condition, if test 등) 에는 `return` 이
/// 문법상 들어갈 수 없으므로 `containsYield` 만 사용한다.
///
/// 회귀 배경: PR #3141 의 `205d4e4e` (try) + `d61f861a` (switch/for/while/
/// do-while/for-of) 가 같은 invariant (`containsYield` 와 함께 `containsReturn`
/// 도 검사) 의 statement-type 별 누락을 두 라운드로 발견한 사례.
pub fn hasYieldOrReturn(self: anytype, root_idx: NodeIndex) bool {
    return containsYield(self, root_idx) or containsReturn(self, root_idx);
}

/// AST 서브트리에 return_statement가 있는지 체크.
/// generator 내 if body에서 return이 있으면 collectOperations로 처리해야
/// return [2]로 변환됨.
///
/// 명시 stack DFS — recursive 였을 때 deep AST 에서 stack overflow 위험.
/// containsYield (#2803) 와 동일 변환 패턴. behavior 100% 보존.
pub fn containsReturn(self: anytype, root_idx: NodeIndex) bool {
    if (root_idx.isNone()) return false;
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    stack.append(self.allocator, root_idx) catch return true;

    while (stack.items.len > 0) {
        const idx = stack.pop() orelse break;
        if (idx.isNone()) continue;
        const node = self.ast.getNode(idx);

        if (node.tag == .return_statement) return true;
        // function/arrow 경계: nested 함수의 return 은 다른 스코프
        if (node.tag == .function_declaration or node.tag == .function_expression or
            node.tag == .arrow_function_expression) continue;

        switch (node.tag) {
            .block_statement, .function_body => {
                const members = self.ast.extra_data.items[node.data.list.start .. node.data.list.start + node.data.list.len];
                for (members) |raw_idx| {
                    if (!pushNode(self, &stack, @fromBackingInt(@intCast(raw_idx)))) return true;
                }
            },
            .if_statement, .for_in_statement, .for_of_statement, .for_await_of_statement => {
                if (!pushNode(self, &stack, node.data.ternary.b)) return true;
                if (!pushNode(self, &stack, node.data.ternary.c)) return true;
            },
            .while_statement, .do_while_statement, .labeled_statement => {
                if (!pushNode(self, &stack, node.data.binary.right)) return true;
            },
            .for_statement => {
                const extras = self.ast.extra_data.items;
                const e = node.data.extra;
                if (e + 3 >= extras.len) continue;
                if (!pushNode(self, &stack, @fromBackingInt(@intCast(extras[e + 3])))) return true;
            },
            .switch_statement => {
                const extras = self.ast.extra_data.items;
                const e = node.data.extra;
                if (e + 2 >= extras.len) continue;
                const cases_start = extras[e + 1];
                const cases_len = extras[e + 2];
                const cases = extras[cases_start .. cases_start + cases_len];
                for (cases) |raw_idx| {
                    if (!pushNode(self, &stack, @fromBackingInt(@intCast(raw_idx)))) return true;
                }
            },
            .switch_case => {
                const extras = self.ast.extra_data.items;
                const e = node.data.extra;
                if (e + 2 >= extras.len) continue;
                const stmts_start = extras[e + 1];
                const stmts_len = extras[e + 2];
                const stmts = extras[stmts_start .. stmts_start + stmts_len];
                for (stmts) |raw_idx| {
                    if (!pushNode(self, &stack, @fromBackingInt(@intCast(raw_idx)))) return true;
                }
            },
            .try_statement => {
                if (!pushNode(self, &stack, node.data.ternary.a)) return true;
                if (!pushNode(self, &stack, node.data.ternary.b)) return true;
                if (!pushNode(self, &stack, node.data.ternary.c)) return true;
            },
            .catch_clause => {
                if (!pushNode(self, &stack, node.data.binary.right)) return true;
            },
            else => {},
        }
    }
    return false;
}
