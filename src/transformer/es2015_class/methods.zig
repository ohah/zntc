//! Method, prototype, and accessor emission helpers for ES2015 class lowering.

const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const ast_mod = @import("../../parser/ast.zig");
const NodeIndex = ast_mod.NodeIndex;
const token_mod = @import("../../lexer/token.zig");
const Span = token_mod.Span;
const es_helpers = @import("../es_helpers.zig");
const constructors_mod = @import("constructors.zig");
const ScopeId = @import("../../semantic/scope.zig").ScopeId;

const MethodExtra = ast_mod.MethodExtra;

pub fn Methods(comptime Transformer: type) type {
    return struct {
        const constructors = constructors_mod.Constructors(Transformer);
        const visitMethodBodyWithCtx = constructors.visitMethodBodyWithCtx;
        const visitMethodBodyWithParams = constructors.visitMethodBodyWithParams;

        pub const MethodInfo = struct {
            member_idx: NodeIndex,
            source_member_idx: NodeIndex = .none,
            is_static: bool,
            // prototype assignment statement 의 span 으로 사용 — leading comment 가
            // `X.prototype.foo` 토큰 사이가 아니라 statement 앞에서 flush 되도록 (#1508).
            member_span: Span,
        };

        pub const AccessorInfo = struct {
            member_idx: NodeIndex,
            source_member_idx: NodeIndex = .none,
            generated_setter_parameter: NodeIndex = .none,
            generated_setter_value_reference: NodeIndex = .none,
            is_static: bool,
            is_getter: bool,
            // `Object.defineProperty(...)` statement 및 get/set prop 의 span 으로 사용 —
            // leading comment 가 `function()` 뒤나 파라미터 안이 아니라 accessor 앞에서 flush 되도록 (#1516).
            member_span: Span,
        };

        fn visitSourceParameters(self: *Transformer, params: NodeIndex, list: ast_mod.NodeList) Transformer.Error!ast_mod.NodeList {
            const saved_scope = self.current_scope;
            defer self.current_scope = saved_scope;
            if (self.semantic_edit_enabled) {
                if (self.outputOwnedScope(params)) |scope| {
                    const editor = &self.semantic_editor.?;
                    if (scope.isNone() or scope.toIndex() >= editor.scopes.items.len or editor.scopes.items[scope.toIndex()].kind != .function or
                        (scope != saved_scope and (saved_scope.isNone() or saved_scope.toIndex() >= editor.scopes.items.len or editor.scopes.items[saved_scope.toIndex()].parent != scope)))
                        return giveUp(self, "lowered method parameters lost their known source environment", .{});
                    self.current_scope = scope;
                }
            }
            return self.visitParameterList(list);
        }

        /// accessor method_definition에서 function expression 생성.
        /// ES2015 params lowering 포함 (setter destructuring/default 등).
        fn buildAccessorFunc(
            self: *Transformer,
            member_idx: NodeIndex,
            source_member_idx: NodeIndex,
            generated_setter_parameter: NodeIndex,
            generated_setter_value_reference: NodeIndex,
            span: Span,
            reference_scope: ScopeId,
        ) Transformer.Error!NodeIndex {
            const saved_extracted_body = self.in_extracted_fn_body;
            self.in_extracted_fn_body = false;
            defer self.in_extracted_fn_body = saved_extracted_body;
            const saved_scope = self.current_scope;
            defer self.current_scope = saved_scope;
            const member = self.ast.getNode(member_idx);
            const me = member.data.extra;
            const flags = self.readU32(me, MethodExtra.flags);
            const is_generated_setter = source_member_idx.isNone() and
                (flags & ast_mod.MethodFlags.is_setter) != 0;
            const generated_scope = if (self.semantic_edit_enabled and source_member_idx.isNone())
                try self.reserveGeneratedFunctionScope(reference_scope)
            else
                ScopeId.none;
            if (self.semantic_edit_enabled) {
                if (!source_member_idx.isNone()) {
                    if (self.outputOwnedScope(source_member_idx)) |scope| self.current_scope = scope;
                } else if (!generated_scope.isNone()) {
                    self.current_scope = generated_scope;
                }
            }
            const params_list_old = self.ast.functionParamsList(member);
            const params_start = params_list_old.start;
            const params_len = params_list_old.len;
            const body_idx: NodeIndex = self.readNodeIdx(me, MethodExtra.body);

            // The auto-accessor producer carries the exact nodes. Its output
            // function scope is only known here, after the containing class has
            // been lowered; bind those handles directly instead of scanning the
            // finished function for a matching spelling/span.
            if (is_generated_setter and !generated_scope.isNone()) {
                if (generated_setter_parameter.isNone() or generated_setter_value_reference.isNone())
                    return giveUp(self, "generated accessor setter lost its exact value handles", .{});
                if (params_len != 1 or @as(NodeIndex, @fromBackingInt(@intCast(self.ast.extra_data.items[params_start]))) != generated_setter_parameter)
                    return giveUp(self, "generated accessor setter parameter handle does not match its method", .{});
                const parameter_node = self.ast.getNode(generated_setter_parameter);
                const value_reference_node = self.ast.getNode(generated_setter_value_reference);
                if (parameter_node.tag != .binding_identifier or value_reference_node.tag != .identifier_reference or
                    parameter_node.data.string_ref.start != value_reference_node.data.string_ref.start or
                    parameter_node.data.string_ref.end != value_reference_node.data.string_ref.end)
                    return giveUp(self, "generated accessor setter value handles are inconsistent", .{});
                const value_symbol = (try self.declareSyntheticInScope(
                    generated_setter_parameter,
                    parameter_node.span,
                    .parameter,
                    generated_scope,
                )) orelse return giveUp(self, "generated accessor setter parameter did not receive a SymbolId", .{});
                try self.addSyntheticRefInScope(generated_setter_value_reference, value_symbol, generated_scope, .{ .read = true });
            }

            const arrow_env = es_helpers.pushArrowEnv(self);
            defer es_helpers.popArrowEnv(self, arrow_env);
            const parameter_temp_start = self.temp_var_counter;
            const param_capture_use_start = self.lexical_capture_uses.items.len;
            const source_params = self.readNodeIdx(me, MethodExtra.params);
            const saved_native_parameters = self.native_parameter_list_retained_for_dynamic_lookup;
            self.native_parameter_list_retained_for_dynamic_lookup = try @import("../parameter_environment.zig").retainsNativeParameters(self, params_list_old, self.current_scope, body_idx);
            defer self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameters;
            const new_params = try visitSourceParameters(self, source_params, .{ .start = params_start, .len = params_len });
            const parameter_temp_end = self.temp_var_counter;
            const param_needs_this = self.needs_this_var;
            const param_needs_arguments = self.needs_arguments_var;
            const param_needs_new_target = self.hasLexicalCaptureSince(param_capture_use_start, arrow_env.capture.active_frame, .new_target_value);

            const nt_ctx: ?Transformer.NewTargetCtx = if (self.options.unsupported.new_target) .method else null;
            const visited_body = try visitMethodBodyWithParams(self, body_idx, span, nt_ctx, param_needs_this, param_needs_arguments, param_needs_new_target);
            const new_body = try self.hoistOwnParameterTempsAndRestore(visited_body, parameter_temp_start, parameter_temp_end, span);

            const none = @backingInt(NodeIndex.none);
            const new_params_node = try self.ast.addFormalParameters(new_params, span);
            try self.remapCopiedScopeOwner(source_params, new_params_node);
            const func_extra = try self.ast.addExtras(&.{
                none,                  @backingInt(new_params_node),
                @backingInt(new_body), 0,
                none,
            });
            const func_expr = try self.ast.addNode(.{
                .tag = .function_expression,
                .span = span,
                .data = .{ .extra = func_extra },
            });
            try self.remapCopiedScopeOwner(source_member_idx, func_expr);
            if (!generated_scope.isNone()) {
                try self.bindReservedFunctionOwner(generated_scope, func_expr);
            }
            return func_expr;
        }

        /// IIFE 내부용 ClassName.prototype — symbol 전파 없이 span 텍스트만 사용.
        /// fresh identifier를 받으므로 파서 영역 symbol_ids 조회 불가.
        fn buildFreshPrototypeRef(self: *Transformer, class_name_span: Span, span: Span, reference_scope: @import("../../semantic/scope.zig").ScopeId) Transformer.Error!NodeIndex {
            const class_ref = try self.makeCurrentClassRefAtScope(class_name_span, reference_scope);
            const proto_prop = try es_helpers.makePropertyName(self, "prototype");
            return es_helpers.makeStaticMember(self, class_ref, proto_prop, span);
        }

        const LoweredMethod = struct { key: NodeIndex, function: NodeIndex };

        fn lowerMethod(self: *Transformer, info: MethodInfo, span: Span) Transformer.Error!LoweredMethod {
            const saved_extracted_body = self.in_extracted_fn_body;
            self.in_extracted_fn_body = false;
            defer self.in_extracted_fn_body = saved_extracted_body;
            const saved_scope = self.current_scope;
            if (self.semantic_edit_enabled) {
                if (self.outputOwnedScope(info.source_member_idx)) |scope| self.current_scope = scope;
            }
            defer self.current_scope = saved_scope;
            const saved_static = self.current_super_is_static;
            const saved_receiver = self.current_super_static_receiver;
            self.current_super_is_static = info.is_static;
            self.current_super_static_receiver = null;
            defer {
                self.current_super_is_static = saved_static;
                self.current_super_static_receiver = saved_receiver;
            }

            const generator_source = if (self.semantic_edit_enabled and self.options.unsupported.async_await and self.options.unsupported.generator and self.readU32(self.ast.getNode(info.member_idx).data.extra, MethodExtra.flags) & ast_mod.MethodFlags.is_async != 0) try @import("../es2015_generator.zig").ES2015Generator(@TypeOf(self.*)).captureGeneratorSource(self, info.source_member_idx) else null;
            defer if (generator_source) |captured| self.allocator.free(captured.header_reads);
            var member = self.ast.getNode(info.member_idx);
            var already_lowered = false;
            // class 낮추기가 보기 **전에** async/generator 메서드를 평범한 메서드로 바꾼다.
            //
            // 아래 경로는 `is_async` 만 분기하고 그것도 일반 async 로만 다룬다. 그래서
            //   - `async *m()` 은 `__async(...)` 로 감싸져 Promise 를 돌려줬다(async
            //     iterator 여야 한다). es5 에서 `o[Symbol.iterator] is not a function` (#4628)
            //   - `*m()` 단독은 아예 분기가 없어 `function*` 이 그대로 남았다 (#4699)
            // 여기서 `m() { return __generator(…) }` 형태로 미리 풀면 아래 경로가
            // 평범한 메서드로 처리한다.
            const members_mod = @import("../transformer/members.zig");
            if (members_mod.methodNeedsAsyncOrGeneratorLowering(self, self.readU32(member.data.extra, MethodExtra.flags)) and
                !self.readNodeIdx(member.data.extra, MethodExtra.body).isNone())
            {
                const lowered_method = try members_mod.lowerAsyncOrGeneratorMethod(self, info.source_member_idx, member);
                if (!lowered_method.isNone()) {
                    member = self.ast.getNode(lowered_method);
                    already_lowered = true;
                }
            }
            const me = member.data.extra;
            // 모든 읽기가 mutation(visitExtraList) 이전이므로 캐시 안전.
            const extras = self.ast.extra_data.items;

            const key_idx: NodeIndex = @fromBackingInt(@intCast(extras[me]));
            const body_idx: NodeIndex = @fromBackingInt(@intCast(extras[me + 2]));
            const flags = extras[me + 3];

            // function expression 생성 — ES2015 params lowering은 Pass 2에서 일괄 처리
            const params_list_unwrap = self.ast.functionParamsList(member);
            const arrow_env = es_helpers.pushArrowEnv(self);
            defer es_helpers.popArrowEnv(self, arrow_env);
            const parameter_temp_start = self.temp_var_counter;
            const param_capture_use_start = self.lexical_capture_uses.items.len;
            const saved_native_parameters = self.native_parameter_list_retained_for_dynamic_lookup;
            self.native_parameter_list_retained_for_dynamic_lookup = !already_lowered and
                try @import("../parameter_environment.zig").retainsNativeParameters(self, params_list_unwrap, self.current_scope, body_idx);
            defer self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameters;
            // The synthetic async/generator function was already visited by
            // lowerAsyncOrGeneratorMethod. A second visit rewrites its freshly
            // generated captures and loses their source parameter boundary.
            const new_params = if (already_lowered) params_list_unwrap else try visitSourceParameters(self, self.readNodeIdx(me, MethodExtra.params), params_list_unwrap);
            const parameter_temp_end = self.temp_var_counter;
            const param_needs_this = self.needs_this_var;
            const param_needs_arguments = self.needs_arguments_var;
            const param_needs_new_target = self.hasLexicalCaptureSince(param_capture_use_start, arrow_env.capture.active_frame, .new_target_value);

            const is_async = flags & ast_mod.MethodFlags.is_async != 0;
            const is_generator = flags & ast_mod.MethodFlags.is_generator != 0;

            // async method + generator 다운레벨링: class lowering이 먼저 실행되어
            // method_definition → function_expression으로 변환되므로,
            // 여기서 직접 async → state machine 변환을 수행해야 함.
            // (ast에 생성된 function_expression은 transformer가 재방문하지 않음)
            if (is_async and self.options.unsupported.async_await) {
                const GenMod = @import("../es2015_generator.zig").ES2015Generator(@TypeOf(self.*));

                if (self.options.unsupported.generator) {
                    const state_arrow_env = es_helpers.pushArrowEnv(self);
                    defer es_helpers.popArrowEnv(self, state_arrow_env);

                    // es2017.zig 의 async-lowering 과 동일 불변식: state machine
                    // 안에서 optional chaining/nullish/destructuring lowering 이
                    // 만든 callback-local temp 의 `var _a,_b,..` 선언을 wrapper
                    // body 안에 지역 hoist 한다. class 메서드 경로(es5 에서 class
                    // → IIFE 로 먼저 lowering 됨)만 이 hoist 가 누락돼 있었다 —
                    // 누락 시 temp counter 가 module-top 으로 누수되어, scope-hoist
                    // 번들 모듈에서 per-module resync 가 module-top `var _a..` 를
                    // 미사용으로 elide → generator body 의 `_c` 가 미선언 →
                    // `ReferenceError: _c is not defined` (react-query v5 smoke).
                    const saved_temp_counter = self.temp_var_counter;
                    const state_parent_scope = self.stateMachineOwnerScope(info.source_member_idx);
                    var saved_sm_temps = try GenMod.enterStateMachineTempsForScope(self, state_parent_scope);
                    defer GenMod.leaveStateMachineTemps(self, &saved_sm_temps);
                    var sm_result = try GenMod.buildStateMachine(self, body_idx, span, state_parent_scope);
                    defer sm_result.hoisted_temps.deinit(self.allocator);
                    if (self.unsupported_generator_native_lexical != null) return .{ .key = .none, .function = .none };
                    // body == none 은 buildStateMachine 의 empty-body 조기반환뿐
                    // (temp 미할당) → counter 복원 불필요, non-generator 경로로
                    // fall-through 안전. hoist+복원은 if 안에서만 수행.
                    if (!sm_result.body.isNone()) {
                        sm_result.body = try self.hoistStateMachineTempsAndRestore(sm_result.body, saved_temp_counter, span, &saved_sm_temps.callback_temps);
                        const gen = try GenMod.buildGeneratorHelperCall(self, sm_result.body, span);
                        const gen_wrapper = try es_helpers.wrapInFunction(self, gen.call, span);
                        try GenMod.bindWrappedStateMachine(self, info.source_member_idx, gen_wrapper, gen, &saved_sm_temps, sm_result.hoisted_temps.items, span, generator_source);
                        if (self.unsupported_generator_native_lexical != null) return .{ .key = .none, .function = .none };
                        const async_call = try es_helpers.buildAsyncHelperCall(self, gen_wrapper, span);
                        const func_expr = try buildWrappedFunc(
                            self,
                            async_call,
                            sm_result.var_decl,
                            new_params,
                            parameter_temp_start,
                            parameter_temp_end,
                            span,
                        );
                        try self.remapCopiedScopeOwner(info.source_member_idx, func_expr);
                        self.current_scope = saved_scope;
                        return .{ .key = key_idx, .function = func_expr };
                    }
                }
                const method_nt: ?Transformer.NewTargetCtx = if (self.options.unsupported.new_target) .method else null;
                const gen_wrapper = try es_helpers.buildGeneratorWrapper(self, try visitMethodBodyWithCtx(self, body_idx, span, method_nt), span);
                const async_call = try es_helpers.buildAsyncHelperCall(self, gen_wrapper, span);
                const func_expr = try buildWrappedFunc(self, async_call, .none, new_params, parameter_temp_start, parameter_temp_end, span);
                try self.remapCopiedScopeOwner(info.source_member_idx, func_expr);
                self.current_scope = saved_scope;
                return .{ .key = key_idx, .function = func_expr };
            }

            const method_nt: ?Transformer.NewTargetCtx = if (self.options.unsupported.new_target) .method else null;
            const visited_body = if (already_lowered) body_idx else try visitMethodBodyWithParams(self, body_idx, span, method_nt, param_needs_this, param_needs_arguments, param_needs_new_target);
            const new_body = if (already_lowered) visited_body else try self.hoistOwnParameterTempsAndRestore(visited_body, parameter_temp_start, parameter_temp_end, span);

            const func_flags: u32 = blk: {
                var f: u32 = 0;
                if (is_async) f |= 0x01;
                if (is_generator) f |= 0x02;
                break :blk f;
            };

            const none = @backingInt(NodeIndex.none);
            const new_params_node = try self.ast.addFormalParameters(new_params, span);
            const source_params = self.readNodeIdx(me, MethodExtra.params);
            try self.remapCopiedScopeOwner(source_params, new_params_node);
            if (already_lowered) {
                @import("../native_arguments.zig").copyParameterHandoff(self, source_params, new_params_node, self.current_scope);
            }
            const func_extra = try self.ast.addExtras(&.{
                none, // anonymous
                @backingInt(new_params_node),
                @backingInt(new_body),
                func_flags,
                none,
            });
            const func_expr = try self.ast.addNode(.{
                .tag = .function_expression,
                .span = span,
                .data = .{ .extra = func_extra },
            });

            // Ordinary methods bind captures in visitMethodBodyWithParams. Methods
            // pre-lowered for async/generator syntax bind them while the synthesized
            // function is visited by lowerAsyncOrGeneratorMethod.
            try self.remapCopiedScopeOwner(info.source_member_idx, func_expr);
            self.current_scope = saved_scope;
            return .{ .key = key_idx, .function = func_expr };
        }

        /// return call_expr 를 body로 하는 function expression 생성.
        /// var_decl이 있으면 body 앞에 추가 (hoisted vars).
        /// arrow lowering 결과 `_this`/`_arguments` 캡처가 필요하면 호출자가 미리
        /// arrow env 스코프 안에서 needs_this_var/needs_arguments_var 가 set 되도록 한다.
        fn buildWrappedFunc(
            self: *Transformer,
            call_expr: NodeIndex,
            var_decl: NodeIndex,
            params: ast_mod.NodeList,
            parameter_temp_start: u32,
            parameter_temp_end: u32,
            span: Span,
        ) Transformer.Error!NodeIndex {
            const return_stmt = try self.ast.addNode(.{
                .tag = .return_statement,
                .span = span,
                .data = .{ .unary = .{ .operand = call_expr, .flags = 0 } },
            });
            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);

            if (self.options.unsupported.arrow) {
                var capture_stmts: [3]NodeIndex = undefined;
                const count = try es_helpers.fillThisArgumentsCaptures(self, &capture_stmts, span);
                try self.scratch.appendSlice(self.allocator, capture_stmts[0..count]);
            }
            if (!var_decl.isNone()) try self.scratch.append(self.allocator, var_decl);
            try self.scratch.append(self.allocator, return_stmt);

            const body_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            const wrapper_body = try self.ast.addNode(.{
                .tag = .block_statement,
                .span = span,
                .data = .{ .list = body_list },
            });
            const final_body = try self.hoistOwnParameterTempsAndRestore(wrapper_body, parameter_temp_start, parameter_temp_end, span);
            const none = @backingInt(NodeIndex.none);
            const params_node = try self.ast.addFormalParameters(params, span);
            const func_extra = try self.ast.addExtras(&.{
                none,
                @backingInt(params_node),
                @backingInt(final_body),
                0,
                none,
            });
            const func_expr = try self.ast.addNode(.{
                .tag = .function_expression,
                .span = span,
                .data = .{ .extra = func_extra },
            });
            // fillThisArgumentsCaptures bound these aliases when it emitted them.
            return func_expr;
        }

        pub fn buildBooleanProp(self: *Transformer, name: []const u8, value: bool, span: Span) Transformer.Error!NodeIndex {
            const key = try es_helpers.makePropertyName(self, name);
            const value_span = try self.ast.addString(if (value) "true" else "false");
            const val = try self.ast.addNode(.{
                .tag = .boolean_literal,
                .span = value_span,
                .data = .{ .none = if (value) 0 else 1 },
            });
            return self.ast.addNode(.{
                .tag = .object_property,
                .span = span,
                .data = .{ .binary = .{ .left = key, .right = val, .flags = 0 } },
            });
        }

        pub fn buildValueProp(self: *Transformer, value: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const key = try es_helpers.makePropertyName(self, "value");
            return self.ast.addNode(.{
                .tag = .object_property,
                .span = span,
                .data = .{ .binary = .{ .left = key, .right = value, .flags = 0 } },
            });
        }

        fn sourceRootHasDynamicEnvironment(ast: *const ast_mod.Ast, index: NodeIndex, depth: usize) bool {
            if (index.isNone() or @backingInt(index) >= ast.nodes.items.len or depth > 256) return true;
            const node = ast.getNode(index);
            switch (node.tag) {
                .function_declaration, .function_expression, .function, .arrow_function_expression, .static_block => return false,
                // A method's computed key is evaluated by the surrounding
                // environment even though its parameters/body are not.
                .method_definition => return sourceRootHasDynamicEnvironment(ast, ast.readExtraNode(node.data.extra, MethodExtra.key), depth + 1),
                .with_statement => return true,
                else => {},
            }
            if (@import("../static_class_capture.zig").isDirectEvalCall(.{ .ast = ast }, node)) return true;
            var children = @import("../../parser/ast_walk.zig").children(ast, node);
            while (children.next()) |child| if (!child.isNone() and sourceRootHasDynamicEnvironment(ast, child, depth + 1)) return true;
            return false;
        }

        /// A non-root parameter pinned by direct eval cannot be renamed. Only
        /// use the class runtime's outer provider when its Object is unshadowed.
        fn needsPinnedClassDescriptorHelper(self: *Transformer, source_member_idx: NodeIndex, use_scope: ScopeId) bool {
            if (source_member_idx.isNone() or @backingInt(source_member_idx) >= self.parser_node_count) return false;
            const source = self.ast.getNode(source_member_idx);
            if (source.tag != .method_definition) return false;
            const flags = self.readU32(source.data.extra, MethodExtra.flags);
            const role = flags & ~ast_mod.MethodFlags.is_static;
            switch (role) {
                0, ast_mod.MethodFlags.is_getter, ast_mod.MethodFlags.is_setter => {},
                ast_mod.MethodFlags.is_async, ast_mod.MethodFlags.is_generator, ast_mod.MethodFlags.is_async | ast_mod.MethodFlags.is_generator => {},
                // Private/generated accessors and TS-only member roles remain
                // outside this measured descriptor family.
                else => return false,
            }
            const key = self.ast.getNode(self.readNodeIdx(source.data.extra, MethodExtra.key));
            switch (key.tag) {
                .identifier_reference, .binding_identifier, .string_literal, .numeric_literal, .computed_property_key => {},
                else => return false,
            }
            if ((flags & ast_mod.MethodFlags.is_static) == 0 and role == 0 and
                (key.tag == .identifier_reference or key.tag == .binding_identifier) and
                std.mem.eql(u8, self.ast.getText(key.data.string_ref), "constructor")) return false;
            const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
            const maps = if (self.semantic_editor) |*editor| editor.scope_maps.items else self.scope_maps;
            const symbols = if (self.semantic_editor) |*editor| editor.symbols.items else self.symbols;
            if (self.parser_node_count == 0) return false;
            const root = self.scope_owner_map.get(self.parser_node_count - 1) orelse return false;
            if (root >= scopes.len or root >= maps.len or maps[root].contains("Object")) return false;
            var scope = use_scope;
            if (scope.isNone()) {
                // The non-editing path has no generated IIFE scope yet. Its
                // actual source method owner gives the class-definition scope.
                const method_scope = self.scope_owner_map.get(@backingInt(source_member_idx)) orelse return false;
                if (method_scope >= scopes.len or scopes[method_scope].kind != .function) return false;
                const class_scope = scopes[method_scope].parent;
                if (class_scope.isNone() or @backingInt(class_scope) >= scopes.len or scopes[@backingInt(class_scope)].kind != .class_body) return false;
                scope = scopes[@backingInt(class_scope)].parent;
            }
            var hops: usize = 0;
            while (!scope.isNone()) : (hops += 1) {
                const raw = @backingInt(scope);
                if (hops >= scopes.len or raw >= scopes.len or raw >= maps.len) return false;
                if (maps[raw].get("Object")) |id| {
                    if (id >= symbols.len) return false;
                    const pinned_parameter = raw != root and scopes[raw].kind == .function and scopes[raw].subtree_has_direct_eval and !scopes[raw].subtree_has_with and
                        symbols[id].kind == .parameter and symbols[id].scope_id == scope;
                    if (!pinned_parameter) return false;
                    // Ordinary static methods need no whole-source dynamic
                    // environment scan; only an otherwise eligible use does.
                    const source_ast = self.semantic_source_ast orelse self.ast;
                    return !sourceRootHasDynamicEnvironment(source_ast, @fromBackingInt(self.parser_node_count - 1), 0);
                }
                scope = scopes[raw].parent;
            }
            return false;
        }

        fn makePinnedClassDescriptorCallee(self: *Transformer, source_member_idx: NodeIndex, reference_scope: ScopeId) Transformer.Error!?NodeIndex {
            if (!needsPinnedClassDescriptorHelper(self, source_member_idx, reference_scope)) return null;
            self.runtime_helpers.class_call_check = true;
            self.class_define_property_used = true;
            const previous = self.current_scope;
            if (!reference_scope.isNone()) self.current_scope = reference_scope;
            defer self.current_scope = previous;
            return try es_helpers.makeRuntimeHelperRef(self, "__classDefineProperty");
        }

        /// method → Object.defineProperty(ClassName.prototype, "method", { configurable: true, writable: true, value: function() {} })
        /// static method → Object.defineProperty(ClassName, "method", { configurable: true, writable: true, value: function() {} })
        fn buildMethodAssignment(self: *Transformer, info: MethodInfo, class_name_span: Span, key_idx: NodeIndex, func_expr: NodeIndex, span: Span, reference_scope: @import("../../semantic/scope.zig").ScopeId) Transformer.Error!NodeIndex {
            try es_helpers.trackKnownHoistedComputedKeyRef(self, key_idx, reference_scope);
            // The emitted function replaces the original method boundary.
            const member = if (info.source_member_idx.isNone()) info.member_idx else info.source_member_idx;
            const named = try @import("../parameter_environment.zig").nameLoweredMember(self, func_expr, member, key_idx, "", reference_scope, span);
            const descriptor = [_]NodeIndex{
                try buildBooleanProp(self, "configurable", true, span),
                try buildBooleanProp(self, "writable", true, span),
                try buildValueProp(self, named, span),
            };
            return defineMember(self, info.source_member_idx, info.is_static, &descriptor, class_name_span, key_idx, info.member_span, span, reference_scope);
        }

        /// Defines the methods and accessors of a class, in the order of the source: of two with one
        /// name the later one counts.
        ///   __classMethods(C.prototype, { a: function() {}, get b() {} }); __classMethods(C, { c: function() {} });
        /// Computed keys are definitions of their own. The caller finds the statements in `scratch`.
        pub fn emitMembers(self: *Transformer, methods: []const MethodInfo, accessors: []const AccessorInfo, class_name_span: Span, span: Span, scope: ScopeId) Transformer.Error!void {
            var literals = [2]Literal{ .{ .is_static = false }, .{ .is_static = true } };
            defer for (&literals) |*literal| literal.members.deinit(self.allocator);
            var method: usize = 0;
            var accessor: usize = 0;
            while (method < methods.len or accessor < accessors.len) {
                const is_method = accessor == accessors.len or
                    (method < methods.len and methods[method].member_span.start <= accessors[accessor].member_span.start);
                if (is_method) {
                    const info = methods[method];
                    method += 1;
                    const lowered = try lowerMethod(self, info, span);
                    if (lowered.function.isNone()) continue;
                    const literal = &literals[@intFromBool(info.is_static)];
                    if (try literalKey(self, lowered.key)) |key| {
                        try literal.append(self, info.member_span, try self.ast.addNode(.{
                            .tag = .object_property,
                            .span = info.member_span,
                            .data = .{ .binary = .{ .left = key, .right = lowered.function, .flags = 0 } },
                        }));
                    } else {
                        try flush(self, literal, class_name_span, span, scope);
                        try self.scratch.append(self.allocator, try buildMethodAssignment(self, info, class_name_span, lowered.key, lowered.function, span, scope));
                    }
                } else {
                    const info = accessors[accessor];
                    accessor += 1;
                    const key_idx = self.readNodeIdx(self.ast.getNode(info.member_idx).data.extra, MethodExtra.key);
                    const function = try buildAccessorFunc(self, info.member_idx, info.source_member_idx, info.generated_setter_parameter, info.generated_setter_value_reference, span, scope);
                    const literal = &literals[@intFromBool(info.is_static)];
                    const key = if (hasAccessorSyntax(self, function, info.is_getter)) try literalKey(self, key_idx) else null;
                    if (key) |name| {
                        try literal.append(self, info.member_span, try accessorOf(self, function, name, info));
                    } else {
                        try flush(self, literal, class_name_span, span, scope);
                        try self.scratch.append(self.allocator, try buildAccessorDefinition(self, info, class_name_span, key_idx, function, span, scope));
                    }
                }
            }
            for (&literals) |*literal| try flush(self, literal, class_name_span, span, scope);
        }

        const Literal = struct {
            is_static: bool,
            members: std.ArrayList(NodeIndex) = .empty,
            span: Span = undefined,

            fn append(literal: *Literal, self: *Transformer, span: Span, member: NodeIndex) Transformer.Error!void {
                if (literal.members.items.len == 0) literal.span = span;
                try literal.members.append(self.allocator, member);
            }
        };

        fn flush(self: *Transformer, literal: *Literal, class_name_span: Span, span: Span, scope: ScopeId) Transformer.Error!void {
            if (literal.members.items.len == 0) return;
            const target = try memberTarget(self, literal.is_static, class_name_span, span, scope);
            const object = try self.ast.addNode(.{ .tag = .object_expression, .span = span, .data = .{ .list = try self.ast.addNodeList(literal.members.items) } });
            literal.members.clearRetainingCapacity();
            self.class_methods_used = true;
            const helper = blk: {
                const previous = self.current_scope;
                if (!scope.isNone()) self.current_scope = scope;
                defer self.current_scope = previous;
                break :blk try es_helpers.makeRuntimeHelperRef(self, "__classMethods");
            };
            try self.scratch.append(self.allocator, try self.ast.addNode(.{
                .tag = .expression_statement,
                .span = literal.span,
                .data = .{ .unary = .{ .operand = try es_helpers.makeCallExpr(self, helper, &.{ target, object }, span), .flags = 0 } },
            }));
        }

        /// The key for an object literal. Null when it is computed, and for `__proto__`, which would
        /// set the prototype of the literal.
        fn literalKey(self: *Transformer, key_idx: NodeIndex) Transformer.Error!?NodeIndex {
            const key = self.ast.getNode(key_idx);
            if (key.tag == .computed_property_key or key.tag == .bigint_literal) return null;
            const name = try self.ast.directStaticKeyName(self.allocator, key_idx) orelse return null;
            defer self.allocator.free(name);
            if (std.mem.eql(u8, name, "__proto__")) return null;
            if (key.tag == .string_literal or key.tag == .numeric_literal or std.mem.indexOfScalar(u8, self.ast.getText(key.span), '\\') != null)
                return try es_helpers.buildDefinePropertyKeyArg(self, key_idx);
            return try es_helpers.makePropertyNameFromSpan(self, key.span);
        }

        /// ES5 writes a setter with exactly one plain parameter. One with a default value has none left.
        fn hasAccessorSyntax(self: *Transformer, function: NodeIndex, is_getter: bool) bool {
            const params = self.ast.functionParamsList(self.ast.getNode(function));
            if (is_getter) return params.len == 0;
            if (params.len != 1) return false;
            const param = self.ast.getNode(@fromBackingInt(self.ast.extra_data.items[params.start]));
            if (param.tag == .binding_identifier) return true;
            return param.tag == .formal_parameter and self.ast.getNode(self.readNodeIdx(param.data.extra, ast_mod.FormalParameterExtra.pattern)).tag == .binding_identifier and
                self.readNodeIdx(param.data.extra, ast_mod.FormalParameterExtra.default).isNone();
        }

        fn accessorOf(self: *Transformer, function: NodeIndex, key: NodeIndex, info: AccessorInfo) Transformer.Error!NodeIndex {
            const extra = self.ast.getNode(function).data.extra;
            const accessor = try self.ast.addNode(.{
                .tag = .method_definition,
                .span = info.member_span,
                .data = .{ .extra = try self.ast.addExtras(&.{
                    @backingInt(key),
                    @backingInt(self.readNodeIdx(extra, ast_mod.FunctionExtra.params)),
                    @backingInt(self.readNodeIdx(extra, ast_mod.FunctionExtra.body)),
                    if (info.is_getter) ast_mod.MethodFlags.is_getter else ast_mod.MethodFlags.is_setter,
                    0,
                    0,
                }) },
            });
            try self.remapCopiedScopeOwner(function, accessor);
            return accessor;
        }

        fn memberTarget(self: *Transformer, is_static: bool, class_name_span: Span, span: Span, scope: ScopeId) Transformer.Error!NodeIndex {
            return if (is_static) self.makeCurrentClassRefAtScope(class_name_span, scope) else buildFreshPrototypeRef(self, class_name_span, span, scope);
        }

        /// getter/setter → Object.defineProperty(target, key, { configurable: true, get/set: function() {} })
        fn buildAccessorDefinition(self: *Transformer, info: AccessorInfo, class_name_span: Span, key_idx: NodeIndex, function: NodeIndex, span: Span, scope: ScopeId) Transformer.Error!NodeIndex {
            try es_helpers.trackKnownHoistedComputedKeyRef(self, key_idx, scope);
            const named = try @import("../parameter_environment.zig").nameLoweredMember(
                self,
                function,
                if (info.source_member_idx.isNone()) info.member_idx else info.source_member_idx,
                key_idx,
                if (info.is_getter) "get " else "set ",
                scope,
                span,
            );
            const property = try self.ast.addNode(.{
                .tag = .object_property,
                .span = info.member_span,
                .data = .{ .binary = .{ .left = try es_helpers.makePropertyName(self, if (info.is_getter) "get" else "set"), .right = named, .flags = 0 } },
            });
            return defineMember(self, info.source_member_idx, info.is_static, &.{ try buildBooleanProp(self, "configurable", true, span), property }, class_name_span, key_idx, info.member_span, span, scope);
        }

        fn defineMember(self: *Transformer, source_member_idx: NodeIndex, is_static: bool, descriptor: []const NodeIndex, class_name_span: Span, key_idx: NodeIndex, member_span: Span, span: Span, scope: ScopeId) Transformer.Error!NodeIndex {
            const object = try self.ast.addNode(.{ .tag = .object_expression, .span = span, .data = .{ .list = try self.ast.addNodeList(descriptor) } });
            const target = try memberTarget(self, is_static, class_name_span, span, scope);
            const key_arg = try es_helpers.buildDefinePropertyKeyArg(self, key_idx);
            const call = if (try makePinnedClassDescriptorCallee(self, source_member_idx, scope)) |helper|
                try es_helpers.makeCallExpr(self, helper, &.{ target, key_arg, object }, span)
            else
                try es_helpers.buildObjectDefinePropertyCall(self, try self.ast.addString("Object"), try self.ast.addString("defineProperty"), target, key_arg, object, span);
            return self.ast.addNode(.{
                .tag = .expression_statement,
                .span = member_span,
                .data = .{ .unary = .{ .operand = call, .flags = 0 } },
            });
        }
    };
}
