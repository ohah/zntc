//! ES2015 다운레벨링: spread element
//!
//! --target < es2015 일 때 활성화.
//!
//! 함수 호출 spread:
//!   f(...arr)         → f.apply(void 0, arr)
//!   f(a, ...arr)      → f.apply(void 0, [a].concat(arr))
//!   obj.f(...arr)     → obj.f.apply(obj, arr)
//!   obj.f(a, ...arr)  → obj.f.apply(obj, [a].concat(arr))
//!
//! 배열 spread:
//!   [...arr]          → [].concat(arr)
//!   [...arr, x]       → [].concat(arr, [x])
//!   [a, ...arr]       → [a].concat(arr)
//!
//! 스펙:
//! - https://tc39.es/ecma262/#sec-argument-lists (ES2015, spread)
//!
//! 참고:
//! - SWC: crates/swc_ecma_compat_es2015/src/spread.rs (~545줄)

const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const ast_mod = @import("../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const Tag = Node.Tag;
const token_mod = @import("../lexer/token.zig");
const Span = token_mod.Span;
const es_helpers = @import("es_helpers.zig");

pub fn ES2015Spread(comptime Transformer: type) type {
    return struct {
        /// call_expression의 인자에 spread가 있는지 확인.
        pub fn hasSpreadArg(self: *const Transformer, node: Node) bool {
            const extras = self.ast.extra_data.items;
            const e = node.data.extra;
            if (e + 3 >= extras.len) return false;
            const args_start = extras[e + 1];
            const args_len = extras[e + 2];
            const args = extras[args_start .. args_start + args_len];
            for (args) |raw_idx| {
                const arg = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
                if (arg.tag == .spread_element) return true;
            }
            return false;
        }

        /// call_expression의 spread를 .apply()로 변환.
        ///
        /// f(...arr)       → f.apply(void 0, arr)
        /// f(a, ...arr)    → f.apply(void 0, [a].concat(arr))
        /// obj.f(...arr)   → obj.f.apply(obj, arr)
        pub fn lowerSpreadCall(self: *Transformer, node: Node) Transformer.Error!NodeIndex {
            return lowerSpreadCallImpl(self, node, false, 0);
        }

        /// Lower a generated call whose callee and leading arguments already
        /// carry their exact semantic edits. JSX uses this for factory calls
        /// built after ordinary node dispatch; only the child arguments still
        /// need visiting by the spread lowerer.
        pub fn lowerSpreadCallWithPrevisitedArgs(
            self: *Transformer,
            node: Node,
            previsited_prefix_len: u32,
        ) Transformer.Error!NodeIndex {
            return lowerSpreadCallImpl(self, node, true, previsited_prefix_len);
        }

        fn lowerSpreadCallImpl(
            self: *Transformer,
            node: Node,
            callee_previsited: bool,
            previsited_prefix_len: u32,
        ) Transformer.Error!NodeIndex {
            const e = node.data.extra;
            const span = node.span;

            // extra_data에서 인덱스만 미리 읽기 (visitNode 전에)
            const callee_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
            const args_start = self.ast.extra_data.items[e + 1];
            const args_len = self.ast.extra_data.items[e + 2];

            std.debug.assert(previsited_prefix_len <= args_len);
            const new_callee = if (callee_previsited) callee_idx else try self.visitNode(callee_idx);

            // this context: obj.f(...) → obj.f.apply(obj, ...)
            // 단순 f(...) → f.apply(void 0, ...)
            const new_callee_node = self.ast.getNode(new_callee);
            const is_member = new_callee_node.tag == .static_member_expression or
                new_callee_node.tag == .computed_member_expression;

            const this_arg = if (is_member) blk: {
                // Already-visited receiver from new_callee. A simple identifier
                // needs a distinct AST reference; an effectful receiver must
                // be captured so `.apply` does not evaluate it a second time.
                const obj_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[new_callee_node.data.extra]));
                if (es_helpers.isSimpleIdentifier(self, obj_idx)) {
                    const receiver_ref = try es_helpers.cloneNode(self, obj_idx);
                    try self.duplicateUserReference(obj_idx, receiver_ref);
                    break :blk receiver_ref;
                }

                const receiver_capture = try es_helpers.captureToTempWithIdentity(self, obj_idx, span);
                self.ast.extra_data.items[new_callee_node.data.extra] = @backingInt(receiver_capture.paren_assign);
                const receiver_ref = try es_helpers.makeTempVarRef(self, receiver_capture.span, span);
                if (receiver_capture.symbol_id) |symbol_id| {
                    try self.addSyntheticRefInScope(receiver_ref, symbol_id, receiver_capture.reference_scope, .{ .read = true });
                } else {
                    const producer_id = receiver_capture.temp_producer_id orelse
                        return giveUp(self, "spread receiver temp has no allocator producer identity", .{});
                    const assignment = self.ast.getNode(receiver_capture.paren_assign);
                    try self.trackCapturedTempReference(
                        producer_id,
                        receiver_capture.span,
                        assignment.data.binary.left,
                        self.current_scope,
                        .{ .write = true },
                    );
                    try self.trackCapturedTempReference(
                        producer_id,
                        receiver_capture.span,
                        receiver_ref,
                        self.current_scope,
                        .{ .read = true },
                    );
                }
                break :blk receiver_ref;
            } else try es_helpers.makeVoidZero(self, span);

            // args를 하나의 배열로 조합
            const combined_args = try buildSpreadArgs(self, args_start, args_len, span, previsited_prefix_len);

            // callee.apply(this, args)
            const apply_prop = try es_helpers.makePropertyName(self, "apply");
            const member_extra = try self.ast.addExtras(&.{
                @backingInt(new_callee), @backingInt(apply_prop), 0,
            });
            const apply_member = try self.ast.addNode(.{
                .tag = .static_member_expression,
                .span = span,
                .data = .{ .extra = member_extra },
            });

            const call_args = try self.ast.addNodeList(&.{ this_arg, combined_args });
            const call_extra = try self.ast.addExtras(&.{
                @backingInt(apply_member),
                call_args.start,
                call_args.len,
                0,
            });
            return self.ast.addNode(.{
                .tag = .call_expression,
                .span = span,
                .data = .{ .extra = call_extra },
            });
        }

        /// new Foo(...args) → new (Foo.bind.apply(Foo, [null].concat(args)))()
        pub fn lowerSpreadNew(self: *Transformer, node: Node) Transformer.Error!NodeIndex {
            return lowerSpreadNewImpl(self, node, false);
        }

        pub fn lowerSpreadNewWithPrevisitedArgs(self: *Transformer, node: Node) Transformer.Error!NodeIndex {
            return lowerSpreadNewImpl(self, node, true);
        }

        fn lowerSpreadNewImpl(self: *Transformer, node: Node, previsited: bool) Transformer.Error!NodeIndex {
            const e = node.data.extra;
            const span = node.span;

            // extra_data에서 인덱스만 미리 읽기 (visitNode 전에)
            const callee_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
            const args_start = self.ast.extra_data.items[e + 1];
            const args_len = self.ast.extra_data.items[e + 2];

            const new_callee = if (previsited) callee_idx else try self.visitNode(callee_idx);

            // callee 는 **두 번** 필요하다 — `X.bind` 의 수신자, 그리고 `apply` 의 첫 인자.
            // 단순 식별자면 부작용이 없어 복제로 충분하지만(`Foo.bind.apply(Foo, ...)`),
            // member(`a.b`)·tagged template(`` tag`x` ``)·중첩 new 같은 callee 는 두 번
            // 평가하면 안 되므로 temp 에 담는다 — `(_a = a.b).bind.apply(_a, ...)` (TS 동형).
            // 예전엔 callee 를 identifier 로 가정하고 `string_ref` 를 그대로 읽어 재구성해서,
            // 그 외 callee 는 `extra` 인덱스를 span 으로 오독해 컴파일러가 죽었다
            // (`new a.b(...args)` --target=es5 crash). #4500 의 파서 수정으로
            // `` new tag`x`(...args) `` / `new new A().b(...args)` 도 이 경로로 들어온다.
            const bind_target: NodeIndex, const this_arg: NodeIndex =
                if (es_helpers.isSimpleIdentifier(self, new_callee)) blk: {
                    const this_ref = try es_helpers.cloneNode(self, new_callee);
                    try self.duplicateUserReference(new_callee, this_ref);
                    break :blk .{ new_callee, this_ref };
                } else blk: {
                    const cap = try es_helpers.captureToTempWithIdentity(self, new_callee, span);
                    const assignment = self.ast.getNode(cap.paren_assign);
                    std.debug.assert(assignment.tag == .assignment_expression);
                    const ref = try es_helpers.makeTempVarRef(self, cap.span, span);
                    if (cap.symbol_id) |symbol_id| {
                        try self.addSyntheticRefInScope(ref, symbol_id, cap.reference_scope, .{ .read = true });
                    } else {
                        const producer_id = cap.temp_producer_id orelse
                            return giveUp(self, "spread constructor temp has no allocator producer identity", .{});
                        try self.trackCapturedTempReference(
                            producer_id,
                            cap.span,
                            assignment.data.binary.left,
                            self.current_scope,
                            .{ .write = true },
                        );
                        try self.trackCapturedTempReference(
                            producer_id,
                            cap.span,
                            ref,
                            self.current_scope,
                            .{ .read = true },
                        );
                    }
                    break :blk .{ cap.paren_assign, ref };
                };

            // [null].concat(args) — null을 첫 인자로 추가 (bind의 this)
            const null_span = try self.ast.addString("null");
            const null_node = try self.ast.addNode(.{
                .tag = .null_literal,
                .span = null_span,
                .data = .{ .none = 0 },
            });
            const null_arr_list = try self.ast.addNodeList(&.{null_node});
            const null_arr = try self.ast.addNode(.{
                .tag = .array_expression,
                .span = span,
                .data = .{ .list = null_arr_list },
            });

            // args 조합
            const combined_args = try buildSpreadArgs(self, args_start, args_len, span, if (previsited) args_len else 0);

            // [null].concat(combined_args)
            const concat_prop = try es_helpers.makePropertyName(self, "concat");
            const concat_me = try self.ast.addExtras(&.{
                @backingInt(null_arr), @backingInt(concat_prop), 0,
            });
            const concat_member = try self.ast.addNode(.{
                .tag = .static_member_expression,
                .span = span,
                .data = .{ .extra = concat_me },
            });
            const concat_call_args = try self.ast.addNodeList(&.{combined_args});
            const concat_call_extra = try self.ast.addExtras(&.{
                @backingInt(concat_member), concat_call_args.start, concat_call_args.len, 0,
            });
            const null_concat = try self.ast.addNode(.{
                .tag = .call_expression,
                .span = span,
                .data = .{ .extra = concat_call_extra },
            });

            // Foo.bind
            const bind_prop = try es_helpers.makePropertyName(self, "bind");
            const bind_me = try self.ast.addExtras(&.{
                @backingInt(bind_target), @backingInt(bind_prop), 0,
            });
            const bind_member = try self.ast.addNode(.{
                .tag = .static_member_expression,
                .span = span,
                .data = .{ .extra = bind_me },
            });

            // Foo.bind.apply
            const apply_prop = try es_helpers.makePropertyName(self, "apply");
            const apply_me = try self.ast.addExtras(&.{
                @backingInt(bind_member), @backingInt(apply_prop), 0,
            });
            const apply_member = try self.ast.addNode(.{
                .tag = .static_member_expression,
                .span = span,
                .data = .{ .extra = apply_me },
            });

            // Foo.bind.apply(Foo, [null].concat(args))
            const apply_args = try self.ast.addNodeList(&.{ this_arg, null_concat });
            const apply_extra = try self.ast.addExtras(&.{
                @backingInt(apply_member), apply_args.start, apply_args.len, 0,
            });
            const bind_apply_call = try self.ast.addNode(.{
                .tag = .call_expression,
                .span = span,
                .data = .{ .extra = apply_extra },
            });

            // new (Foo.bind.apply(Foo, [null].concat(args)))()
            // bind.apply() 호출을 괄호로 감싸야 new 연산자가 올바르게 적용됨.
            // 괄호 없으면: new Foo.bind.apply(...)() → new (Foo.bind).apply(...)()
            const paren_callee = try self.ast.addNode(.{
                .tag = .parenthesized_expression,
                .span = span,
                .data = .{ .unary = .{ .operand = bind_apply_call, .flags = 0 } },
            });
            const empty_new_args = try self.ast.addNodeList(&.{});
            const new_extra = try self.ast.addExtras(&.{
                @backingInt(paren_callee), empty_new_args.start, empty_new_args.len, 0,
            });
            return self.ast.addNode(.{
                .tag = .new_expression,
                .span = span,
                .data = .{ .extra = new_extra },
            });
        }

        /// array_expression에 spread가 있는지 확인.
        pub fn hasSpreadInArray(self: *const Transformer, node: Node) bool {
            const members = self.ast.extra_data.items[node.data.list.start .. node.data.list.start + node.data.list.len];
            for (members) |raw_idx| {
                const elem = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
                if (elem.tag == .spread_element) return true;
            }
            return false;
        }

        /// array spread를 [].concat()으로 변환.
        /// [...arr, x] → [].concat(arr, [x])
        pub fn lowerSpreadArray(self: *Transformer, node: Node) Transformer.Error!NodeIndex {
            return lowerSpreadArrayImpl(self, node, false);
        }

        pub fn lowerSpreadArrayWithPrevisitedChildren(self: *Transformer, node: Node) Transformer.Error!NodeIndex {
            return lowerSpreadArrayImpl(self, node, true);
        }

        fn lowerSpreadArrayImpl(self: *Transformer, node: Node, previsited: bool) Transformer.Error!NodeIndex {
            const span = node.span;
            const members_start = node.data.list.start;
            const members_len = node.data.list.len;

            // 그룹 분리: spread가 아닌 연속 요소를 배열로, spread는 값만 추출
            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);

            var non_spread_top = self.scratch.items.len;

            // visitNode가 AST를 변형하므로 인덱스 루프 사용
            var i_loop: u32 = 0;
            while (i_loop < members_len) : (i_loop += 1) {
                const raw_idx = self.ast.extra_data.items[members_start + i_loop];
                const elem = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
                if (elem.tag == .spread_element) {
                    // 이전 non-spread 그룹을 배열로 flush
                    if (self.scratch.items.len > non_spread_top) {
                        const group_list = try self.ast.addNodeList(self.scratch.items[non_spread_top..]);
                        self.scratch.shrinkRetainingCapacity(non_spread_top);
                        const group_arr = try self.ast.addNode(.{
                            .tag = .array_expression,
                            .span = span,
                            .data = .{ .list = group_list },
                        });
                        try self.scratch.append(self.allocator, group_arr);
                        non_spread_top = self.scratch.items.len;
                    }
                    // spread 값을 __toConsumableArray()로 감싸서 concat 인자로 추가.
                    // Iterator/Iterable(Map.values() 등)을 배열로 안전하게 변환.
                    const visited = if (previsited) elem.data.unary.operand else try self.visitNode(elem.data.unary.operand);
                    const wrapped = try wrapWithToConsumableArray(self, visited, span);
                    try self.scratch.append(self.allocator, wrapped);
                    non_spread_top = self.scratch.items.len;
                } else {
                    const visited = if (previsited) @as(NodeIndex, @fromBackingInt(@intCast(raw_idx))) else try self.visitNode(@fromBackingInt(@intCast(raw_idx)));
                    if (!visited.isNone()) {
                        try self.scratch.append(self.allocator, visited);
                    }
                }
            }

            // 마지막 non-spread 그룹 flush
            if (self.scratch.items.len > non_spread_top) {
                const group_list = try self.ast.addNodeList(self.scratch.items[non_spread_top..]);
                self.scratch.shrinkRetainingCapacity(non_spread_top);
                const group_arr = try self.ast.addNode(.{
                    .tag = .array_expression,
                    .span = span,
                    .data = .{ .list = group_list },
                });
                try self.scratch.append(self.allocator, group_arr);
            }

            const concat_args_slice = self.scratch.items[scratch_top..];
            if (concat_args_slice.len == 0) {
                // 빈 배열
                const empty_list = try self.ast.addNodeList(&.{});
                return self.ast.addNode(.{
                    .tag = .array_expression,
                    .span = span,
                    .data = .{ .list = empty_list },
                });
            }

            // [].concat(arg1, arg2, ...)
            return buildConcatCall(self, concat_args_slice, span);
        }

        /// 인자 리스트에서 spread를 펼쳐 하나의 배열 표현식으로 만든다.
        /// (a, ...arr) → [a].concat(arr)
        /// (...arr) → arr
        /// (...arr, b) → [].concat(arr, [b])
        fn buildSpreadArgs(
            self: *Transformer,
            ba_start: u32,
            ba_len: u32,
            span: Span,
            previsited_prefix_len: u32,
        ) Transformer.Error!NodeIndex {
            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);

            var non_spread_top = self.scratch.items.len;
            var has_non_spread = false;
            var spread_count: usize = 0;

            // visitNode가 AST를 변형하므로 인덱스 루프 사용
            var i_loop: u32 = 0;
            while (i_loop < ba_len) : (i_loop += 1) {
                const raw_idx = self.ast.extra_data.items[ba_start + i_loop];
                const arg = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
                if (arg.tag == .spread_element) {
                    // 이전 non-spread를 배열로 flush
                    if (self.scratch.items.len > non_spread_top) {
                        const group_list = try self.ast.addNodeList(self.scratch.items[non_spread_top..]);
                        self.scratch.shrinkRetainingCapacity(non_spread_top);
                        const group_arr = try self.ast.addNode(.{
                            .tag = .array_expression,
                            .span = span,
                            .data = .{ .list = group_list },
                        });
                        try self.scratch.append(self.allocator, group_arr);
                        non_spread_top = self.scratch.items.len;
                        has_non_spread = true;
                    }
                    const visited = if (i_loop < previsited_prefix_len) arg.data.unary.operand else try self.visitNode(arg.data.unary.operand);
                    const wrapped = try wrapWithToConsumableArray(self, visited, span);
                    try self.scratch.append(self.allocator, wrapped);
                    non_spread_top = self.scratch.items.len;
                    spread_count += 1;
                } else {
                    const arg_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
                    const visited = if (i_loop < previsited_prefix_len)
                        arg_idx
                    else
                        try self.visitNode(arg_idx);
                    if (!visited.isNone()) {
                        try self.scratch.append(self.allocator, visited);
                        has_non_spread = true;
                    }
                }
            }

            // 마지막 non-spread 그룹 flush
            if (self.scratch.items.len > non_spread_top) {
                const group_list = try self.ast.addNodeList(self.scratch.items[non_spread_top..]);
                self.scratch.shrinkRetainingCapacity(non_spread_top);
                const group_arr = try self.ast.addNode(.{
                    .tag = .array_expression,
                    .span = span,
                    .data = .{ .list = group_list },
                });
                try self.scratch.append(self.allocator, group_arr);
            }

            const args_slice = self.scratch.items[scratch_top..];

            // 최적화: spread만 1개이고 다른 인자 없으면 —
            // 배열 리터럴이면 그대로 반환, 아니면 [].concat(value)로 래핑.
            // 이유: .apply()의 2번째 인자는 array-like여야 한다.
            // string 등 non-array iterable을 그대로 넘기면 런타임 에러 발생.
            // 예: Math.max(..."1234") → .apply(void 0, "1234") ← 에러
            //     Math.max(..."1234") → .apply(void 0, [].concat("1234")) ← 정상
            if (args_slice.len == 1 and spread_count == 1 and !has_non_spread) {
                const spread_node = self.ast.getNode(args_slice[0]);
                if (spread_node.tag == .array_expression) {
                    return args_slice[0];
                }
                // 배열이 아닌 경우 [].concat(value)로 감싸서 배열로 변환
                return buildConcatCall(self, args_slice, span);
            }

            return buildConcatCall(self, args_slice, span);
        }

        /// spread 값을 __toConsumableArray(value) 호출로 감싼다.
        /// Array literal은 이미 배열이므로 그대로 반환 (런타임 헬퍼 주입 방지).
        fn wrapWithToConsumableArray(self: *Transformer, value: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            if (!value.isNone() and self.ast.getNode(value).tag == .array_expression) return fillArrayHoles(self, value);

            self.runtime_helpers.spread_array = true;
            // #1621: minify 시 $tA 축약. helperName 이 분기 처리.
            const callee = try es_helpers.makeRuntimeHelperRef(self, "__toConsumableArray");
            return es_helpers.makeCallExpr(self, callee, &.{value}, span);
        }

        /// spread 는 이터레이터로 읽어 구멍을 undefined 로 채우지만 concat 은 구멍을 보존한다.
        /// `[...[, 1]]` 의 리터럴 구멍을 `void 0` 으로 바꾼 새 리터럴을 돌려준다 (#5821,
        /// esbuild minify-syntax 와 동일). 구멍이 없으면 원본 그대로.
        fn fillArrayHoles(self: *Transformer, array: NodeIndex) Transformer.Error!NodeIndex {
            const node = self.ast.getNode(array);
            const start = node.data.list.start;
            const len = node.data.list.len;
            var has_hole = false;
            for (self.ast.extra_data.items[start .. start + len]) |raw| {
                if (self.ast.getNode(@fromBackingInt(@intCast(raw))).tag == .elision) {
                    has_hole = true;
                    break;
                }
            }
            if (!has_hole) return array;

            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);
            var i: u32 = 0;
            while (i < len) : (i += 1) {
                const elem: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[start + i]));
                const elem_node = self.ast.getNode(elem);
                const filled = if (elem_node.tag == .elision) try es_helpers.makeVoidZero(self, elem_node.span) else elem;
                try self.scratch.append(self.allocator, filled);
            }
            const list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            return self.ast.addNode(.{
                .tag = .array_expression,
                .span = node.span,
                .data = .{ .list = list },
            });
        }

        fn buildConcatCall(self: *Transformer, args: []const NodeIndex, span: Span) Transformer.Error!NodeIndex {
            // []
            const empty_list = try self.ast.addNodeList(&.{});
            const empty_arr = try self.ast.addNode(.{
                .tag = .array_expression,
                .span = span,
                .data = .{ .list = empty_list },
            });

            // [].concat
            const concat_prop = try es_helpers.makePropertyName(self, "concat");
            const member_extra = try self.ast.addExtras(&.{
                @backingInt(empty_arr), @backingInt(concat_prop), 0,
            });
            const concat_member = try self.ast.addNode(.{
                .tag = .static_member_expression,
                .span = span,
                .data = .{ .extra = member_extra },
            });

            // [].concat(args...)
            const concat_args = try self.ast.addNodeList(args);
            const call_extra = try self.ast.addExtras(&.{
                @backingInt(concat_member),
                concat_args.start,
                concat_args.len,
                0,
            });
            return self.ast.addNode(.{
                .tag = .call_expression,
                .span = span,
                .data = .{ .extra = call_extra },
            });
        }
    };
}

test "ES2015 spread module compiles" {
    _ = ES2015Spread;
}
