//! Constructor function helpers for ES2015 class lowering.

const std = @import("std");
const ast_mod = @import("../../parser/ast.zig");
const NodeIndex = ast_mod.NodeIndex;
const token_mod = @import("../../lexer/token.zig");
const Span = token_mod.Span;
const es_helpers = @import("../es_helpers.zig");
const es2015_params = @import("../es2015_params.zig");
const derived_constructors = @import("derived_constructors.zig");

const MethodExtra = ast_mod.MethodExtra;

pub fn Constructors(comptime Transformer: type) type {
    return struct {
        const derived = derived_constructors.DerivedConstructors(Transformer);
        pub const buildAssertThisInitialized = derived.buildAssertThisInitialized;
        const transformDerivedConstructorReturns = derived.transformDerivedConstructorReturns;
        const postProcessDerivedConstructorBody = derived.postProcessDerivedConstructorBody;
        pub const buildDefaultSuperConstructor = derived.buildDefaultSuperConstructor;

        /// function_declaration의 body 앞에 문들을 삽입 (in-place).
        ///
        /// body 포인터만 덮어써서 orphan function_declaration을 남기지 않는다.
        /// 이전 구현은 매 호출마다 새 function_declaration 노드를 만들어 intermediate
        /// function을 `ast.nodes`에 orphan으로 남겼는데, 그 orphan이 pass 2
        /// (`lowerAllFunctionParams`)에서 rest-param `var rest = [].slice.call(...)`
        /// 를 prepend받아 `[var rest, var _this, ...]` 같은 인접 var 쌍을 만들고,
        /// minify의 `mergeAdjacentDecls`가 이를 merge하며 공유된 `var _this` 노드의
        /// list_len을 0으로 비워 live body의 `var _this;` 출력이 `var ;`로 깨지는
        /// 문제가 있었다. body만 교체하면 function_declaration은 단일 인스턴스로
        /// 유지되어 이 경로 자체가 제거된다.
        pub fn prependToFunctionBody(self: *Transformer, func_idx: NodeIndex, stmts: []const NodeIndex) Transformer.Error!NodeIndex {
            const func = self.ast.getNode(func_idx);
            const fe = func.data.extra;
            const body_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[fe + 2]));

            const new_body = try self.prependStatementsToBody(body_idx, stmts);
            self.ast.extra_data.items[fe + 2] = @backingInt(new_body);
            return func_idx;
        }

        /// Field initializers are visited before the constructor body. Hoist
        /// exactly their allocation range into that constructor, then consume
        /// those slots so the enclosing program cannot hoist them again.
        pub fn hoistInstanceFieldTemps(self: *Transformer, func_idx: NodeIndex, before_fields: u32, after_fields: u32, span: Span) Transformer.Error!void {
            if (before_fields == after_fields) return;
            std.debug.assert(self.temp_var_counter >= after_fields and after_fields > before_fields);
            const later_counter = self.temp_var_counter;
            self.temp_var_counter = after_fields;
            errdefer self.temp_var_counter = later_counter;
            const extra = self.ast.getNode(func_idx).data.extra;
            const body = self.ast.readExtraNode(extra, ast_mod.FunctionExtra.body);
            const hoisted = try self.hoistTempVarsInOriginalFunction(body, before_fields, span);
            self.ast.extra_data.items[extra + ast_mod.FunctionExtra.body] = @backingInt(hoisted);
            for (before_fields..after_fields) |index| {
                const counter: u32 = @intCast(index);
                _ = self.temp_span_by_counter.remove(counter);
                _ = self.temp_producer_id_by_counter.remove(counter);
            }
            self.temp_var_counter = if (later_counter > after_fields) later_counter else before_fields;
        }

        /// Whether evaluating a parameter default can run code or read `this`. The order of
        /// anything else relative to the field initializers cannot be observed.
        fn defaultsCanObserveFields(self: *Transformer, params: ast_mod.NodeList) Transformer.Error!bool {
            const Work = struct { node: NodeIndex, in_default: bool };
            var stack: std.ArrayList(Work) = .empty;
            defer stack.deinit(self.allocator);
            for (self.ast.extra_data.items[params.start .. params.start + params.len]) |raw|
                try stack.append(self.allocator, .{ .node = @fromBackingInt(raw), .in_default = false });
            while (stack.pop()) |work| {
                if (work.node.isNone()) continue;
                const node = self.ast.getNode(work.node);
                switch (node.tag) {
                    .function_expression, .function, .arrow_function_expression, .method_definition => continue,
                    .this_expression, .call_expression, .new_expression, .static_member_expression, .computed_member_expression, .private_field_expression, .assignment_expression, .update_expression, .tagged_template_expression, .class_expression, .import_expression, .spread_element => if (work.in_default) return true,
                    else => {},
                }
                const default: NodeIndex = switch (node.tag) {
                    .assignment_pattern => node.data.binary.right,
                    .formal_parameter => self.ast.readExtraNode(node.data.extra, ast_mod.FormalParameterExtra.default),
                    else => .none,
                };
                var children = @import("../../parser/ast_walk.zig").children(self.ast, node);
                while (children.next()) |child|
                    try stack.append(self.allocator, .{ .node = child, .in_default = work.in_default or (!default.isNone() and child == default) });
            }
            return false;
        }

        /// constructor method_definition에서 function_declaration 생성.
        pub fn buildFunctionFromConstructor(self: *Transformer, ctor_idx: NodeIndex, name: NodeIndex, instance_fields: []const NodeIndex, is_derived: bool, field_needs_this: bool, span: Span) Transformer.Error!NodeIndex {
            const saved_extracted_body = self.in_extracted_fn_body;
            self.in_extracted_fn_body = false;
            defer self.in_extracted_fn_body = saved_extracted_body;
            const saved_scope = self.current_scope;
            if (self.semantic_edit_enabled) {
                const key = @backingInt(ctor_idx);
                if (self.transformed_scope_owner_map.get(key) orelse self.scope_owner_map.get(key)) |scope| {
                    self.current_scope = @fromBackingInt(@intCast(scope));
                }
            }
            defer self.current_scope = saved_scope;
            const saved_derived_new_target = self.active_derived_constructor_new_target;
            if (is_derived) {
                const output_name = try es_helpers.resolveScopedSyntheticOutputNameWithGraph(self, "_newTarget", self.current_scope);
                const new_target_name = output_name.name;
                const new_target_binding = try es_helpers.makeExactSyntheticBinding(self, new_target_name);
                const new_target_symbol = try self.declareSyntheticInScope(
                    new_target_binding,
                    span,
                    .variable_var,
                    self.current_scope,
                );
                if (output_name.late) {
                    const symbol_id = new_target_symbol orelse std.debug.panic("late class _newTarget binding has no SymbolId", .{});
                    es_helpers.markScopedLateSyntheticSymbol(
                        self,
                        symbol_id,
                        self.current_scope,
                        .new_target_capture_binding,
                        "_newTarget",
                    );
                }
                // Reserve storage identity before visiting any source super.
                // This is an uninitialized declaration, never an eager this read.
                const this_declaration = try self.buildVarDecl("_this", .none, span);
                try self.bindLexicalCapture(this_declaration, .this_value);
                const this_symbol: ?@import("../../semantic/symbol.zig").SymbolId = if (self.semantic_edit_enabled)
                    @fromBackingInt(self.capture_binding_ids.get((@as(u64, self.capture_frame) << 2) | @backingInt(@import("../transformer.zig").LexicalCaptureKind.this_value)) orelse @panic("derived constructor has no reserved this binding"))
                else
                    null;
                if (self.semantic_edit_enabled) {
                    if (self.semantic_editor.?.symbols.items[@backingInt(this_symbol.?)].scope_id != self.current_scope)
                        @panic("derived this reservation lost its actual constructor scope");
                    try @import("../native_constructor_timing.zig").registerPlacementOwner(self, self.current_scope);
                }
                self.active_derived_constructor_new_target = .{
                    .owner_scope = self.current_scope,
                    .this_declaration = this_declaration,
                    .this_symbol_id = this_symbol,
                    .binding = new_target_binding,
                    .name_span = self.ast.getNode(new_target_binding).data.string_ref,
                    .symbol_id = new_target_symbol,
                    .capture_frame = self.capture_frame,
                };
            }
            defer self.active_derived_constructor_new_target = saved_derived_new_target;
            const ctor = self.ast.getNode(ctor_idx);
            const me = ctor.data.extra;

            const params_list_old = self.ast.functionParamsList(ctor);
            const body_idx: NodeIndex = self.readNodeIdx(me, MethodExtra.body);

            // The caller already opened the constructor's capture frame before
            // visiting deferred field initializers. Reuse it for parameters and
            // body so all `_this` references share one exact binding.

            // derived constructor 안의 this는 super() 전 접근을 런타임에서 검사해야 한다.
            const saved_super_alias = self.super_call_this_alias;
            self.super_call_this_alias = is_derived;
            defer self.super_call_this_alias = saved_super_alias;

            // Parameter initializers also observe the constructor's new.target.
            // Establish the lowered function context before visiting them.
            const saved_new_target_ctx = self.new_target_ctx;
            if (self.options.unsupported.new_target) {
                self.new_target_ctx = .{ .function_named = .{ .span = self.ast.getNode(name).data.string_ref, .node = name } };
            }
            defer self.new_target_ctx = saved_new_target_ctx;

            // TS parameter property(`constructor(public x)`)는 modifier 만 strip 되어 일반 형태로 visit 되지만,
            // 이 경로는 visitMethodDefinition 을 거치지 않으므로 `this.x = x` 삽입을 직접 수행해야 함 (#1471).
            // Pass 2 emits these initializers in the actual constructor body.
            // Move their lexical roots before visiting them: a deferred super
            // already needs the body-owned constructor cells during creation.
            // An engine with native defaults keeps them in the parameter list. What still
            // leaves it there (object rest) is moved with its lowered statements below.
            const native_defaults = !self.options.unsupported.default_params;
            // A base class initializes its fields before its constructor evaluates a default.
            // The fields are initialized by the body here, so such a default follows them.
            if (native_defaults and !is_derived and instance_fields.len > 0 and try defaultsCanObserveFields(self, params_list_old))
                self.options.unsupported.default_params = true;
            errdefer self.options.unsupported.default_params = !native_defaults;
            if (self.semantic_edit_enabled and self.options.unsupported.default_params and
                es2015_params.ES2015Params(Transformer).hasDefaultOrRest(self, params_list_old))
            {
                if (self.outputOwnedScope(self.readNodeIdx(me, MethodExtra.params))) |parameter_scope| {
                    for (self.ast.extra_data.items[params_list_old.start .. params_list_old.start + params_list_old.len]) |raw| {
                        const parameter: NodeIndex = @fromBackingInt(raw);
                        try self.reparentGeneratedBodyScopes(parameter_scope, self.current_scope, parameter);
                        try @import("../class_strict_context.zig").moveSourceReferences(self, parameter, parameter_scope, parameter_scope, self.current_scope);
                    }
                }
            }
            const parameter_temp_start = self.temp_var_counter;
            const param_capture_use_start = self.lexical_capture_uses.items.len;
            var pp = try self.visitParamsCollectProperties(params_list_old);
            defer pp.prop_names.deinit(self.allocator);
            const parameter_temp_end = self.temp_var_counter;
            const param_needs_this = self.needs_this_var;
            const param_needs_arguments = self.needs_arguments_var;
            const param_needs_new_target = self.hasLexicalCaptureSince(param_capture_use_start, self.capture_frame, .new_target_value);
            var param_lowering: ?es2015_params.ES2015Params(Transformer).LowerResult = null;
            if (es2015_params.ES2015Params(Transformer).hasDefaultOrRest(self, pp.new_params)) {
                param_lowering = try es2015_params.ES2015Params(Transformer).lowerConstructorParams(self, pp.new_params, span, .{
                    .ast_owner = self.ast,
                    .function_node = ctor_idx,
                    .params_node = self.readNodeIdx(me, MethodExtra.params),
                    .body_scope = self.current_scope,
                });
            }
            defer if (param_lowering) |*lr| lr.deinit(self.allocator);
            self.options.unsupported.default_params = !native_defaults;

            // Lowered default closures execute in the constructor body. Move
            // their exact lexical roots now, alongside the parameter storage,
            // rather than relying on the final output walk to repair parents.
            if (self.semantic_edit_enabled) {
                if (param_lowering) |lr| {
                    const old_params = self.readNodeIdx(me, MethodExtra.params);
                    if (self.outputOwnedScope(old_params)) |parameter_scope| {
                        for (lr.body_stmts.items) |statement| {
                            try self.reparentGeneratedBodyScopes(parameter_scope, self.current_scope, statement);
                            try @import("../class_strict_context.zig").moveSourceReferences(self, statement, parameter_scope, parameter_scope, self.current_scope);
                        }
                    }
                }
            }

            // A body `var` named like a parameter starts with its value.
            if (param_lowering) |*lr|
                try @import("../transformer/driver.zig").appendParameterBodyVarCopies(self, self.current_scope, self.current_scope, &lr.body_stmts);

            const lowered_params = if (param_lowering) |lr| lr.new_params else pp.new_params;
            const param_stmts = if (param_lowering) |lr| lr.body_stmts.items else &[_]NodeIndex{};
            // Base-class fields run before constructor parameter defaults. The
            // generated lexical capture must run before those fields. Add the
            // field/default/property sequence to the original body first; the
            // body visitor then prepends the single exact capture declaration.
            var base_prefix: std.ArrayList(NodeIndex) = .empty;
            defer base_prefix.deinit(self.allocator);
            if (!is_derived) {
                try base_prefix.appendSlice(self.allocator, instance_fields);
                try base_prefix.appendSlice(self.allocator, param_stmts);
                if (pp.prop_names.items.len > 0) {
                    const pp_list = try self.buildParameterPropertyStatements(pp.prop_names.items);
                    var pp_iter = self.ast.iterateExtraList(pp_list);
                    while (pp_iter.next()) |stmt| try base_prefix.append(self.allocator, stmt);
                }
            }
            var new_body = try visitMethodBodyWithCtxImpl(self, body_idx, span, null, is_derived, param_needs_this, param_needs_arguments, param_needs_new_target, field_needs_this, base_prefix.items);

            if (is_derived) {
                // derived class 의 parameter property `this.x = x` 는 super() 이후에 와야 한다.
                // super() 가 Reflect.construct 로 생성한 새 객체가 인스턴스이고, `this` 는 호출
                // receiver 라 super() 전 할당은 새 인스턴스에 반영되지 않는다.
                // instance_fields 와 합쳐 postProcessDerivedConstructorBody 에서 _this 별칭으로 emit.
                if (pp.prop_names.items.len > 0 and !new_body.isNone()) {
                    const pp_stmts_list = try self.buildParameterPropertyStatements(pp.prop_names.items);
                    const pp_stmts = self.ast.extra_data.items[pp_stmts_list.start .. pp_stmts_list.start + pp_stmts_list.len];
                    const scratch_top = self.scratch.items.len;
                    defer self.scratch.shrinkRetainingCapacity(scratch_top);
                    for (pp_stmts) |raw_idx| try self.scratch.append(self.allocator, @fromBackingInt(@intCast(raw_idx)));
                    for (instance_fields) |f| try self.scratch.append(self.allocator, f);
                    try transformDerivedConstructorReturns(self, new_body);
                    new_body = try postProcessDerivedConstructorBody(self, new_body, param_stmts, self.scratch.items[scratch_top..], span);
                } else {
                    try transformDerivedConstructorReturns(self, new_body);
                    new_body = try postProcessDerivedConstructorBody(self, new_body, param_stmts, instance_fields, span);
                }
            }

            new_body = try self.hoistParameterTempsAndRestore(new_body, parameter_temp_start, parameter_temp_end, span);

            const none = @backingInt(NodeIndex.none);
            const new_params_node = try self.ast.addFormalParameters(lowered_params, span);
            if (self.semantic_edit_enabled)
                try self.remapCopiedScopeOwner(self.readNodeIdx(me, MethodExtra.params), new_params_node);
            const func_extra = try self.ast.addExtras(&.{
                @backingInt(name),
                @backingInt(new_params_node),
                @backingInt(new_body),
                0, // flags (no async/generator)
                none, // return_type
            });
            return self.ast.addNode(.{
                .tag = .function_declaration,
                .span = span,
                .data = .{ .extra = func_extra },
            });
        }

        /// 빈 function declaration (constructor가 없는 경우)
        pub fn buildEmptyFunction(self: *Transformer, name: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            // 빈 body
            const empty_list = try self.ast.addNodeList(&.{});
            const empty_body = try self.ast.addNode(.{
                .tag = .block_statement,
                .span = span,
                .data = .{ .list = empty_list },
            });

            const empty_params = try self.ast.addNodeList(&.{});
            const empty_params_node = try self.ast.addFormalParameters(empty_params, span);
            const none = @backingInt(NodeIndex.none);
            const func_extra = try self.ast.addExtras(&.{
                @backingInt(name),
                @backingInt(empty_params_node),
                @backingInt(empty_body),
                0,
                none,
            });
            return self.ast.addNode(.{
                .tag = .function_declaration,
                .span = span,
                .data = .{ .extra = func_extra },
            });
        }

        /// __extends(Child, Parent) expression_statement 생성.
        /// child_old_idx, parent_old_idx: 원본 AST 노드 인덱스 (symbol_id 전파용).
        pub fn buildExtendsCall(self: *Transformer, child_span: Span, parent_span: Span, child_old_idx: NodeIndex, parent_old_idx: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const extends_ref = try es_helpers.makeRuntimeHelperRef(self, "__extends");
            const child_ref = try self.makeIdentifierRefWithSymbol(child_span, child_old_idx);
            const parent_ref = try self.makeIdentifierRefWithSymbol(parent_span, parent_old_idx);
            const call = try es_helpers.makeCallExpr(self, extends_ref, &.{ child_ref, parent_ref }, span);

            return self.ast.addNode(.{
                .tag = .expression_statement,
                .span = span,
                .data = .{ .unary = .{ .operand = call, .flags = 0 } },
            });
        }

        /// 메서드 body를 방문하면서 arrow this/arguments 캡처를 관리.
        /// visitFunction과 동일한 save/restore/prepend 로직.
        pub fn visitMethodBody(self: *Transformer, body_idx: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            return visitMethodBodyWithCtx(self, body_idx, span, null);
        }

        /// visitMethodBody + new.target 컨텍스트 지정
        pub fn visitMethodBodyWithCtx(self: *Transformer, body_idx: NodeIndex, span: Span, nt_ctx: ?Transformer.NewTargetCtx) Transformer.Error!NodeIndex {
            return visitMethodBodyWithCtxImpl(self, body_idx, span, nt_ctx, false, false, false, false, false, &.{});
        }

        pub fn visitMethodBodyWithParams(self: *Transformer, body_idx: NodeIndex, span: Span, nt_ctx: ?Transformer.NewTargetCtx, param_needs_this: bool, param_needs_arguments: bool, param_needs_new_target: bool) Transformer.Error!NodeIndex {
            return visitMethodBodyWithCtxImpl(self, body_idx, span, nt_ctx, false, param_needs_this, param_needs_arguments, param_needs_new_target, false, &.{});
        }

        /// visitMethodBodyWithCtx의 내부 구현.
        /// derived constructor는 postProcessDerivedConstructorBody가 `var _this;` 선언과
        /// super() 결과 대입을 맡는다. 여기서 arrow 캡처용 `var _this = this;`를 넣으면
        /// super() 전 this 접근이 되어 Babel helper가 "Super constructor may only be called once"를 던진다.
        fn visitMethodBodyWithCtxImpl(
            self: *Transformer,
            body_idx: NodeIndex,
            span: Span,
            nt_ctx: ?Transformer.NewTargetCtx,
            derived_constructor_this_alias: bool,
            param_needs_this: bool,
            param_needs_arguments: bool,
            param_needs_new_target: bool,
            field_needs_this: bool,
            instance_fields: []const NodeIndex,
        ) Transformer.Error!NodeIndex {
            // arrow this state save/restore (일반 함수는 자체 this 바인딩)
            const saved_arrow_depth = self.arrow_this_depth;
            const saved_needs_this = self.needs_this_var;
            const saved_needs_args = self.needs_arguments_var;
            self.arrow_this_depth = 0;
            self.needs_this_var = param_needs_this or field_needs_this;
            self.needs_arguments_var = param_needs_arguments;

            // new.target context
            const saved_nt = self.new_target_ctx;
            if (nt_ctx) |ctx| self.new_target_ctx = ctx;
            defer self.new_target_ctx = saved_nt;

            const saved_temp_counter = self.temp_var_counter;

            var new_body = try self.visitNode(body_idx);
            // Field initializers execute after parameter evaluation and the
            // capture declarations, but before original constructor statements.
            // Insert them before adding those generated prefixes.
            if (instance_fields.len > 0 and !new_body.isNone())
                new_body = try self.prependStatementsToBody(new_body, instance_fields);

            const needs_new_target_capture = self.hasLexicalCapture(self.capture_frame, .new_target_value);
            // Lowered arrows or extracted bodies need aliases in the original
            // constructor scope. `new.target` is independent of the delayed
            // derived-constructor `this` alias and is safe before `super()`.
            if (!new_body.isNone() and
                ((self.options.unsupported.arrow and (self.needs_this_var or self.needs_arguments_var)) or needs_new_target_capture))
            {
                var capture_stmts: [3]NodeIndex = undefined;
                var capture_count: usize = 0;

                if (self.needs_this_var and !derived_constructor_this_alias) {
                    const this_init = try self.ast.addNode(.{
                        .tag = .this_expression,
                        .span = span,
                        .data = .{ .none = 0 },
                    });
                    capture_stmts[capture_count] = try self.buildVarDecl("_this", this_init, span);
                    try self.bindLexicalCapture(capture_stmts[capture_count], .this_value);
                    capture_count += 1;
                }
                if (self.needs_arguments_var) {
                    const args_init = try self.makeCapturedArgumentsInit();
                    capture_stmts[capture_count] = try self.buildVarDecl("_arguments", args_init, span);
                    try self.bindLexicalCapture(capture_stmts[capture_count], .arguments_value);
                    capture_count += 1;
                }
                var has_new_target_capture_statement = false;
                if (needs_new_target_capture) {
                    const capture = try es_helpers.buildNewTargetCapture(self, span);
                    if (!capture.isNone()) {
                        capture_stmts[capture_count] = capture;
                        capture_count += 1;
                        has_new_target_capture_statement = true;
                    }
                }

                if (derived_constructor_this_alias) {
                    // A derived constructor never synthesizes `_this = this`
                    // before super(). Only arguments/new.target captures can
                    // move before defaults; `_this` remains uninitialized
                    // until the super-call assignment.
                    try es_helpers.recordParameterCapturesWithPresence(self, capture_stmts[0..capture_count], .{
                        false, self.needs_arguments_var, has_new_target_capture_statement,
                    }, .{ false, param_needs_arguments, param_needs_new_target and has_new_target_capture_statement });
                } else {
                    try es_helpers.recordParameterCaptures(self, capture_stmts[0..capture_count], param_needs_this, param_needs_arguments, param_needs_new_target);
                }

                new_body = try self.prependStatementsToBody(new_body, capture_stmts[0..capture_count]);
            }

            if (self.temp_var_counter > saved_temp_counter and !new_body.isNone()) {
                new_body = try self.hoistTempVarsInOriginalFunction(new_body, saved_temp_counter, span);
            }
            self.temp_var_counter = saved_temp_counter;

            self.arrow_this_depth = saved_arrow_depth;
            self.needs_this_var = saved_needs_this;
            self.needs_arguments_var = saved_needs_args;

            return new_body;
        }
    };
}
