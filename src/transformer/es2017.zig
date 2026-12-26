//! ES2017 다운레벨링: async/await → generator + Promise
//!
//! --target < es2017 일 때 활성화.
//! async function f() { await x; } → function f() { return __async(function*() { yield x; }); }
//!
//! 스펙:
//! - async functions: https://tc39.es/ecma262/#sec-async-function-definitions (ES2017, TC39 Stage 4: 2016-11)
//!                     https://github.com/tc39/ecmascript-asyncawait
//!
//! 참고:
//! - esbuild: internal/js_parser/js_parser_lower.go (lowerAsync)
//! - oxc: crates/oxc_transformer/src/es2017/

const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const ast_mod = @import("../parser/ast.zig");
const ast_walk = @import("../parser/ast_walk.zig");
const es_helpers = @import("es_helpers.zig");
const es2015_arrow = @import("es2015_arrow.zig");
const es2015_generator = @import("es2015_generator.zig");
const es2015_params = @import("es2015_params.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const token_mod = @import("../lexer/token.zig");
const Span = token_mod.Span;

pub fn ES2017(comptime Transformer: type) type {
    return struct {
        fn captureStrictDirective(self: *Transformer, body: NodeIndex) Transformer.Error!?NodeIndex {
            if (body.isNone()) return null;
            const node = self.ast.getNode(body);
            if (node.tag != .block_statement and node.tag != .function_body) return null;
            for (0..node.data.list.len) |i| {
                const index: NodeIndex = @fromBackingInt(self.ast.extra_data.items[node.data.list.start + i]);
                const text = @import("transformer/worklet.zig").directiveText(self.ast, index) orelse break;
                if (!std.mem.eql(u8, text, "use strict")) continue;
                const statement = self.ast.getNode(index);
                const literal_span = if (statement.tag == .directive) statement.span else self.ast.getNode(statement.data.unary.operand).span;
                // The source directive remains in its original lowered body.
                // The wrapper owns a separate leaf with the same literal bytes.
                return try self.ast.addNode(.{ .tag = .directive, .span = literal_span, .data = .{ .none = 0 } });
            }
            return null;
        }

        fn applyStrictDirective(self: *Transformer, directive: ?NodeIndex, body: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const strict = directive orelse return body;
            const node = self.ast.getNode(body);
            var statements: std.ArrayList(NodeIndex) = .empty;
            defer statements.deinit(self.allocator);
            try statements.append(self.allocator, strict);
            if (node.tag == .block_statement or node.tag == .function_body) {
                for (0..node.data.list.len) |i| try statements.append(self.allocator, @fromBackingInt(self.ast.extra_data.items[node.data.list.start + i]));
                self.ast.nodes.items[@backingInt(body)].data.list = try self.ast.addNodeList(statements.items);
                return body;
            }
            try statements.append(self.allocator, try self.ast.addNode(.{ .tag = .return_statement, .span = span, .data = .{ .unary = .{ .operand = body, .flags = 0 } } }));
            return self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = try self.ast.addNodeList(statements.items) } });
        }
        fn appendBodyExtraList(self: *Transformer, stack: *std.ArrayList(NodeIndex), base: u32, start_offset: u32, len_offset: u32) Transformer.Error!void {
            const extra = self.ast.extra_data.items;
            if (base >= extra.len or start_offset >= extra.len - base or len_offset >= extra.len - base) return;
            const start = extra[base + start_offset];
            const len = extra[base + len_offset];
            if (start > extra.len or len > extra.len - start) return;
            for (extra[start .. start + len]) |raw| try stack.append(self.allocator, @fromBackingInt(@intCast(raw)));
        }

        /// The async generator's body moves into a generated inner function,
        /// while its parameters stay on the outer function. Reparent only the
        /// first analyzed scope below the source function found in the body.
        /// Descendants follow that scope, including catch scopes whose owner
        /// node was overwritten by the analyzer's catch-body scope.
        fn moveAsyncGeneratorBodyScopes(self: *Transformer, body: NodeIndex, source: ScopeId, inner: ScopeId) Transformer.Error!void {
            if (!self.semantic_edit_enabled) return;
            const editor = if (self.semantic_editor) |*e| e else return giveUp(self, "missing semantic editor for async generator body", .{});
            var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer seen.deinit(self.allocator);
            var frontier: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer frontier.deinit(self.allocator);
            var stack: std.ArrayList(NodeIndex) = .empty;
            defer stack.deinit(self.allocator);
            try stack.append(self.allocator, body);
            while (stack.pop()) |idx| {
                if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) continue;
                const raw = @backingInt(idx);
                if (seen.contains(raw)) continue;
                try seen.put(self.allocator, raw, {});
                try self.relocateNodeScopeProvenance(idx, source, inner);
                // Direct body reads execute in the actual inner generator.
                // Publish their existing rows before any source declaration is
                // moved into its storage; renamed copies must already see it.
                const body_reference = editor.referenceForNode(idx) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    return giveUp(self, "invalid async generator body reference: {s}", .{@errorName(err)});
                };
                if (body_reference) |ref| {
                    if (!ref.flags.declare and ref.scope_id == source) {
                        editor.moveReference(idx, inner, ref.stmt_idx, ref.scope_stmt_idx) catch |err| {
                            if (err == error.OutOfMemory) return error.OutOfMemory;
                            return giveUp(self, "invalid async generator body reference placement: {s}", .{@errorName(err)});
                        };
                        if (self.tracked_runtime_helper_ref_index.get(raw)) |index|
                            self.tracked_runtime_helper_refs.items[index].scope = inner;
                    }
                }
                const owner = self.transformed_scope_owner_map.get(raw) orelse
                    editor.scope_owner_map.get(raw) orelse self.scope_owner_map.get(raw);
                if (owner) |scope_raw| {
                    if (scope_raw != @backingInt(source)) {
                        if (scope_raw >= editor.scopes.items.len) return giveUp(self, "invalid async generator body scope", .{});
                        var cursor: ScopeId = @fromBackingInt(@intCast(scope_raw));
                        var steps: usize = 0;
                        while (!cursor.isNone() and cursor != source and steps < editor.scopes.items.len) : (steps += 1) {
                            const parent = editor.scopes.items[cursor.toIndex()].parent;
                            if (parent == source) {
                                try frontier.put(self.allocator, cursor.toIndex(), {});
                                break;
                            }
                            cursor = parent;
                        }
                    }
                }
                const node = self.ast.getNode(idx);
                if (node.tag == .function_declaration)
                    try @import("transformer/semantic_edit.zig").moveImplicitAnnexBVariable(self, idx, source, inner);
                var children = ast_walk.children(self.ast, node);
                while (children.next()) |child| try stack.append(self.allocator, child);
                // ast_walk omits some lists that can contain evaluated
                // expressions with their own scope owners. Type-only enum
                // initializers remain excluded because they are erased.
                switch (node.tag) {
                    .class_declaration, .class_expression => try appendBodyExtraList(self, &stack, node.data.extra, ast_mod.ClassExtra.deco_start, ast_mod.ClassExtra.deco_len),
                    .method_definition => try appendBodyExtraList(self, &stack, node.data.extra, ast_mod.MethodExtra.deco_start, ast_mod.MethodExtra.deco_len),
                    .property_definition, .accessor_property => try appendBodyExtraList(self, &stack, node.data.extra, ast_mod.PropertyExtra.deco_start, ast_mod.PropertyExtra.deco_len),
                    .formal_parameter => try appendBodyExtraList(self, &stack, node.data.extra, ast_mod.FormalParameterExtra.deco_start, ast_mod.FormalParameterExtra.deco_len),
                    .ts_enum_declaration => {
                        const e = node.data.extra;
                        const extra = self.ast.extra_data.items;
                        if (e < extra.len and extra.len - e >= 4 and extra[e + 3] == 0)
                            try appendBodyExtraList(self, &stack, e, 1, 2);
                    },
                    .flow_enum_declaration => try appendBodyExtraList(self, &stack, node.data.extra, 1, 2),
                    else => {},
                }
            }
            var roots = frontier.keyIterator();
            while (roots.next()) |raw| {
                editor.reparentScope(@fromBackingInt(@intCast(raw.*)), inner) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    return giveUp(self, "invalid async generator body scope frontier: {s}", .{@errorName(err)});
                };
            }
        }

        /// async generator (`async function*`) body 안 await 표현을 `yield __await(value)` 로
        /// 변환. nested function/arrow scope 는 traversal 안 함 (own this/await context 가짐).
        /// (#1911)
        pub fn rewriteAwaitToYieldAwait(self: *Transformer, node_idx: NodeIndex) Transformer.Error!void {
            return rewriteRemainingAwait(self, node_idx, true);
        }

        /// async function body 안에 **남아 있는** await 표현을 `yield value` 로 변환 (#4488).
        ///
        /// 왜 필요한가 — visitor 는 자기가 *방문한* `await_expression` 만 yield 로 낮춘다
        /// (`lowerAwaitExpression`). 그런데 `for await` 다운레벨(es2018_for_await)은 body 를
        /// visit 하는 **도중에 새 await 노드를 만든다**. 그 노드는 이미 지나간 방문을 받지 못해
        /// generator 안에 raw `await` 로 남았다 → `'await' is not allowed in non-async function`.
        /// (es2015/es2016 타겟에서 산출물이 파싱조차 안 됐다.)
        /// body visit 이 **끝난 뒤** 한 번 훑어 남은 것을 정리한다.
        fn rewriteRemainingAwaitToYield(self: *Transformer, node_idx: NodeIndex) Transformer.Error!void {
            return rewriteRemainingAwait(self, node_idx, false);
        }

        /// `wrap_await_helper` = true → `yield __await(v)` (async generator: 사용자 yield 와 구분),
        /// false → `yield v` (plain async: __async 헬퍼의 generator 프로토콜).
        fn rewriteRemainingAwait(self: *Transformer, node_idx: NodeIndex, comptime wrap_await_helper: bool) Transformer.Error!void {
            // 반복 post-order worklist(#4123): 원본은 generic else 에서 자식을, await_expression
            // 에서 operand 를 재귀해, async-generator body 안 깊은 식(`await (a+b+c+…)`, 깊은
            // statement 중첩, `await await …`)에서 스택오버플로우였다. await_expression 만 operand
            // 를 **먼저** 변환한 뒤 자신을 yield 로 replace 해야 하므로(post-order + mutation),
            // await 노드에 한해 post 프레임을 둔다. generic/boundary 는 mutation 이 없어 자식
            // push(또는 skip)만 한다. operand subtree 의 in-place 변환은 NodeIndex 가 불변이라
            // 보존되고, post 프레임이 스택 더 깊은 곳에 있어 operand 처리 완료 후에만 replace 된다.
            const Frame = struct { idx: NodeIndex, post: bool };
            var stack: std.ArrayListUnmanaged(Frame) = .empty;
            defer stack.deinit(self.allocator);
            var child_buf: std.ArrayListUnmanaged(NodeIndex) = .empty;
            defer child_buf.deinit(self.allocator);

            try stack.append(self.allocator, .{ .idx = node_idx, .post = false });
            while (stack.pop()) |frame| {
                if (frame.post) {
                    // operand 는 이미 변환 완료. 이제 이 await 를 yield 로 replace.
                    const node = self.ast.getNode(frame.idx);
                    const yielded = if (wrap_await_helper) blk: {
                        self.runtime_helpers.await_helper = true;
                        const await_ref = try es_helpers.makeRuntimeHelperRef(self, "__await");
                        break :blk try es_helpers.makeCallExpr(self, await_ref, &.{node.data.unary.operand}, node.span);
                    } else node.data.unary.operand;
                    // span 보존하면서 await_expression → yield <value>.
                    self.ast.replaceNode(frame.idx, .{
                        .tag = .yield_expression,
                        .span = node.span,
                        .data = .{ .unary = .{ .operand = yielded, .flags = 0 } },
                    });
                    continue;
                }
                // pre 프레임: children() 는 extra_data 값을 그대로 yield 하므로(범위 검증 안 함)
                // none 외에 out-of-range 도 가능 → getNode 전 bounds 가드(post 프레임 idx 는 이미
                // 검증된 await 노드라 안전). walkPreorderIterative/scanChildren 동일.
                if (frame.idx.isNone() or @backingInt(frame.idx) >= self.ast.nodes.items.len) continue;
                const node = self.ast.getNode(frame.idx);
                switch (node.tag) {
                    .await_expression => {
                        // post-order: operand 를 먼저 변환(push post=false)한 뒤 자신을 replace.
                        // LIFO 라 post 를 먼저 push 해야 operand 처리 *후* 실행된다.
                        try stack.append(self.allocator, .{ .idx = frame.idx, .post = true });
                        try stack.append(self.allocator, .{ .idx = node.data.unary.operand, .post = false });
                    },
                    // 자체 async/await context 를 가진 nested scope — skip. `es2022_tla.hasTopLevelAwait`
                    // 의 boundary set 과 동일 (function/method/class 모두). class body 안 method
                    // 도 자체 컨텍스트라 await rewrite 에서 제외.
                    .function_declaration,
                    .function_expression,
                    .function,
                    .arrow_function_expression,
                    => {},
                    // ⚠️ 클래스·메서드는 **통째로** 건너뛰면 안 된다 (#4723). extends 식과 computed
                    // 키는 둘러싼 함수 문맥에서 평가되므로 그 안의 `await` 도 이 함수의 것이다.
                    // 건너뛰면 `class { [await k]() {} }` 의 await 가 `__await` 표시를 못 받아
                    // async generator 가 그 값을 소비자에게 내보내 버린다(키가 undefined).
                    // 본문(메서드 body·필드 초기화)은 여전히 별도 스코프라 내려가지 않는다.
                    .class_declaration, .class_expression => {
                        const ce = node.data.extra;
                        try stack.append(self.allocator, .{ .idx = self.readNodeIdx(ce, ast_mod.ClassExtra.body), .post = false });
                        try stack.append(self.allocator, .{ .idx = self.readNodeIdx(ce, ast_mod.ClassExtra.super), .post = false });
                    },
                    .class_body => {
                        var i = node.data.list.len;
                        while (i > 0) {
                            i -= 1;
                            try stack.append(self.allocator, .{ .idx = @fromBackingInt(@intCast(self.ast.extra_data.items[node.data.list.start + i])), .post = false });
                        }
                    },
                    .method_definition, .property_definition, .accessor_property => {
                        // key 만 — computed 일 때만 평가 문맥이 바깥이다.
                        const key = self.readNodeIdx(node.data.extra, 0);
                        if (!key.isNone() and self.ast.getNode(key).tag == .computed_property_key) {
                            try stack.append(self.allocator, .{ .idx = key, .post = false });
                        }
                    },
                    else => {
                        // 일반 노드 — 모든 자식을 push (소스 순서 보존 위해 역순).
                        try ast_walk.collectChildrenInto(self.ast, node, &child_buf, self.allocator);
                        var i = child_buf.items.len;
                        while (i > 0) {
                            i -= 1;
                            try stack.append(self.allocator, .{ .idx = child_buf.items[i], .post = false });
                        }
                    },
                }
            }
        }

        /// async generator body 안의 `yield* X` 를 헬퍼 위임으로 바꾼다:
        ///   `yield* X` → `yield* __yieldStar(X)`
        ///
        /// 왜 필요한가 — `__asyncGenerator` 의 inner 는 **동기** generator 다. 거기에
        /// `yield* X` 를 그대로 두면 X(async iterable)에서 `Symbol.iterator` 를 찾다
        /// "is not iterable" 로 죽는다. `__yieldStar` 가 동기/비동기 대상 모두를 동기
        /// `yield*` 가 이해하는 iterable 로 감싼다.
        ///
        /// nested function/class 는 자기 컨텍스트라 건너뛴다 — `rewriteRemainingAwait`
        /// 의 boundary 집합과 같다.
        fn rewriteYieldStarToHelper(self: *Transformer, node_idx: NodeIndex) Transformer.Error!void {
            var stack: std.ArrayListUnmanaged(NodeIndex) = .empty;
            defer stack.deinit(self.allocator);
            var child_buf: std.ArrayListUnmanaged(NodeIndex) = .empty;
            defer child_buf.deinit(self.allocator);

            try stack.append(self.allocator, node_idx);
            while (stack.pop()) |idx| {
                if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) continue;
                const node = self.ast.getNode(idx);
                switch (node.tag) {
                    .function_declaration,
                    .function_expression,
                    .function,
                    .arrow_function_expression,
                    .method_definition,
                    .class_declaration,
                    .class_expression,
                    => continue,
                    else => {},
                }
                if (node.tag == .yield_expression and
                    (node.data.unary.flags & ast_mod.YieldFlags.is_delegate) != 0 and
                    !node.data.unary.operand.isNone())
                {
                    const span = node.span;
                    const operand = node.data.unary.operand;

                    self.runtime_helpers.yield_star = true;
                    self.runtime_helpers.await_helper = true;

                    // `yield* X` → `yield* __yieldStar(X)`. delegate 플래그를 **유지**하는 게
                    // 핵심 — 동기 `yield*` 프로토콜이 그대로 돌고, 헬퍼가 비동기 대상을
                    // `__await(p, 1)` 마커로 감싸 바깥 step 에 넘긴다. 마커의 두 번째 필드가
                    // "yield* 에서 왔다" 를 나르므로 위임 **완료값**이 끊기지 않는다 (#4700).
                    const star_ref = try es_helpers.makeRuntimeHelperRef(self, "__yieldStar");
                    const star_call = try es_helpers.makeCallExpr(self, star_ref, &.{operand}, span);

                    self.ast.replaceNode(idx, .{
                        .tag = .yield_expression,
                        .span = span,
                        .data = .{ .unary = .{ .operand = star_call, .flags = ast_mod.YieldFlags.is_delegate } },
                    });
                    // operand 서브트리는 아직 훑어야 한다(중첩 `yield*` 가능).
                    try stack.append(self.allocator, operand);
                    continue;
                }
                try ast_walk.collectChildrenInto(self.ast, node, &child_buf, self.allocator);
                var i = child_buf.items.len;
                while (i > 0) {
                    i -= 1;
                    try stack.append(self.allocator, child_buf.items[i]);
                }
            }
        }

        /// async generator (`async function*`) → `function() { return __asyncGenerator(this, arguments,
        /// function*() { /* await → yield __await */ }); }`. (#1911)
        /// generator 자체도 unsupported 면 inner function* 가 다시 ES5 generator state machine 으로 lower.
        pub fn lowerAsyncGeneratorToStateMachine(self: *Transformer, source_owner: NodeIndex, node: Node) Transformer.Error!NodeIndex {
            const e = node.data.extra;
            const span = node.span;

            const name_idx: NodeIndex = self.readNodeIdx(e, 0);
            const params_list = self.ast.functionParamsList(node);
            const params_idx: NodeIndex = self.readNodeIdx(e, ast_mod.FunctionExtra.params);
            const body_idx: NodeIndex = self.readNodeIdx(e, 2);
            const flags = self.readU32(e, ast_mod.FunctionExtra.flags);
            const saved_native_parameter_list_retained = self.native_parameter_list_retained_for_dynamic_lookup;
            defer self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameter_list_retained;

            // An async generator is a new lexical `this`/`arguments` boundary.
            // In particular, a surrounding arrow must not make references in
            // this function's parameter defaults use its own capture aliases.
            const arrow_env = es_helpers.pushArrowEnv(self);
            defer es_helpers.popArrowEnv(self, arrow_env);
            const saved_extracted_body = self.in_extracted_fn_body;
            self.in_extracted_fn_body = false;
            defer self.in_extracted_fn_body = saved_extracted_body;

            const new_name = try self.visitNode(name_idx);
            const parameter_temp_start = self.temp_var_counter;
            const param_capture_use_start = self.lexical_capture_uses.items.len;
            const state_parent_scope = self.stateMachineOwnerScope(source_owner);
            var native_params_retained = saved_native_parameter_list_retained;
            if (self.options.unsupported.default_params and es2015_params.ES2015Params(Transformer).hasDefaultOrRest(
                self,
                params_list,
            )) {
                const parameter_environment = @import("parameter_environment.zig");
                const params_dynamic_lookup = try parameter_environment.nodeHasDynamicLookup(self, params_idx);
                const body_dynamic_lookup = try parameter_environment.functionBodyHasDynamicLookup(
                    self,
                    state_parent_scope,
                    body_idx,
                );
                native_params_retained = params_dynamic_lookup or body_dynamic_lookup;
            }
            const parameter_visit = blk: {
                const saved_parameter_output_owner = self.lowered_parameter_temp_output_owner;
                const saved_parameter_scope = self.current_scope;
                self.lowered_parameter_temp_output_owner = source_owner;
                self.native_parameter_list_retained_for_dynamic_lookup = native_params_retained;
                if (self.outputOwnedScope(params_idx)) |parameter_scope| self.current_scope = parameter_scope;
                defer self.lowered_parameter_temp_output_owner = saved_parameter_output_owner;
                defer self.current_scope = saved_parameter_scope;
                defer self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameter_list_retained;
                const new_params = try self.visitParameterList(.{ .start = params_list.start, .len = params_list.len });
                break :blk .{ .params = new_params, .temp_end = self.temp_var_counter };
            };
            const new_params = parameter_visit.params;
            const parameter_temp_end = parameter_visit.temp_end;
            const param_needs_this = self.needs_this_var;
            const param_needs_arguments = self.needs_arguments_var;
            const param_needs_new_target = self.hasLexicalCaptureSince(param_capture_use_start, arrow_env.capture.active_frame, .new_target_value);
            // for-await is lowered in place before the inner generator is
            // visited. Its state temps are registered from the rewritten
            // declarations below; they must not also escape to the program
            // hoister through this enclosing transform's counter range.
            const body_temp_counter = self.temp_var_counter;
            defer self.temp_var_counter = body_temp_counter;

            // `yield*` 를 먼저 푼다 — 그래야 그 안에 남은 `await` 를 아래 패스가 한 번에 정리한다.
            try rewriteYieldStarToHelper(self, body_idx);

            // Create the inner generator scope before moving and lowering its
            // body. Generated loop temps then belong to the function that runs
            // them instead of the outer async-generator wrapper.
            // The original parameters and their defaults belong to the outer
            // function. The inner generator closes over their bindings and is
            // invoked with the original arguments only for `arguments` itself.
            const inner_flags = (flags & ~@as(u32, ast_mod.FunctionFlags.is_async)) | @as(u32, ast_mod.FunctionFlags.is_generator);
            const inner_params_node = try self.ast.addFormalParameters(try self.ast.addNodeList(&.{}), span);
            const none = @backingInt(NodeIndex.none);
            const inner_extra = try self.ast.addExtras(&.{
                none, // anonymous
                @backingInt(inner_params_node),
                @backingInt(body_idx),
                inner_flags,
                none,
            });
            const inner_func = try self.ast.addNode(.{
                .tag = .function_expression,
                .span = span,
                .data = .{ .extra = inner_extra },
            });
            const source_scope = self.originalFunctionScope(source_owner);
            const inner_scope = try self.addGeneratedFunctionScope(source_scope, inner_func);
            // The generated inner function owns the state machine, but its body
            // still comes from the source async generator. Preserve that exact
            // boundary for external reads suspended in class headers.
            if (self.semantic_edit_enabled and self.options.unsupported.generator) {
                if (@import("../semantic/generator_environment_transfer.zig").capture(self.ast, source_owner, self.scope_history)) |source| {
                    if (source.scope == source_scope and source.body == body_idx and source.parameters == params_idx)
                        try self.generator_source_owners.put(self.allocator, @backingInt(inner_func), source);
                }
            }
            try moveAsyncGeneratorBodyScopes(self, body_idx, source_scope, inner_scope);
            // for-await 를 먼저 제자리 풀이한다 — 그래야 풀이가 만든 await 도 아래 패스에서
            // 사용자 await 와 함께 `yield __await(…)` 가 된다 (#4746 3단계, #4707 대체).
            if (self.options.unsupported.needsForAwaitOfDownlevel()) {
                try @import("es2018_for_await.zig").ES2018ForAwait(Transformer).lowerInPlace(
                    self,
                    body_idx,
                    self.semantic_edit_enabled,
                );
            }
            try rewriteAwaitToYieldAwait(self, body_idx);
            // ⚠️ 여기서는 `in_extracted_fn_body` 를 켜지 않는다. `__asyncGenerator(this,
            // arguments, fn)` 이 arguments 를 **인자로** 넘기고 헬퍼가 `fn.apply(this,
            // _arguments)` 로 적용하므로 안쪽 `function*` 의 `arguments` 가 이미 원본이다.
            // es5 처럼 그 안쪽이 다시 `__generator` 로 낮아지는 경우는 그 낮추기가 자기
            // wrapper 에 캡처를 선언해 해결한다. 여기서 켜면 안쪽 visit 의 pushArrowEnv 가
            // `needs_arguments_var` 를 되돌려 선언이 유실된다(`_arguments is not defined`).

            // inner function*(): visitNode 거치면 ES5 target 시 자동으로 generator state machine 으로 lower.
            // inner function 자체도 visitNode 거쳐 generator/await downlevel 적용.
            // es5 에서는 이 visit 안에서 state machine 이 만들어진다. for-await 는 위 전처리에서
            // 이미 풀려 합성 await 까지 `yield __await(…)` 가 됐다 (#4746 — #4707 의 상태 기계
            // 표시 신호를 대체).
            // The in-place rewrite already binds each generated temp and links its exact references
            // under the inner function scope. Keep those identities through lowering; do not recover
            // them by rescanning generated names after the inner function is transformed.
            // An `await` the inner visit itself creates (`await using`'s dispose)
            // is an async generator await too: `yield __await(…)` (#4798).
            const saved_async_gen_body = self.in_async_generator_body;
            self.in_async_generator_body = true;
            const lowered_inner = try self.visitNode(inner_func);
            self.in_async_generator_body = saved_async_gen_body;
            // 위 rewriteAwaitToYieldAwait 는 inner visit **전** 이라, 그 visit 중 for-await
            // 다운레벨이 새로 만든 await 를 놓친다 → 한 번 더 훑는다 (#4488).
            // 주의 — visit 은 body 를 **새 노드로 교체**하므로 원래 `body_idx` 가 아니라
            // 낮아진 결과의 body 를 봐야 한다. generator 가 state machine 으로 접힌 타겟
            // (es5)에선 함수 형태가 아니거나 남은 await 가 없어 no-op.
            if (!lowered_inner.isNone() and @backingInt(lowered_inner) < self.ast.nodes.items.len) {
                const li = self.ast.getNode(lowered_inner);
                switch (li.tag) {
                    .function_expression, .function, .function_declaration => {
                        try rewriteAwaitToYieldAwait(self, self.readNodeIdx(li.data.extra, 2));
                    },
                    else => {},
                }
            }

            // __asyncGenerator(this, arguments, function*() {...})
            self.runtime_helpers.async_generator = true;
            self.runtime_helpers.await_helper = true;
            const helper_ref = try es_helpers.makeRuntimeHelperRef(self, "__asyncGenerator");
            const this_arg = try es_helpers.makeThisExpr(self, span);
            // Kept default formals retain their exact native parameter owner.
            // Removed parameter environments still require a lowering handoff.
            const arguments_plan = @import("native_arguments.zig");
            const native_owner = self.outputOwnedScope(params_idx) orelse state_parent_scope;
            const parameter_handoff = !native_params_retained and arguments_plan.canHandoffParameterEngine(self, params_idx, state_parent_scope);
            const existing_parameter_engine = if (self.options.unsupported.default_params)
                arguments_plan.existingParameterEngine(self, params_idx, state_parent_scope)
            else
                null;
            // A Source formal called arguments is not this wrapper's native
            // input list. Establish its exact output engine before the arity
            // pass can add snapshot reads to that same physical function.
            var source_arguments_parameter = false;
            if (!native_params_retained and self.options.unsupported.default_params and self.semantic_edit_enabled) {
                const editor = &self.semantic_editor.?;
                for (0..params_list.len) |offset| {
                    var bindings = try ast_walk.bindingIdentifiers(self.allocator, self.ast, self.ast.readExtraNode(params_list.start, @intCast(offset)), .{});
                    defer bindings.deinit();
                    while (try bindings.next()) |binding| {
                        const id = self.getSymbolIdAt(binding) orelse continue;
                        if (id >= editor.symbols.items.len) continue;
                        const parameter = editor.symbols.items[id];
                        if (parameter.kind == .parameter and parameter.synthetic_kind == null and
                            parameter.scope_id == native_owner and
                            @import("../lexer/scanner.zig").Scanner.identifierValueEquals(self.ast.getText(parameter.name), "arguments")) source_arguments_parameter = true;
                    }
                }
            }
            const own_arguments: es2015_params.RestArgumentsOwner = .{ .ast_owner = self.ast, .function_node = source_owner, .params_node = params_idx, .body_scope = state_parent_scope };
            const source_arguments_engine = if (source_arguments_parameter) try self.makeLoweredArityArgumentsRef(own_arguments, span) else null;
            const args_ref = if (source_arguments_engine) |reference| reference else if ((native_owner == state_parent_scope and arguments_plan.hasAvailableEngineSlot(self, native_owner)) or
                arguments_plan.hasRetainedParameterEngine(self, params_idx, state_parent_scope) or parameter_handoff)
                try self.makeNativeArgumentsRef(native_owner, state_parent_scope, span)
            else if (existing_parameter_engine) |id| blk: {
                const reference = try self.makeSyntheticRefForSymbol(id, state_parent_scope, .{ .read = true });
                arguments_plan.recordParameterReference(self, reference, id, native_owner, state_parent_scope) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return giveUp(self, "async generator source arguments reference lost its exact parameter engine", .{}),
                };
                break :blk reference;
            } else (if (native_params_retained) null else try self.makeLoweredArityArgumentsRef(own_arguments, span)) orelse try es_helpers.makeGlobalRef(self, "arguments");
            const helper_call = try es_helpers.makeCallExpr(self, helper_ref, &.{ this_arg, args_ref, lowered_inner }, span);

            // outer wrapper: function name(<params>) { return __asyncGenerator(...); }
            const return_stmt = try self.ast.addNode(.{
                .tag = .return_statement,
                .span = span,
                .data = .{ .unary = .{ .operand = helper_call, .flags = 0 } },
            });
            var capture_stmts: [3]NodeIndex = undefined;
            const capture_count = try es_helpers.fillThisArgumentsCaptures(self, &capture_stmts, span);
            try es_helpers.recordParameterCaptures(self, capture_stmts[0..capture_count], param_needs_this, param_needs_arguments, param_needs_new_target);
            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);
            try self.scratch.appendSlice(self.allocator, capture_stmts[0..capture_count]);
            try self.scratch.append(self.allocator, return_stmt);
            const outer_body_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            const unhoisted_body = try self.ast.addNode(.{
                .tag = .block_statement,
                .span = span,
                .data = .{ .list = outer_body_list },
            });
            const outer_body = blk: {
                const saved_native_before_parameter_hoist = self.native_parameter_list_retained_for_dynamic_lookup;
                const saved_source_owner = self.synthetic_function_source_owner;
                self.native_parameter_list_retained_for_dynamic_lookup = native_params_retained;
                self.synthetic_function_source_owner = source_owner;
                defer self.native_parameter_list_retained_for_dynamic_lookup = saved_native_before_parameter_hoist;
                defer self.synthetic_function_source_owner = saved_source_owner;
                break :blk try self.hoistParameterTempsAndRestore(
                    unhoisted_body,
                    parameter_temp_start,
                    parameter_temp_end,
                    span,
                );
            };
            const outer_params_node = try self.ast.addFormalParameters(new_params, span);
            try self.remapCopiedScopeOwner(params_idx, outer_params_node);
            if (parameter_handoff) arguments_plan.recordParameterHandoff(self, args_ref, outer_params_node, state_parent_scope) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return giveUp(self, "native parameter handoff creation failed: {s}", .{@errorName(err)}),
            };
            const outer_flags = flags & ~(@as(u32, ast_mod.FunctionFlags.is_async) | @as(u32, ast_mod.FunctionFlags.is_generator));
            const outer_extra = try self.ast.addExtras(&.{
                @backingInt(new_name),
                @backingInt(outer_params_node),
                @backingInt(outer_body),
                outer_flags,
                none,
            });
            const result = try self.ast.addNode(.{
                .tag = node.tag,
                .span = span,
                .data = .{ .extra = outer_extra },
            });
            // fillThisArgumentsCaptures bound these aliases at declaration creation.
            return result;
        }

        /// `await expr` → `(yield expr)`
        pub fn lowerAwaitExpression(self: *Transformer, node: Node) Transformer.Error!NodeIndex {
            const new_operand = try self.visitNode(node.data.unary.operand);
            // In an async generator, `__await` tells an await from a user `yield`.
            const yielded = if (self.in_async_generator_body) blk: {
                self.runtime_helpers.await_helper = true;
                const await_ref = try es_helpers.makeRuntimeHelperRef(self, "__await");
                break :blk try es_helpers.makeCallExpr(self, await_ref, &.{new_operand}, node.span);
            } else new_operand;
            return es_helpers.makeYieldExpression(self, yielded, node.span);
        }

        /// async function foo() { ... } → function foo() { return __async(function*() { ... }); }
        pub fn lowerAsyncFunction(self: *Transformer, source_owner: NodeIndex, node: Node) Transformer.Error!NodeIndex {
            const arrow_env = es_helpers.pushArrowEnv(self);
            defer es_helpers.popArrowEnv(self, arrow_env);
            const e = node.data.extra;
            const name_idx: NodeIndex = self.readNodeIdx(e, 0);
            const params_list = self.ast.functionParamsList(node);
            const params_start = params_list.start;
            const params_len = params_list.len;
            const body_idx: NodeIndex = self.readNodeIdx(e, 2);
            const strict_directive = try captureStrictDirective(self, body_idx);
            const flags = self.readU32(e, ast_mod.FunctionExtra.flags);
            const saved_temp_counter = self.temp_var_counter;

            const new_name = try self.visitNode(name_idx);
            // Capture the actual formal cell before visiting a merged body var
            // can reanchor that SID to the body declaration.
            try @import("async_parameter_var_cells.zig").normalize(self, source_owner, body_idx);
            // body 가 `__async(function*(){…})` 안쪽으로 옮겨진다 → `arguments` 캡처 필요.
            const saved_extracted = self.in_extracted_fn_body;
            self.in_extracted_fn_body = true;
            const saved_async_gen_body = self.in_async_generator_body;
            self.in_async_generator_body = false;
            const new_body = try self.visitBodyWorkletAware(body_idx);
            self.in_async_generator_body = saved_async_gen_body;
            self.in_extracted_fn_body = saved_extracted;
            // body 를 visit 하는 도중 for-await 다운레벨이 **새로 만든** await 노드는 visitor 의
            // await→yield 변환을 못 받는다 → 여기서 정리 (#4488).
            try rewriteRemainingAwaitToYield(self, new_body);

            const gen_func = try es_helpers.buildGeneratorWrapper(self, new_body, node.span);
            const source_scope = self.originalFunctionScope(source_owner);
            const gen_scope = try self.addGeneratedFunctionScope(source_scope, gen_func);
            var body_temps: std.ArrayListUnmanaged(@import("transformer/lists.zig").HoistedStateTemp) = .empty;
            defer body_temps.deinit(self.allocator);
            const gen_body = try self.hoistTempVarsRecording(new_body, saved_temp_counter, node.span, &body_temps);
            self.temp_var_counter = saved_temp_counter;
            self.ast.extra_data.items[self.ast.getNode(gen_func).data.extra + 2] = @backingInt(gen_body);
            try self.bindGeneratedFunctionTemps(source_scope, gen_scope, gen_body, body_temps.items, node.span);
            try self.moveGeneratedFunctionBodyBindings(source_scope, gen_scope, gen_body);
            try @import("transformer/semantic_edit.zig").moveAnnexBStorage(self, source_scope, gen_scope);
            try @import("async_parameter_var_cells.zig").moveBodyReferences(self, source_owner, gen_func, gen_body);

            const parameter_temp_start = self.temp_var_counter;
            const param_capture_use_start = self.lexical_capture_uses.items.len;
            const new_params = blk: {
                // Parameter expressions have a scope of their own.
                const saved_scope = self.current_scope;
                defer self.current_scope = saved_scope;
                if (self.outputOwnedScope(self.readNodeIdx(e, ast_mod.FunctionExtra.params))) |scope| self.current_scope = scope;
                break :blk try self.visitParameterList(.{ .start = params_start, .len = params_len });
            };
            const parameter_temp_end = self.temp_var_counter;
            const param_needs_this = self.hasLexicalCaptureSince(param_capture_use_start, arrow_env.capture.active_frame, .this_value);
            const param_needs_arguments = self.hasLexicalCaptureSince(param_capture_use_start, arrow_env.capture.active_frame, .arguments_value);
            const param_needs_new_target = self.hasLexicalCaptureSince(param_capture_use_start, arrow_env.capture.active_frame, .new_target_value);
            const async_call = try es_helpers.buildAsyncHelperCall(self, gen_func, node.span);

            const return_stmt = try self.ast.addNode(.{
                .tag = .return_statement,
                .span = node.span,
                .data = .{ .unary = .{ .operand = async_call, .flags = 0 } },
            });

            const body_list = blk_cap: {
                const scratch_top = self.scratch.items.len;
                defer self.scratch.shrinkRetainingCapacity(scratch_top);
                var capture_stmts: [3]NodeIndex = undefined;
                const count = try es_helpers.fillThisArgumentsCaptures(self, &capture_stmts, node.span);
                try es_helpers.recordParameterCaptures(self, capture_stmts[0..count], param_needs_this, param_needs_arguments, param_needs_new_target);
                try self.scratch.appendSlice(self.allocator, capture_stmts[0..count]);
                try self.scratch.append(self.allocator, return_stmt);
                break :blk_cap try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            };

            const unhoisted_body = try self.ast.addNode(.{
                .tag = .block_statement,
                .span = node.span,
                .data = .{ .list = body_list },
            });
            const wrapper_body = try self.hoistParameterTempsAndRestore(unhoisted_body, parameter_temp_start, parameter_temp_end, node.span);

            const new_flags = flags & ~ast_mod.FunctionFlags.is_async;
            const new_params_node = try self.ast.addFormalParameters(new_params, node.span);
            try self.remapCopiedScopeOwner(self.readNodeIdx(e, ast_mod.FunctionExtra.params), new_params_node);
            const new_extra = try self.ast.addExtras(&.{
                @backingInt(new_name),
                @backingInt(new_params_node),
                @backingInt(try applyStrictDirective(self, strict_directive, wrapper_body, node.span)),
                new_flags,
                @backingInt(NodeIndex.none),
            });
            const result = try self.ast.addNode(.{
                .tag = node.tag,
                .span = node.span,
                .data = .{ .extra = new_extra },
            });
            // fillThisArgumentsCaptures bound these aliases at declaration creation.
            return result;
        }

        /// async () => { ... } → () => __async(function*() { ... })
        pub fn lowerAsyncArrow(self: *Transformer, source_owner: NodeIndex, node: Node) Transformer.Error!NodeIndex {
            const e = node.data.extra;
            const params_idx: NodeIndex = self.readNodeIdx(e, 0);
            const body_idx: NodeIndex = self.readNodeIdx(e, 1);
            const strict_directive = try captureStrictDirective(self, body_idx);
            const flags = self.readU32(e, ast_mod.ArrowExtra.flags);

            // A nested async arrow inside an already extracted body must share
            // that body's capture frame. Otherwise its initializer would read
            // the generated generator's own empty `arguments` object.
            const nested_in_extracted_body = self.in_extracted_fn_body;
            // So does an arrow that stays one in a constructor whose `this` is a variable of the
            // body. Defaults that stay in the parameter list do not read it.
            const in_kept_default = !self.options.unsupported.default_params and self.capture_frame != 0 and
                self.native_parameter_initializer_frame == self.capture_frame;
            const shares_frame = nested_in_extracted_body or
                (self.super_call_this_alias and !self.options.unsupported.arrow and !in_kept_default);
            const arrow_env = if (shares_frame) null else es_helpers.pushArrowEnv(self);
            defer if (arrow_env) |env| es_helpers.popArrowEnv(self, env);
            if (!shares_frame) self.outermost_lowered_arrow_scope = self.current_scope;

            const saved_extracted_body = self.in_extracted_fn_body;
            self.in_extracted_fn_body = nested_in_extracted_body;
            // Async arrows retain the same formal/body-var cell contract.
            // Normalize while the original formal declaration still owns it.
            try @import("async_parameter_var_cells.zig").normalize(self, source_owner, body_idx);
            const new_params = try self.visitNode(params_idx);
            const saved_temp_counter = self.temp_var_counter;
            self.in_extracted_fn_body = true;
            // The async arrow body moves into an ordinary generator function.
            // Native `super` is lexical to the enclosing method and is invalid
            // across that new function boundary, so lower it through the
            // method's existing exact super-base/runtime-helper path while the
            // source home-object context is still active.
            const new_body = blk: {
                const saved_super_in_extracted_fn = self.current_super_in_extracted_fn;
                const saved_super_is_static = self.current_super_is_static;
                self.current_super_in_extracted_fn = true;
                if (self.current_method_is_static) self.current_super_is_static = true;
                defer self.current_super_in_extracted_fn = saved_super_in_extracted_fn;
                defer self.current_super_is_static = saved_super_is_static;
                const saved_async_gen_body = self.in_async_generator_body;
                self.in_async_generator_body = false;
                defer self.in_async_generator_body = saved_async_gen_body;
                break :blk try self.visitBodyWorkletAware(body_idx);
            };
            self.in_extracted_fn_body = saved_extracted_body;
            // body visit 중 for-await 다운레벨이 새로 만든 await 정리 (#4488, lowerAsyncFunction 동일).
            try rewriteRemainingAwaitToYield(self, new_body);

            // expression body → { return expr; }
            const body_node = self.ast.getNode(new_body);
            const gen_body = if (body_node.tag != .block_statement) blk: {
                const ret = try self.ast.addNode(.{
                    .tag = .return_statement,
                    .span = node.span,
                    .data = .{ .unary = .{ .operand = new_body, .flags = 0 } },
                });
                const list = try self.ast.addNodeList(&.{ret});
                break :blk try self.ast.addNode(.{
                    .tag = .block_statement,
                    .span = node.span,
                    .data = .{ .list = list },
                });
            } else new_body;

            const gen_func = try es_helpers.buildGeneratorWrapper(self, gen_body, node.span);
            const source_scope = self.originalFunctionScope(source_owner);
            const gen_scope = try self.addGeneratedFunctionScope(source_scope, gen_func);
            var body_temps: std.ArrayListUnmanaged(@import("transformer/lists.zig").HoistedStateTemp) = .empty;
            defer body_temps.deinit(self.allocator);
            const hoisted_body = try self.hoistTempVarsRecording(gen_body, saved_temp_counter, node.span, &body_temps);
            self.temp_var_counter = saved_temp_counter;
            self.ast.extra_data.items[self.ast.getNode(gen_func).data.extra + 2] = @backingInt(hoisted_body);
            try self.bindGeneratedFunctionTemps(source_scope, gen_scope, hoisted_body, body_temps.items, node.span);
            try self.moveGeneratedFunctionBodyBindings(source_scope, gen_scope, hoisted_body);
            try @import("transformer/semantic_edit.zig").moveAnnexBStorage(self, source_scope, gen_scope);
            try @import("async_parameter_var_cells.zig").moveBodyReferences(self, source_owner, gen_func, hoisted_body);
            const async_call = try es_helpers.buildAsyncHelperCall(self, gen_func, node.span);

            const arrow_body = blk: {
                const scratch_top = self.scratch.items.len;
                defer self.scratch.shrinkRetainingCapacity(scratch_top);
                var capture_stmts: [3]NodeIndex = undefined;
                const capture_count = if (shares_frame)
                    0
                else
                    try es_helpers.fillThisArgumentsCaptures(self, &capture_stmts, node.span);
                if (capture_count == 0) break :blk async_call;
                const return_stmt = try self.ast.addNode(.{
                    .tag = .return_statement,
                    .span = node.span,
                    .data = .{ .unary = .{ .operand = async_call, .flags = 0 } },
                });
                try self.scratch.appendSlice(self.allocator, capture_stmts[0..capture_count]);
                try self.scratch.append(self.allocator, return_stmt);
                const body_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
                break :blk try self.ast.addNode(.{
                    .tag = .block_statement,
                    .span = node.span,
                    .data = .{ .list = body_list },
                });
            };

            const new_flags = flags & ~@as(u32, ast_mod.ArrowFlags.is_async);
            const new_extra = try self.ast.addExtras(&.{
                @backingInt(new_params),
                @backingInt(try applyStrictDirective(self, strict_directive, arrow_body, node.span)),
                new_flags,
            });
            return self.ast.addNode(.{
                .tag = .arrow_function_expression,
                .span = node.span,
                .data = .{ .extra = new_extra },
            });
        }

        /// async function → __async(__generator(function(_state) { switch... })).call(this)
        /// async_await + generator 둘 다 unsupported일 때 호출.
        /// body를 pre-visit하지 않고 원본 body에서 직접 state machine 생성.
        /// await_expression은 es2015_generator의 collectOperations에서 yield처럼 처리됨.
        pub fn lowerAsyncToStateMachine(self: *Transformer, source_owner: NodeIndex, node: Node) Transformer.Error!NodeIndex {
            const GenMod = es2015_generator.ES2015Generator(Transformer);
            const source_boundary = try GenMod.captureGeneratorSource(self, source_owner);
            defer if (source_boundary) |captured| self.allocator.free(captured.header_reads);
            const e = node.data.extra;
            const span = node.span;

            const name_idx: NodeIndex = self.readNodeIdx(e, 0);
            const params_list = self.ast.functionParamsList(node);
            const params_start = params_list.start;
            const params_len = params_list.len;
            const params_idx: NodeIndex = self.readNodeIdx(e, ast_mod.FunctionExtra.params);
            const body_idx: NodeIndex = self.readNodeIdx(e, 2);
            const strict_directive = try captureStrictDirective(self, body_idx);
            try @import("async_parameter_var_cells.zig").normalize(self, source_owner, body_idx);
            const flags = self.readU32(e, ast_mod.FunctionExtra.flags);
            const saved_native_parameter_list_retained = self.native_parameter_list_retained_for_dynamic_lookup;
            defer self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameter_list_retained;

            const arrow_env = es_helpers.pushArrowEnv(self);
            defer es_helpers.popArrowEnv(self, arrow_env);
            const saved_extracted_body = self.in_extracted_fn_body;
            self.in_extracted_fn_body = false;
            defer self.in_extracted_fn_body = saved_extracted_body;

            const new_name = try self.visitNode(name_idx);

            const parameter_temp_start = self.temp_var_counter;
            const param_capture_use_start = self.lexical_capture_uses.items.len;
            const state_parent_scope = self.stateMachineOwnerScope(source_owner);
            var native_params_retained = saved_native_parameter_list_retained;
            if (self.options.unsupported.default_params and es2015_params.ES2015Params(Transformer).hasDefaultOrRest(
                self,
                params_list,
            )) {
                const parameter_environment = @import("parameter_environment.zig");
                const params_dynamic_lookup = try parameter_environment.nodeHasDynamicLookup(self, params_idx);
                const body_dynamic_lookup = try parameter_environment.functionBodyHasDynamicLookup(
                    self,
                    state_parent_scope,
                    body_idx,
                );
                native_params_retained = params_dynamic_lookup or body_dynamic_lookup;
            }
            const parameter_visit = blk: {
                const saved_parameter_output_owner = self.lowered_parameter_temp_output_owner;
                const saved_parameter_scope = self.current_scope;
                self.lowered_parameter_temp_output_owner = source_owner;
                self.native_parameter_list_retained_for_dynamic_lookup = native_params_retained;
                if (self.outputOwnedScope(params_idx)) |parameter_scope| self.current_scope = parameter_scope;
                defer self.lowered_parameter_temp_output_owner = saved_parameter_output_owner;
                defer self.current_scope = saved_parameter_scope;
                defer self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameter_list_retained;
                const new_params = try self.visitParameterList(.{ .start = params_start, .len = params_len });
                break :blk .{ .params = new_params, .temp_end = self.temp_var_counter };
            };
            const new_params = parameter_visit.params;
            const parameter_temp_end = parameter_visit.temp_end;
            const param_needs_this = self.needs_this_var;
            const param_needs_arguments = self.needs_arguments_var;
            const param_needs_new_target = self.hasLexicalCaptureSince(param_capture_use_start, arrow_env.capture.active_frame, .new_target_value);

            // visitFunctionLike 를 거치지 않으므로 임시 변수 카운터를 직접 관리한다 (#1960).
            // state machine 안에서 optional chaining/nullish/destructuring lowering 이 만든
            // callback-local temp 는 __generator callback 안에 hoist 하고, for-await/yield
            // extraction 이 만든 state temp 는 sm_result.var_decl 로 wrapper top 에만 둔다.
            // 함수 스코프 종료 시 카운터를 복원해 outer scope 의 hoistTempVars 가 같은 이름을
            // 다시 hoist 하지 않도록 한다.
            const saved_temp_counter = self.temp_var_counter;

            // body 가 안쪽 function 으로 옮겨진다 → `arguments` 캡처 필요 (arrow 경로는 제외 —
            // arrow 의 arguments 는 바깥 함수 것이고 arrow_this_depth 가 따로 처리한다).
            const saved_ext_sm = self.in_extracted_fn_body;
            defer self.in_extracted_fn_body = saved_ext_sm;
            self.in_extracted_fn_body = true;
            var saved_sm_temps = try GenMod.enterStateMachineTempsForScope(self, state_parent_scope);
            defer GenMod.leaveStateMachineTemps(self, &saved_sm_temps);
            const saved_async_gen_body = self.in_async_generator_body;
            defer self.in_async_generator_body = saved_async_gen_body;
            self.in_async_generator_body = false;
            var sm_result = try GenMod.buildStateMachine(self, body_idx, span, state_parent_scope);
            defer sm_result.hoisted_temps.deinit(self.allocator);
            if (self.unsupported_generator_native_lexical != null) return source_owner;
            self.in_async_generator_body = saved_async_gen_body;
            self.in_extracted_fn_body = saved_ext_sm;
            if (sm_result.body.isNone()) return .none;
            sm_result.body = try self.hoistStateMachineTempsAndRestore(sm_result.body, saved_temp_counter, span, &saved_sm_temps.callback_temps);

            const gen = try GenMod.buildGeneratorHelperCall(self, sm_result.body, span);
            // __async는 fn.apply()로 함수를 호출하므로 iterator를 직접 전달 불가.
            // function() { return __generator(cb); } 로 감싸야 함.
            const gen_wrapper_func = try es_helpers.wrapInFunction(self, gen.call, span);
            try GenMod.bindWrappedStateMachine(self, source_owner, gen_wrapper_func, gen, &saved_sm_temps, sm_result.hoisted_temps.items, span, source_boundary);
            if (self.unsupported_generator_native_lexical != null) return source_owner;
            const async_call = try es_helpers.buildAsyncHelperCall(self, gen_wrapper_func, span);

            const return_stmt = try self.ast.addNode(.{
                .tag = .return_statement,
                .span = span,
                .data = .{ .unary = .{ .operand = async_call, .flags = 0 } },
            });

            // hoisted var + return __async(...)
            const body_list = blk: {
                const scratch_top = self.scratch.items.len;
                defer self.scratch.shrinkRetainingCapacity(scratch_top);
                // arrow 다운레벨 여부와 무관 — body 가 안쪽 함수로 옮겨지면 캡처가 필요하다.
                var capture_stmts: [3]NodeIndex = undefined;
                const count = try es_helpers.fillThisArgumentsCaptures(self, &capture_stmts, span);
                try es_helpers.recordParameterCaptures(self, capture_stmts[0..count], param_needs_this, param_needs_arguments, param_needs_new_target);
                try self.scratch.appendSlice(self.allocator, capture_stmts[0..count]);
                if (!sm_result.var_decl.isNone()) try self.scratch.append(self.allocator, sm_result.var_decl);
                try self.scratch.append(self.allocator, return_stmt);
                break :blk try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            };
            const unhoisted_body = try self.ast.addNode(.{
                .tag = .block_statement,
                .span = span,
                .data = .{ .list = body_list },
            });
            const wrapper_body = blk: {
                const saved_native_before_parameter_hoist = self.native_parameter_list_retained_for_dynamic_lookup;
                const saved_source_owner = self.synthetic_function_source_owner;
                self.native_parameter_list_retained_for_dynamic_lookup = native_params_retained;
                self.synthetic_function_source_owner = source_owner;
                defer self.native_parameter_list_retained_for_dynamic_lookup = saved_native_before_parameter_hoist;
                defer self.synthetic_function_source_owner = saved_source_owner;
                break :blk try self.hoistParameterTempsAndRestore(
                    unhoisted_body,
                    parameter_temp_start,
                    parameter_temp_end,
                    span,
                );
            };

            // 일반 function으로 변환 (async + generator 플래그 모두 제거)
            const new_flags = flags & ~(ast_mod.FunctionFlags.is_async | @as(u32, ast_mod.FunctionFlags.is_generator));
            const new_params_node = try self.ast.addFormalParameters(new_params, span);
            // Pass 2 may retain the exact parameter-engine carrier even after
            // its syntax becomes simple. Transfer that actual formal owner to
            // this output list, just as the function owner follows its copy.
            try self.remapCopiedScopeOwner(params_idx, new_params_node);
            const new_extra = try self.ast.addExtras(&.{
                @backingInt(new_name),
                @backingInt(new_params_node),
                @backingInt(try applyStrictDirective(self, strict_directive, wrapper_body, span)),
                new_flags,
                @backingInt(NodeIndex.none),
            });
            const result = try self.ast.addNode(.{
                .tag = node.tag,
                .span = span,
                .data = .{ .extra = new_extra },
            });
            // fillThisArgumentsCaptures bound these aliases at declaration creation.
            return result;
        }

        /// async arrow → function() { return __async(__generator(function(_state) { switch... }).call(this)) }
        /// async_await + generator 둘 다 unsupported일 때 호출.
        /// arrow도 unsupported이므로 function_expression으로 출력한다.
        /// params lowering은 Pass 2에서 자동 적용된다.
        pub fn lowerAsyncArrowToStateMachine(self: *Transformer, source_owner: NodeIndex, node: Node) Transformer.Error!NodeIndex {
            const GenMod = es2015_generator.ES2015Generator(Transformer);
            const source_boundary = try GenMod.captureGeneratorSource(self, source_owner);
            defer if (source_boundary) |captured| self.allocator.free(captured.header_reads);
            const e = node.data.extra;
            const span = node.span;

            const params_idx: NodeIndex = self.readNodeIdx(e, 0);
            const body_idx: NodeIndex = self.readNodeIdx(e, 1);
            const strict_directive = try captureStrictDirective(self, body_idx);
            try @import("async_parameter_var_cells.zig").normalize(self, source_owner, body_idx);
            const native_capture = try es2015_arrow.enterNativeParameterArrow(self, source_owner, span);
            defer native_capture.leave(self);

            const parameter_temp_start = self.temp_var_counter;
            const saved_native_parameter_list_retained = self.native_parameter_list_retained_for_dynamic_lookup;
            defer self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameter_list_retained;

            const state_parent_scope = self.stateMachineOwnerScope(source_owner);
            var saved_sm_temps = try GenMod.enterStateMachineTempsForScope(self, state_parent_scope);
            defer GenMod.leaveStateMachineTemps(self, &saved_sm_temps);
            const lowered = blk: {
                // Async arrow skips ES2015Arrow.lowerArrowFunction(), so enter
                // the arrow lexical environment while visiting params/body.
                self.arrow_this_depth += 1;
                defer self.arrow_this_depth -= 1;

                const parameter_visit = blk_params: {
                    const saved_parameter_output_owner = self.lowered_parameter_temp_output_owner;
                    self.lowered_parameter_temp_output_owner = source_owner;
                    defer self.lowered_parameter_temp_output_owner = saved_parameter_output_owner;

                    const arrow_has_lowered_params = es2015_params.ES2015Params(Transformer).hasDefaultOrRest(
                        self,
                        self.ast.functionParamsList(node),
                    );
                    if (self.options.unsupported.default_params and arrow_has_lowered_params) {
                        const parameter_environment = @import("parameter_environment.zig");
                        const params_dynamic_lookup = try parameter_environment.nodeHasDynamicLookup(self, params_idx);
                        const body_dynamic_lookup = try parameter_environment.functionBodyHasDynamicLookup(
                            self,
                            state_parent_scope,
                            body_idx,
                        );
                        self.native_parameter_list_retained_for_dynamic_lookup =
                            params_dynamic_lookup or body_dynamic_lookup;
                    }
                    const retained = self.native_parameter_list_retained_for_dynamic_lookup;
                    const params_list = try es2015_arrow.ES2015Arrow(Transformer).arrowParamsToList(self, params_idx);
                    const after_parameter_temps = self.temp_var_counter;
                    self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameter_list_retained;
                    break :blk_params .{
                        .params_list = params_list,
                        .after_parameter_temps = after_parameter_temps,
                        .native_params_retained = retained,
                    };
                };
                self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameter_list_retained;
                const saved_temp_counter = parameter_visit.after_parameter_temps;
                const saved_async_gen_body = self.in_async_generator_body;
                defer self.in_async_generator_body = saved_async_gen_body;
                self.in_async_generator_body = false;
                var sm_result = try GenMod.buildStateMachine(self, body_idx, span, state_parent_scope);
                if (self.unsupported_generator_native_lexical != null) {
                    sm_result.hoisted_temps.deinit(self.allocator);
                    return source_owner;
                }
                self.in_async_generator_body = saved_async_gen_body;
                break :blk .{
                    .params_list = parameter_visit.params_list,
                    .after_parameter_temps = parameter_visit.after_parameter_temps,
                    .native_params_retained = parameter_visit.native_params_retained,
                    .saved_temp_counter = saved_temp_counter,
                    .sm_result = sm_result,
                };
            };
            const params_list = lowered.params_list;
            var sm_result = lowered.sm_result;
            defer sm_result.hoisted_temps.deinit(self.allocator);
            if (sm_result.body.isNone()) return .none;
            sm_result.body = try self.hoistStateMachineTempsAndRestore(
                sm_result.body,
                lowered.saved_temp_counter,
                span,
                &saved_sm_temps.callback_temps,
            );

            const gen = try GenMod.buildGeneratorHelperCall(self, sm_result.body, span);
            const gen_wrapper_func = try es_helpers.wrapInFunction(self, gen.call, span);
            try GenMod.bindWrappedStateMachine(self, source_owner, gen_wrapper_func, gen, &saved_sm_temps, sm_result.hoisted_temps.items, span, source_boundary);
            if (self.unsupported_generator_native_lexical != null) return source_owner;
            const async_call = try es_helpers.buildAsyncHelperCall(self, gen_wrapper_func, span);

            // function body 구성: return __async(...)
            const return_stmt = try self.ast.addNode(.{
                .tag = .return_statement,
                .span = span,
                .data = .{ .unary = .{ .operand = async_call, .flags = 0 } },
            });

            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);
            if (!sm_result.var_decl.isNone()) try self.scratch.append(self.allocator, sm_result.var_decl);
            try self.scratch.append(self.allocator, return_stmt);
            const body_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            const unhoisted_body = try self.ast.addNode(.{
                .tag = .block_statement,
                .span = span,
                .data = .{ .list = body_list },
            });
            const func_body = blk: {
                const saved_native_before_parameter_hoist = self.native_parameter_list_retained_for_dynamic_lookup;
                const saved_source_owner = self.synthetic_function_source_owner;
                self.native_parameter_list_retained_for_dynamic_lookup = lowered.native_params_retained;
                self.synthetic_function_source_owner = source_owner;
                defer self.native_parameter_list_retained_for_dynamic_lookup = saved_native_before_parameter_hoist;
                defer self.synthetic_function_source_owner = saved_source_owner;
                break :blk try self.hoistParameterTempsAndRestore(
                    unhoisted_body,
                    parameter_temp_start,
                    lowered.after_parameter_temps,
                    span,
                );
            };

            const none = @backingInt(NodeIndex.none);
            const params_node = try self.ast.addFormalParameters(params_list, span);
            if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(params_idx, params_node);
            const func_extra = try self.ast.addExtras(&.{
                none, // anonymous
                @backingInt(params_node),
                @backingInt(try applyStrictDirective(self, strict_directive, func_body, span)),
                0, // flags (not async, not generator)
                none, // return_type
            });
            const lowered_arrow = try self.ast.addNode(.{
                .tag = .function_expression,
                .span = span,
                .data = .{ .extra = func_extra },
            });
            return native_capture.wrap(self, source_owner, lowered_arrow, span);
        }
    };
}

test "async generator native wrapper arguments preserve ten simple function contexts" {
    const sources = [_][]const u8{
        "async function* f(){yield 7}(async()=>console.log((await f().next()).value))();",
        "async function* f(value){yield value}(async()=>console.log((await f(7).next()).value))();",
        "async function* f(value){yield arguments[0]}(async()=>console.log((await f(7).next()).value))();",
        "async function* f(value){yield(()=>arguments[0])()}(async()=>console.log((await f(7).next()).value))();",
        "async function* f(value){const get=()=>arguments;yield get()[0];arguments=[9];yield get()[0]}(async()=>{const it=f(7);console.log((await it.next()).value,(await it.next()).value)})();",
        "async function* f(value){yield(function(argument){return(()=>arguments[0])()})(value)}(async()=>console.log((await f(7).next()).value))();",
        "class C{static async*f(value){yield value}}(async()=>console.log((await C.f(7).next()).value))();",
        "class P{static value(){return 5}}class C extends P{static async*f(){yield await Promise.resolve(super.value()+2)}}(async()=>console.log((await C.f().next()).value))();",
        "class P{static value(){return 5}}class C extends P{static offset=2;static async*#f(){yield await Promise.resolve(super.value()+this.offset)}static f(){return this.#f()}}(async()=>console.log((await C.f().next()).value))();",
        "function outer(value){return async function* inner(argument){yield value+argument}}(async()=>console.log((await outer(5)(2).next()).value))();",
    };
    for (sources, 0..) |source, index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        for ([_]@import("compat.zig").ESTarget{ .es5, .es2015, .es2017 }) |target| {
            for ([_]bool{ false, true }) |minify| {
                const result = try @import("../transpile.zig").transpile(a, source, "input.cjs", .{
                    .unsupported = @import("transformer.zig").TransformOptions.compat.fromESTarget(target),
                    .keep_names = true,
                    .minify_identifiers = minify,
                    .minify_syntax = minify,
                    .minify_whitespace = minify,
                });
                const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code } });
                if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout))
                    std.debug.print("ASYNC NATIVE ARGS case={d} target={s} minify={} expected={s} actual={s} stderr={s} code={s}\n", .{ index, @tagName(target), minify, native.stdout, actual.stdout, actual.stderr, result.code });
                try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
                try std.testing.expectEqualStrings(native.stdout, actual.stdout);
            }
        }
    }
}

test "async generator kept parameter engines preserve ten native contexts" {
    const sources = [_][]const u8{
        "async function*f(value=7){yield value}(async()=>console.log((await f().next()).value))();",
        "const f=async function*(value=7){yield value};(async()=>console.log((await f().next()).value))();",
        "const f=async function*inner(value=7){yield typeof inner==='function'?value:0};(async()=>console.log((await f().next()).value))();",
        "const obj={async*f(value=7){yield value}};(async()=>console.log((await obj.f().next()).value))();",
        "class C{static async*f(value=7){yield value}}(async()=>console.log((await C.f().next()).value))();",
        "function make(){return async function*f(value=7){yield value}}(async()=>console.log((await make()().next()).value))();",
        "async function*f(value={count:7}){yield value.count}(async()=>console.log((await f().next()).value))();",
        "async function*f({count}={count:7}){yield count}(async()=>console.log((await f().next()).value))();",
        "async function*f(get=()=>7){yield get()}(async()=>console.log((await f().next()).value))();",
        "async function*__asyncGenerator(value=7,other=value+1){yield other}(async()=>console.log((await __asyncGenerator().next()).value))();",
    };
    for (sources, 0..) |source, index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        for ([_]@import("compat.zig").ESTarget{ .es2015, .es2017 }) |target| {
            for ([_]bool{ false, true }) |minify| {
                const result = try @import("../transpile.zig").transpile(a, source, "input.cjs", .{
                    .unsupported = @import("transformer.zig").TransformOptions.compat.fromESTarget(target),
                    .keep_names = true,
                    .minify_identifiers = minify,
                    .minify_syntax = minify,
                    .minify_whitespace = minify,
                });
                const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code } });
                if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout))
                    std.debug.print("KEPT NATIVE ARGS case={d} target={s} minify={} expected={s} actual={s} stderr={s} code={s}\n", .{ index, @tagName(target), minify, native.stdout, actual.stdout, actual.stderr, result.code });
                try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
                try std.testing.expectEqualStrings(native.stdout, actual.stdout);
            }
            try checkKeptParameterEngineBirth(a, source, target, index == 0 and target == .es2015, 1, false);
        }
    }
}

test "async generator erased parameter engines preserve the source arguments SymbolId" {
    const sources = [_][]const u8{
        "async function*f(value=7){yield value}(async()=>console.log((await f().next()).value))();",
        "const f=async function*(value=7){yield value};(async()=>console.log((await f().next()).value))();",
        "const f=async function*inner(value=7){yield typeof inner==='function'?value:0};(async()=>console.log((await f().next()).value))();",
        "const obj={async*f(value=7){yield value}};(async()=>console.log((await obj.f().next()).value))();",
        "class C{static async*f(value=7){yield value}}(async()=>console.log((await C.f().next()).value))();",
        "function make(){return async function*f(value=7){yield value}}(async()=>console.log((await make()().next()).value))();",
        "async function*f(value={count:7}){yield value.count}(async()=>console.log((await f().next()).value))();",
        "async function*f({count}={count:7}){yield count}(async()=>console.log((await f().next()).value))();",
        "async function*f(get=()=>7){yield get()}(async()=>console.log((await f().next()).value))();",
        "async function*__asyncGenerator(value=7,other=value+1){yield other}(async()=>console.log((await __asyncGenerator().next()).value))();",
        "async function*f(value=arguments.length){yield value+':'+arguments.length}(async()=>{const out=[];for await(const step of f())out.push(step);console.log(out.join(','))})();",
        "class C{async*f(value=arguments.length){for await(const ignored of [0])yield value+':'+arguments.length}}new C().f().next().then(step=>console.log(step.value));",
        "async function*f(value=(()=>arguments.length)()){yield value}(async()=>console.log((await f().next()).value))();",
        "async function*f(value=arguments.length){yield value+':'+arguments.length}(async()=>console.log((await f(42).next()).value))();",
        "async function*f(value=arguments[1]){yield value}(async()=>console.log((await f(void 0,42).next()).value))();",
        "async function*f(value=arguments.length,...rest){yield value+':'+rest.length+':'+arguments.length}(async()=>{const out=[];for await(const step of f(void 0,4,5))out.push(step);console.log(out.join(','))})();",
        "async function*f(value=arguments.length,...[head,tail]){yield value+':'+head+':'+tail}(async()=>console.log((await f(void 0,4,5).next()).value))();",
        "async function*f(arguments=3){yield arguments}(async()=>console.log((await f().next()).value))();",
        "var proto={read:function(){return this.label}};var object={__proto__:proto,label:'receiver',async *items(value=arguments[1]){yield super.read()+':'+value+':'+arguments.length}};object.items(undefined,'extra').next().then(function(step){console.log(step.value)});",
        "class Base{read(){return this.label}}class Box extends Base{constructor(){super();this.label='receiver'}async *items(value=arguments[1]){yield super.read()+':'+value+':'+arguments.length}}new Box().items(undefined,'extra').next().then(function(step){console.log(step.value)});",
    };
    for (sources, 0..) |source, index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        for ([_]@import("compat.zig").ESTarget{.es5}) |target| {
            for ([_]bool{ false, true }) |minify| {
                const result = try @import("../transpile.zig").transpile(a, source, "input.cjs", .{
                    .unsupported = @import("transformer.zig").TransformOptions.compat.fromESTarget(target),
                    .keep_names = true,
                    .minify_identifiers = minify,
                    .minify_syntax = minify,
                    .minify_whitespace = minify,
                });
                const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code } });
                if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout))
                    std.debug.print("ERASED NATIVE ARGS case={d} target={s} minify={} expected={s} actual={s} stderr={s} code={s}\n", .{ index, @tagName(target), minify, native.stdout, actual.stdout, actual.stderr, result.code });
                try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
                try std.testing.expectEqualStrings(native.stdout, actual.stdout);
            }
            if ((index >= 10 and index < 17) or index == 18 or index == 19)
                try checkKeptParameterEngineBirth(a, source, target, true, 1, true);
        }
    }
}

fn checkKeptParameterEngineBirth(a: std.mem.Allocator, source: []const u8, target: @import("compat.zig").ESTarget, check_negative: bool, expected_forwards: usize, expect_source_parameter_engine: bool) !void {
    const symbol_mod = @import("../semantic/symbol.zig");
    const utils = @import("output_scope_test_utils.zig");
    var scanner = try @import("../lexer/scanner.zig").Scanner.init(a, source);
    var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(".cjs");
    _ = try parser.parse();
    var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    var source_engine_by_body: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    for (analyzer.scopes.items, 0..) |scope, body| {
        if (scope.kind != .function or scope.parent.isNone()) continue;
        const parent = scope.parent.toIndex();
        if (parent >= analyzer.scope_maps.items.len or analyzer.scopes.items[parent].kind != .function) continue;
        const engine = analyzer.scope_maps.items[parent].get("arguments") orelse continue;
        const symbol = analyzer.symbols.items[engine];
        if (symbol.kind == .parameter and symbol.synthetic_kind == .implicit_arguments and symbol.scope_id == scope.parent)
            try source_engine_by_body.put(a, @intCast(body), @intCast(engine));
    }
    var t = try @import("transformer.zig").Transformer.init(a, &parser.ast, .{ .unsupported = @import("compat.zig").fromESTarget(target), .emit_runtime_helper_imports = false });
    try t.initSymbolIds(analyzer.symbol_ids.items);
    t.symbols = analyzer.symbols.items;
    t.references = analyzer.references.items;
    t.scopes = analyzer.scopes.items;
    t.scope_maps = analyzer.scope_maps.items;
    t.scope_owner_map = analyzer.scope_owner_map;
    t.class_self_symbol_map = analyzer.class_self_symbol_map;
    t.node_scope_provenance = analyzer.node_scope_provenance;
    t.unresolved_references = &analyzer.unresolved_references;
    t.semantic_edit_enabled = true;
    const output = try t.transform();
    const editor = &t.semantic_editor.?;
    var parents = try utils.buildParentMap(a, t.ast, output);
    var owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var live = parents.keyIterator();
    while (live.next()) |raw| if (t.outputOwnedScope(@fromBackingInt(raw.*))) |scope| {
        try owners.put(a, raw.*, @backingInt(scope));
    };
    const helper = t.runtime_helper_symbol_ids.get("__asyncGenerator") orelse return error.MissingAsyncGeneratorHelper;
    var forwards: usize = 0;
    live = parents.keyIterator();
    while (live.next()) |raw| {
        const call = t.ast.nodes.items[raw.*];
        if (call.tag != .call_expression or t.getSymbolIdAt(t.ast.readExtraNode(call.data.extra, 0)) != @as(?u32, @backingInt(helper))) continue;
        try std.testing.expectEqual(@as(u32, 3), t.ast.readExtra(call.data.extra, 2));
        const argument = t.ast.readExtraNode(t.ast.readExtra(call.data.extra, 1), 1);
        const id = t.getSymbolIdAt(argument) orelse return error.MissingNativeParameterEngine;
        const symbol = editor.symbols.items[id];
        try std.testing.expectEqual(symbol_mod.SymbolKind.parameter, symbol.kind);
        try std.testing.expectEqual(@as(?symbol_mod.SyntheticKind, .implicit_arguments), symbol.synthetic_kind);
        try std.testing.expect(!t.explicit_global_reference_nodes.contains(@backingInt(argument)));
        const use_scope = utils.expectedScope(t.ast, output, &parents, &owners, @backingInt(argument)) orelse return error.MissingActualArgumentsScope;
        if (expect_source_parameter_engine) {
            try std.testing.expectEqual(@as(?u32, id), source_engine_by_body.get(@backingInt(use_scope)));
            try std.testing.expectEqual(symbol.scope_id, editor.scopes.items[use_scope.toIndex()].parent);
            try std.testing.expectEqual(@as(?ScopeId, null), t.native_arguments_declaration_origins.get(id));
            const creation = t.native_arguments_reference_origins.get(@backingInt(argument)) orelse return error.MissingParameterReferenceOrigin;
            try std.testing.expect(creation.source_parameter_engine);
            try std.testing.expectEqual(symbol.scope_id, creation.owner_scope);
            try std.testing.expectEqual(use_scope, creation.scope);
            try std.testing.expect((try @import("native_arguments.zig").publication(&t, @backingInt(argument))) != null);
            try std.testing.expectEqual(@as(usize, 0), t.native_arguments_parameter_handoffs.count());
        } else {
            try std.testing.expectEqual(@as(?ScopeId, symbol.scope_id), t.native_arguments_declaration_origins.get(id));
            const creation = t.native_arguments_reference_origins.get(@backingInt(argument)) orelse return error.MissingNativeReferenceCreationOrigin;
            try std.testing.expectEqual(@as(u32, id), @backingInt(creation.symbol_id));
            try std.testing.expectEqual(symbol.scope_id, creation.owner_scope);
            if (target == .es5) {
                if (expected_forwards == 1) try std.testing.expectEqual(@as(?u32, id), source_engine_by_body.get(@backingInt(use_scope)));
                try std.testing.expectEqual(use_scope, symbol.scope_id);
                try std.testing.expectEqual(@as(usize, 0), t.native_arguments_parameter_handoffs.count());
            } else {
                try std.testing.expect(use_scope != symbol.scope_id);
                try std.testing.expectEqual(symbol.scope_id, editor.scopes.items[use_scope.toIndex()].parent);
            }
        }
        var reads: usize = 0;
        var declarations: usize = 0;
        for (editor.references.items) |row| {
            if (@backingInt(row.symbol_id) != id) continue;
            if (row.flags.declare) {
                try std.testing.expect(row.node_index.isNone() and row.declaration_node_index.isNone());
                try std.testing.expectEqual(symbol.scope_id, row.scope_id);
                declarations += 1;
            } else if (row.node_index == argument) {
                try std.testing.expectEqual(use_scope, row.scope_id);
                try std.testing.expectEqualDeep(@as(symbol_mod.ReferenceFlags, .{ .read = true }), row.flags);
                const coordinate = utils.expectedStatementCoordinates(t.ast, &parents, @backingInt(argument)).?;
                try std.testing.expectEqual(coordinate.stmt_idx, row.stmt_idx);
                try std.testing.expectEqual(coordinate.scope_stmt_idx, row.scope_stmt_idx);
                reads += 1;
            }
        }
        if (!expect_source_parameter_engine) try std.testing.expectEqual(@as(usize, 1), declarations);
        try std.testing.expectEqual(@as(usize, 1), reads);
        if (check_negative) {
            if (expect_source_parameter_engine)
                try checkSourceParameterReferencePublicationNegatives(&t, argument, helper)
            else
                try checkNativeArgumentsPublicationNegatives(&t, argument, helper);
        }
        forwards += 1;
    }
    try std.testing.expectEqual(expected_forwards, forwards);
}

fn checkSourceParameterReferencePublicationNegatives(t: *@import("transformer.zig").Transformer, argument: NodeIndex, sibling: @import("../semantic/symbol.zig").SymbolId) !void {
    const native = @import("native_arguments.zig");
    const raw = @backingInt(argument);
    const editor = &t.semantic_editor.?;
    const original = t.native_arguments_reference_origins.get(raw).?;
    var row_index: ?usize = null;
    for (editor.references.items, 0..) |row, index| if (row.node_index == argument) {
        try std.testing.expect(row_index == null);
        row_index = index;
    };
    const index = row_index.?;
    const original_row = editor.references.items[index];
    const original_node_id = t.symbol_ids.items[raw];
    const original_editor_id = editor.symbol_ids.items[raw];
    const Mutation = enum { source_identity, owner_scope, use_scope, origin_stmt, origin_scope_stmt, row_sid, row_scope, row_stmt, row_scope_stmt, row_flags, node_sid };
    for (std.enums.values(Mutation)) |mutation| {
        const origin = t.native_arguments_reference_origins.getPtr(raw).?;
        const row = &editor.references.items[index];
        switch (mutation) {
            .source_identity => origin.source_parameter_engine = false,
            .owner_scope => origin.owner_scope = t.programScope(),
            .use_scope => origin.scope = t.programScope(),
            .origin_stmt => origin.stmt +%= 1,
            .origin_scope_stmt => origin.scope_stmt +%= 1,
            .row_sid => row.symbol_id = sibling,
            .row_scope => row.scope_id = t.programScope(),
            .row_stmt => row.stmt_idx +%= 1,
            .row_scope_stmt => row.scope_stmt_idx +%= 1,
            .row_flags => row.flags = .{ .write = true },
            .node_sid => {
                t.symbol_ids.items[raw] = @backingInt(sibling);
                editor.symbol_ids.items[raw] = @backingInt(sibling);
            },
        }
        const expected = switch (mutation) {
            .row_sid, .node_sid => error.InvalidSymbol,
            .owner_scope, .use_scope, .row_scope, .source_identity => error.InvalidScope,
            else => error.InvalidNode,
        };
        try std.testing.expectError(expected, native.publication(t, raw));
        origin.* = original;
        row.* = original_row;
        t.symbol_ids.items[raw] = original_node_id;
        editor.symbol_ids.items[raw] = original_editor_id;
        const restored = (try native.publication(t, raw)).?;
        try std.testing.expectEqual(original.symbol_id, restored.symbol_id);
        try std.testing.expectEqual(original.scope, restored.scope);
        try std.testing.expectEqual(original.stmt, restored.stmt);
        try std.testing.expectEqual(original.scope_stmt, restored.scope_stmt);
    }
}

fn checkNativeArgumentsPublicationNegatives(t: *@import("transformer.zig").Transformer, argument: NodeIndex, sibling: @import("../semantic/symbol.zig").SymbolId) !void {
    const native = @import("native_arguments.zig");
    const raw = @backingInt(argument);
    const editor = &t.semantic_editor.?;
    const original = t.native_arguments_reference_origins.get(raw).?;
    var row_index: ?usize = null;
    for (editor.references.items, 0..) |row, index| if (row.node_index == argument) {
        try std.testing.expect(row_index == null);
        row_index = index;
    };
    const index = row_index.?;
    const original_row = editor.references.items[index];
    const original_node_id = t.symbol_ids.items[raw];
    const original_editor_id = editor.symbol_ids.items[raw];
    const Mutation = enum { origin_sid, owner_scope, use_scope, origin_stmt, origin_scope_stmt, row_sid, row_scope, row_stmt, row_scope_stmt, row_flags, node_sid };
    for (std.enums.values(Mutation)) |mutation| {
        errdefer std.debug.print("kept native publication mutation={s}\n", .{@tagName(mutation)});
        const origin = t.native_arguments_reference_origins.getPtr(raw).?;
        const row = &editor.references.items[index];
        switch (mutation) {
            .origin_sid => origin.symbol_id = sibling,
            .owner_scope => origin.owner_scope = t.programScope(),
            .use_scope => origin.scope = t.programScope(),
            .origin_stmt => origin.stmt += 1,
            .origin_scope_stmt => origin.scope_stmt += 1,
            .row_sid => row.symbol_id = sibling,
            .row_scope => row.scope_id = t.programScope(),
            .row_stmt => row.stmt_idx += 1,
            .row_scope_stmt => row.scope_stmt_idx += 1,
            .row_flags => row.flags = .{ .write = true },
            .node_sid => {
                t.symbol_ids.items[raw] = @backingInt(sibling);
                editor.symbol_ids.items[raw] = @backingInt(sibling);
            },
        }
        const expected = switch (mutation) {
            .origin_sid, .row_sid, .node_sid => error.InvalidSymbol,
            .owner_scope, .use_scope, .row_scope => error.InvalidScope,
            else => error.InvalidNode,
        };
        try std.testing.expectError(expected, native.publication(t, raw));
        origin.* = original;
        row.* = original_row;
        t.symbol_ids.items[raw] = original_node_id;
        editor.symbol_ids.items[raw] = original_editor_id;
        const restored = (try native.publication(t, raw)).?;
        try std.testing.expectEqual(original.symbol_id, restored.symbol_id);
        try std.testing.expectEqual(original.scope, restored.scope);
        try std.testing.expectEqual(original.stmt, restored.stmt);
        try std.testing.expectEqual(original.scope_stmt, restored.scope_stmt);
    }
}

test "async generator keeps its parameter engine in a private initializer of several super calls" {
    const source = "class P{}class C extends P{#read=async function*inner(value=7){yield value};constructor(flag){if(flag)super();else super()}read(){return this.#read()}}(async()=>console.log((await new C(true).read().next()).value,(await new C(false).read().next()).value))();";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
    try std.testing.expect(native.term == .exited and native.term.exited == 0);
    for ([_]@import("compat.zig").ESTarget{ .es5, .es2015, .es2017 }) |target| {
        for ([_]bool{ false, true }) |minify| {
            errdefer std.debug.print("private initializer cell target={s} minify={}\n", .{ @tagName(target), minify });
            const result = try @import("../transpile.zig").transpile(a, source, "input.cjs", .{
                .unsupported = @import("compat.zig").fromESTarget(target),
                .minify_identifiers = minify,
                .minify_syntax = minify,
                .minify_whitespace = minify,
            });
            const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code } });
            if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout))
                std.debug.print("cloned native parameter engine target={s} minify={} code={s} stderr={s}\n", .{ @tagName(target), minify, result.code, actual.stderr });
            try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
            try std.testing.expectEqualStrings(native.stdout, actual.stdout);
        }
        // The fields stand in one function that both super() calls run.
        try checkKeptParameterEngineBirth(a, source, target, false, 1, false);
    }
}

fn checkAsyncMergedParameterVarCell(input: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "entry.mjs", .data = input });
    const path = try @import("../bundler/tests/test_helpers.zig").absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(path);
    var cache = @import("../bundler/domain/dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../bundler/tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = @import("../bundler/domain/graph/graph.zig").ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    graph.transform_options_base.unsupported = @import("compat.zig").fromESTarget(.es2015);
    graph.transform_options_base.tla_module_awaited = true;
    try graph.build(std.testing.io, &.{path});
    const module = graph.modules.at(@backingInt(graph.path_to_module.get(path).?));
    try std.testing.expect(module.transform_cache != null);
    const semantic = &module.semantic.?;
    var source_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer source_arena.deinit();
    const source_allocator = source_arena.allocator();
    var scanner = try @import("../lexer/scanner.zig").Scanner.init(source_allocator, input);
    var parser = @import("../parser/parser.zig").Parser.init(source_allocator, &scanner);
    parser.is_module = true;
    _ = try parser.parse();
    var original_formals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (parser.ast.nodes.items) |node| {
        const params = parser.ast.functionParamsList(node);
        for (0..params.len) |i| {
            var bindings = try ast_walk.bindingIdentifiers(source_allocator, &parser.ast, @fromBackingInt(parser.ast.extra_data.items[params.start + i]), .{});
            defer bindings.deinit();
            while (try bindings.next()) |binding| {
                const raw = @backingInt(binding);
                try std.testing.expect(raw < semantic.symbol_ids.len);
                const id = semantic.symbol_ids[raw] orelse return error.MissingSourceFormalIdentity;
                try original_formals.put(source_allocator, id, {});
            }
        }
    }
    var parameters: usize = 0;
    var source_ids = original_formals.keyIterator();
    while (source_ids.next()) |source_id| {
        const raw_id = source_id.*;
        try std.testing.expect(raw_id < semantic.symbols.items.len);
        const symbol = semantic.symbols.items[raw_id];
        try std.testing.expect(symbol.kind == .parameter);
        var declared: usize = 0;
        for (semantic.references) |row| {
            if (!row.flags.declare or @backingInt(row.symbol_id) != raw_id) continue;
            try std.testing.expect(!row.declaration_node_index.isNone());
            try std.testing.expectEqual(@as(?u32, @intCast(raw_id)), semantic.symbol_ids[@backingInt(row.declaration_node_index)]);
            declared += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), declared);
        parameters += 1;
    }
    try std.testing.expect(parameters > 0);
    var runtime_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer runtime_arena.deinit();
    const runtime_allocator = runtime_arena.allocator();
    const native = try std.process.run(runtime_allocator, std.testing.io, .{ .argv = &.{ "node", path } });
    try std.testing.expect(native.term == .exited and native.term.exited == 0);
    for ([_]@import("compat.zig").ESTarget{ .es5, .es2015, .es2017 }) |target| {
        for ([_]bool{ false, true }) |minify_identifiers| {
            var bundler = @import("../bundler/composition.zig").Bundler.init(std.testing.allocator, .{
                .entry_points = &.{path},
                .platform = .node,
                .format = .esm,
                .unsupported = @import("compat.zig").fromESTarget(target),
                .minify_identifiers = minify_identifiers,
            });
            defer bundler.deinit();
            const result = try bundler.bundle(std.testing.io);
            defer result.deinit(std.testing.allocator);
            try std.testing.expect(!result.hasErrors());
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "output.mjs", .data = result.output });
            const output_path = try @import("../bundler/tests/test_helpers.zig").absPath(&tmp, "output.mjs");
            defer std.testing.allocator.free(output_path);
            const actual = try std.process.run(runtime_allocator, std.testing.io, .{ .argv = &.{ "node", output_path } });
            if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout))
                std.debug.print("async parameter cell target={s} minify={any} input={s}\nnative={s}actual={s}stderr={s}\n{s}\n", .{ @tagName(target), minify_identifiers, input, native.stdout, actual.stdout, actual.stderr, result.output });
            try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
            try std.testing.expectEqualStrings(native.stdout, actual.stdout);
        }
    }
}

test "async merged parameter var source closure cell" {
    try checkAsyncMergedParameterVarCell("const shadow='module';async function run(shadow){const closures=[];await 0;for(var position=0,limit=2;position<limit;position++){var shadow='loop'+position;closures.push(function(){return[shadow,position];});await 0;}function local(shadow){return shadow+':local';}return[closures.map(function(read){return read();}),shadow,position,limit,local('inner')];}console.log(JSON.stringify([shadow,await run('parameter')]));");
}

test "async merged parameter var mixed native for header" {
    try checkAsyncMergedParameterVarCell("async function run(value){await 0;for(var value=1,other=2;value<3;value++){await 0;}return[value,other];}console.log(JSON.stringify(await run(0)));");
}

test "async merged parameter var non-simple separate cell" {
    try checkAsyncMergedParameterVarCell("async function run(value=1,read=()=>value){await 0;var value=2;return[value,read()];}console.log(JSON.stringify(await run()));");
    try checkAsyncMergedParameterVarCell("const events=[];function mark(value){events.push('init');return value;}async function run(value=1,read=()=>value){await 0;var value=mark(2);return[value,read(),events];}console.log(JSON.stringify(await run()));");
}

test "async merged parameter var iteration parameter cell" {
    try checkAsyncMergedParameterVarCell("async function run(value){await 0;for(var value of [1,2]){}return value;}console.log(await run(0));");
}

test "async merged parameter var arrow formal cell" {
    try checkAsyncMergedParameterVarCell("const run=async(value)=>{await 0;var value=2;return value;};console.log(await run(1));");
}

test "async merged parameter var object destructuring formal" {
    try checkAsyncMergedParameterVarCell("async function run(value){await 0;var {value}= {value:2};return [value,arguments[0]]}console.log(JSON.stringify(await run(1)));");
}

test "async merged parameter var array destructuring formal" {
    try checkAsyncMergedParameterVarCell("async function run(value){await 0;var [value]=[2];return [value,arguments[0]]}console.log(JSON.stringify(await run(1)));");
}

test "async merged parameter var mixed simple destructuring" {
    try checkAsyncMergedParameterVarCell("async function run(value){await 0;var first=3,{value}={value:2},last=4;return [value,first,last,arguments[0]]}console.log(JSON.stringify(await run(1)));");
}

test "async merged parameter var nested block destructuring" {
    try checkAsyncMergedParameterVarCell("async function run(value){await 0;{var {value}={value:2};}function read(){return value}return [value,read(),arguments[0]]}console.log(JSON.stringify(await run(1)));");
}

test "async merged parameter var default formal destructuring" {
    try checkAsyncMergedParameterVarCell("async function run(value=1,read=()=>value){await 0;var {value}={value:2};return [value,read()]}console.log(JSON.stringify(await run()));");
}

test "async merged parameter var multiple vars after await" {
    try checkAsyncMergedParameterVarCell("var events=[];function mark(name,value){events.push(name);return value}async function run(value){await 0;var first=mark('first',3);var {value}={value:mark('value',2)};var last=mark('last',4);return [value,first,last,events,arguments[0]]}console.log(JSON.stringify(await run(1)));");
}

test "async merged parameter var no initializer formal" {
    try checkAsyncMergedParameterVarCell("async function run(value){await 0;var value;return [value,arguments[0]]}console.log(JSON.stringify(await run(1)));");
}

test "async merged parameter var explicit strict wrapper keeps CJS arguments unmapped" {
    const source = "async function run(value){'use strict';await 0;{var {value}={value:2};}function read(){return value;}return[value,read(),arguments[0]];}const arrow=async(value)=>{'use strict';await 0;var value=3;return[value,(function(){return this===undefined;})()];};Promise.all([run(1),arrow(1)]).then(function(result){console.log(JSON.stringify(result));});";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "entry.cjs", .data = source });
    const entry = try @import("../bundler/tests/test_helpers.zig").absPath(&tmp, "entry.cjs");
    defer std.testing.allocator.free(entry);
    const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", entry } });
    try std.testing.expect(native.term == .exited and native.term.exited == 0);
    try std.testing.expectEqualStrings("[[2,2,1],[3,true]]\n", native.stdout);
    const compat = @import("compat.zig");
    const targets = [_]struct { name: []const u8, unsupported: compat.UnsupportedFeatures }{
        .{ .name = "es5", .unsupported = compat.fromESTarget(.es5) },
        .{ .name = "es2015", .unsupported = compat.fromESTarget(.es2015) },
        .{ .name = "hermes", .unsupported = compat.fromHermesPreset() },
    };
    for (targets) |target| {
        for ([_]bool{ false, true }) |minify| {
            var bundler = @import("../bundler/composition.zig").Bundler.init(std.testing.allocator, .{
                .entry_points = &.{entry},
                .platform = .node,
                .format = .cjs,
                .unsupported = target.unsupported,
                .minify_identifiers = minify,
                .minify_syntax = minify,
                .minify_whitespace = minify,
            });
            defer bundler.deinit();
            const result = try bundler.bundle(std.testing.io);
            defer result.deinit(std.testing.allocator);
            try std.testing.expect(!result.hasErrors());
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "output.cjs", .data = result.output });
            const output = try @import("../bundler/tests/test_helpers.zig").absPath(&tmp, "output.cjs");
            defer std.testing.allocator.free(output);
            const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", output } });
            if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout))
                std.debug.print("strict async CJS target={s} minify={any} native={s} actual={s} stderr={s}\n{s}\n", .{ target.name, minify, native.stdout, actual.stdout, actual.stderr, result.output });
            try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
            try std.testing.expectEqualStrings(native.stdout, actual.stdout);
        }
    }
}
