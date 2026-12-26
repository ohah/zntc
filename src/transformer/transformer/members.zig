//! Class/object member visitor helpers for Transformer.

const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const ast_mod = @import("../../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const es2015_shorthand = @import("../es2015_shorthand.zig");
const es_helpers = @import("../es_helpers.zig");
const object_super = @import("../object_super.zig");
const styled_components_mod = @import("styled_components.zig");
const transformer_mod = @import("../transformer.zig");
const Transformer = transformer_mod.Transformer;
const Error = Transformer.Error;
const ScopeId = @import("../../semantic/scope.zig").ScopeId;

fn methodComputedKeyScope(self: *Transformer, source_owner: NodeIndex, fallback: ScopeId) ScopeId {
    if (!self.semantic_edit_enabled) return .none;
    // A non-simple method has a separate parameter environment above its
    // body scope. Computed keys execute outside both environments.
    const method = self.ast.getNode(source_owner);
    const params = self.readNodeIdx(method.data.extra, ast_mod.MethodExtra.params);
    if (!params.isNone()) {
        if (self.outputOwnedScope(params)) |parameter_scope| return self.outputScopeParent(parameter_scope);
    }
    if (self.outputOwnedScope(source_owner)) |method_scope| return self.outputScopeParent(method_scope);
    return fallback;
}

fn visitMethodComputedKey(self: *Transformer, key: NodeIndex, scope: ScopeId) Error!NodeIndex {
    if (key.isNone() or self.ast.getNode(key).tag != .computed_property_key) return key;
    const saved_scope = self.current_scope;
    if (self.semantic_edit_enabled) {
        if (scope.isNone()) return giveUp(self, "computed method key has no actual environment", .{});
        self.current_scope = scope;
    }
    defer self.current_scope = saved_scope;
    return self.visitNode(key);
}

fn trackKnownMethodComputedKey(self: *Transformer, key: NodeIndex, scope: ScopeId) Error!void {
    if (self.semantic_edit_enabled)
        try es_helpers.trackKnownHoistedComputedKeyRef(self, key, scope);
}

fn expandBlockRenamedShorthand(self: *Transformer, node: Node) Error!?NodeIndex {
    if (!node.data.binary.right.isNone()) return null;

    const key_idx = node.data.binary.left;
    if (key_idx.isNone()) return null;
    const key_node = self.ast.getNode(key_idx);
    if (key_node.tag != .identifier_reference) return null;

    const new_name = self.renamedNameOf(key_idx) orelse return null;

    // Object shorthand 의 key 는 property 이름이라 원본을 보존해야 하지만,
    // 암시된 value 참조는 이름이 바뀐 binding 을 읽어야 한다: 블록 변수, 필드와 이름이 겹친 생성자의 변수.
    const new_key = try self.copyNodeDirect(key_idx);
    try self.propagateSymbolId(key_idx, new_key);

    // The implied read keeps the source reference (and its scope), as a
    // renamed identifier does: inside a lowered async function the current
    // scope is the generated generator's, where the read is not recorded.
    const new_value = (try self.tryRenameIdentifierLike(key_idx, .identifier_reference)) orelse
        try self.makeUserRefNamed(new_name, key_idx);

    return try self.ast.addNode(.{
        .tag = .object_property,
        .span = node.span,
        .data = .{ .binary = .{
            .left = new_key,
            .right = new_value,
            .flags = node.data.binary.flags,
        } },
    });
}

// method_definition: extra = [key(0), params(1), body(2), flags(3), deco_start(4), deco_len(5)]
// constructor의 parameter property (public x: number) 변환도 처리.
// abstract 메서드는 런타임에 존재하면 안 되므로 완전히 제거.
/// `async m()` / `*m()` / `async *m()` 클래스 메서드를 낮춘다 — class 는 네이티브로
/// 두고 메서드만 바꾼다.
///
/// 왜 별도 경로인가 — 함수 선언/식은 `node_dispatch` 가 각 lowering 으로 보내고,
/// 객체 리터럴 메서드는 `es2015_object_methods` 가 `key: function*` 으로 풀어 같은
/// 경로를 타게 한다. 그런데 **클래스 메서드**는 class 가 함수로 낮아질 때(es5)에만
/// 함수식이 되고, class 가 네이티브로 남는 타겟에선 어느 경로도 타지 않아 그대로
/// 샜다 — `async *m()` 은 #4628, `async m()`(es2015·es2016)은 #4699.
///
/// 방식: 메서드의 params/body 로 합성 `function_expression` 을 만들어 **기존 낮추기
/// 경로에 그대로 태운 뒤**, 그 결과의 params/body 를 메서드로 되돌린다. `yield*` →
/// `__asyncDelegator` 재작성과 `await` → `yield __await` 도 그 경로가 이미 한다 —
/// 로직을 복제하지 않는다.
/// 이 메서드를 현재 타겟에서 낮춰야 하는가. 세 축이 **독립**이다 — es2017 은 async 와
/// generator 를 둘 다 네이티브로 갖지만 `async *`(ES2018)는 아니고, es2015·es2016 은
/// generator 는 네이티브지만 async(ES2017)는 아니다.
pub fn methodNeedsAsyncOrGeneratorLowering(self: *const Transformer, flags: u32) bool {
    const is_async = (flags & ast_mod.MethodFlags.is_async) != 0;
    const is_generator = (flags & ast_mod.MethodFlags.is_generator) != 0;
    if (is_async and is_generator) return self.options.unsupported.async_generator;
    if (is_async) return self.options.unsupported.async_await;
    if (is_generator) return self.options.unsupported.generator;
    return false;
}

pub fn lowerAsyncOrGeneratorMethod(self: *Transformer, source_owner: NodeIndex, node: Node) Error!NodeIndex {
    const e = node.data.extra;
    const flags = self.readU32(e, ast_mod.MethodExtra.flags);
    const span = node.span;

    const key_scope = methodComputedKeyScope(self, source_owner, self.current_scope);
    const key = self.readNodeIdx(e, ast_mod.MethodExtra.key);
    const new_key = try visitMethodComputedKey(self, key, key_scope);
    try trackKnownMethodComputedKey(self, new_key, key_scope);
    // 객체 리터럴이 이 메서드에 home 임시 변수를 배정했으면 본문의 `super` 를 그 기준으로
    // 낮춘다 (#4729). 계산된 키는 바깥 문맥이라 키 방문 **뒤에** 켠다.
    const home_saved = object_super.enterMethod(self, object_super.lookup(self, e));
    defer object_super.leaveMethod(self, home_saved);
    const params_idx = self.readNodeIdx(e, ast_mod.MethodExtra.params);
    const body_idx = self.readNodeIdx(e, ast_mod.MethodExtra.body);

    // 메서드 플래그를 함수 플래그로 옮긴다 — 그래야 합성 함수가 원래와 같은 낮추기를 탄다.
    var fn_flags: u32 = 0;
    if ((flags & ast_mod.MethodFlags.is_async) != 0) fn_flags |= ast_mod.FunctionFlags.is_async;
    if ((flags & ast_mod.MethodFlags.is_generator) != 0) fn_flags |= ast_mod.FunctionFlags.is_generator;

    const none = @backingInt(NodeIndex.none);
    const fn_extra = try self.ast.addExtras(&.{
        none, // anonymous
        @backingInt(params_idx),
        @backingInt(body_idx),
        fn_flags,
        none,
    });
    const synth = try self.ast.addNode(.{
        .tag = .function_expression,
        .span = span,
        .data = .{ .extra = fn_extra },
    });
    // #3680 과 같은 이유 — 본문이 클래스의 lexical context 밖(plain `function*`)으로
    // 옮겨지므로 raw `super` 는 SyntaxError 다. visit 동안 추출 컨텍스트를 켜
    // `super.x` 를 `__superGet(Parent.prototype, "x", this)` 로 낮춘다.
    const saved_in_extracted = self.current_super_in_extracted_fn;
    const saved_super_is_static = self.current_super_is_static;
    self.current_super_in_extracted_fn = true;
    if ((flags & ast_mod.MethodFlags.is_static) != 0) self.current_super_is_static = true;
    defer self.current_super_in_extracted_fn = saved_in_extracted;
    defer self.current_super_is_static = saved_super_is_static;

    const saved_owner = self.synthetic_function_source_owner;
    const saved_node = self.synthetic_function_node;
    const saved_scope = self.current_scope;
    self.synthetic_function_source_owner = source_owner;
    self.synthetic_function_node = synth;
    if (self.semantic_edit_enabled) self.current_scope = self.originalFunctionScope(source_owner);
    defer {
        self.synthetic_function_source_owner = saved_owner;
        self.synthetic_function_node = saved_node;
        self.current_scope = saved_scope;
    }
    const lowered = try self.visitNode(synth);
    if (lowered.isNone()) return NodeIndex.none;
    const ln = self.ast.getNode(lowered);

    // 낮추기 결과는 `function(<params>) { return <__asyncGenerator|__async|__generator>(…); }`.
    // 그 params/body 를 그대로 쓰고 메서드에서 async/generator 플래그만 뗀다 —
    // `this`/`arguments` 는 메서드 본문 안에서 평가되므로 의미가 보존된다.
    const new_params = self.readNodeIdx(ln.data.extra, ast_mod.FunctionExtra.params);
    const new_body = self.readNodeIdx(ln.data.extra, ast_mod.FunctionExtra.body);
    const cleared = flags & ~(ast_mod.MethodFlags.is_async | ast_mod.MethodFlags.is_generator);

    return self.addExtraNode(.method_definition, span, &.{
        @backingInt(new_key),                            @backingInt(new_params),
        @backingInt(new_body),                           cleared,
        self.readU32(e, ast_mod.MethodExtra.deco_start), self.readU32(e, ast_mod.MethodExtra.deco_len),
    });
}

pub fn visitMethodDefinition(self: *Transformer, source_owner: NodeIndex, node: Node) Error!NodeIndex {
    const e = node.data.extra;
    const flags = self.readU32(e, ast_mod.MethodExtra.flags);
    const saved_extracted_body = self.in_extracted_fn_body;
    self.in_extracted_fn_body = false;
    defer self.in_extracted_fn_body = saved_extracted_body;
    // async / generator 메서드를 타겟에 맞춰 낮춘다 (#4628 · #4699).
    // getter/setter 는 async/generator 일 수 없으므로 자연히 제외된다.
    if (methodNeedsAsyncOrGeneratorLowering(self, flags) and
        !self.readNodeIdx(e, ast_mod.MethodExtra.body).isNone())
    {
        return lowerAsyncOrGeneratorMethod(self, source_owner, node);
    }
    // abstract 메서드는 타입 전용이므로 완전히 스트리핑
    if (self.options.strip_types and (flags & ast_mod.MethodFlags.is_abstract) != 0) return NodeIndex.none;
    // TS method overload signature: body가 없으면 제거
    if (self.readNodeIdx(e, 2).isNone()) return NodeIndex.none;
    const key_scope = methodComputedKeyScope(self, source_owner, self.current_scope);
    const key = self.readNodeIdx(e, ast_mod.MethodExtra.key);
    const new_key = try visitMethodComputedKey(self, key, key_scope);
    try trackKnownMethodComputedKey(self, new_key, key_scope);
    // 메서드(객체 리터럴 메서드·getter 포함)는 자기 `this` 를 가진다 — static 초기값·static 블록
    // 안에서도 클래스 이름으로 치환하면 안 된다. 계산된 키는 바깥 `this` 라 키 방문 **뒤에** 올린다 (#4801).
    const in_static_ctx = self.static_block_class_name != null;
    if (in_static_ctx) self.this_depth += 1;
    defer if (in_static_ctx) {
        self.this_depth -= 1;
    };
    // 객체 리터럴이 이 메서드에 home 임시 변수를 배정했으면 그 기준으로 `super` 를 낮춘다.
    // 배정이 없으면(클래스 메서드 등) 바깥 객체 메서드의 home 을 끊는다. 계산된 키의
    // `super` 는 바깥 문맥이라 키 방문 **뒤에** 켠다 (#4729).
    const home_saved = object_super.enterMethod(self, object_super.lookup(self, e));
    defer object_super.leaveMethod(self, home_saved);

    const saved_method_is_static = self.current_method_is_static;
    self.current_method_is_static = (flags & ast_mod.MethodFlags.is_static) != 0;
    defer self.current_method_is_static = saved_method_is_static;

    // 파라미터 방문 — parameter property 감지
    const params_idx_old = self.readNodeIdx(e, 1);
    var params_span = node.span;
    var params_list_old = NodeList{ .start = 0, .len = 0 };
    if (!params_idx_old.isNone()) {
        const pnode = self.ast.getNode(params_idx_old);
        if (pnode.tag == .formal_parameters) {
            params_list_old = pnode.data.list;
            params_span = pnode.span;
        }
    }
    // Method params/body are a function scope. Temps produced by transforms such
    // as `foo() ?? bar` must be declared inside the method body, not at the
    // class/module scope.
    const saved_temp_counter = self.temp_var_counter;
    const saved_scope = self.current_scope;
    if (self.semantic_edit_enabled and self.outputOwnedScope(source_owner) != null)
        self.current_scope = self.originalFunctionScope(source_owner);
    defer self.current_scope = saved_scope;

    const is_ctor = es_helpers.isClassConstructorMethod(self, source_owner, node);
    // Parameter initializers use this function's new.target context too.
    const saved_new_target_ctx = self.new_target_ctx;
    if (self.options.unsupported.new_target) {
        self.new_target_ctx = if (is_ctor) .constructor else .method;
    }
    defer self.new_target_ctx = saved_new_target_ctx;

    // arrow this/arguments 캡처: method도 자체 this 바인딩을 가짐 (visitFunction과 동일)
    const capture_frame = es_helpers.pushCaptureFrame(self);
    if (is_ctor) {
        const class_owner = es_helpers.classConstructorOwner(self, source_owner, node).?;
        self.native_parameter_this_snapshot_allowed = self.ast.readExtraNode(self.ast.getNode(class_owner).data.extra, ast_mod.ClassExtra.super).isNone();
    }
    const saved_native_parameter_list_retained = self.native_parameter_list_retained_for_dynamic_lookup;
    self.native_parameter_list_retained_for_dynamic_lookup = false;
    defer self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameter_list_retained;
    const saved_arrow_depth = self.arrow_this_depth;
    const saved_needs_this = self.needs_this_var;
    const saved_needs_args = self.needs_arguments_var;
    const saved_super_alias = self.super_call_this_alias;
    self.arrow_this_depth = 0;
    self.needs_this_var = false;
    self.needs_arguments_var = false;
    self.super_call_this_alias = false;
    if (self.options.unsupported.arrow and self.options.unsupported.default_params and params_list_old.len > 0) {
        const Params = @import("../es2015_params.zig").ES2015Params(Transformer);
        if (Params.hasDefaultOrRest(self, params_list_old)) {
            const parameter_environment = @import("../parameter_environment.zig");
            const params_have_dynamic_lookup = try parameter_environment.parameterListHasDynamicLookup(self, params_list_old);
            const body_has_dynamic_lookup = try parameter_environment.functionBodyHasDynamicLookup(
                self,
                self.current_scope,
                self.readNodeIdx(e, ast_mod.MethodExtra.body),
            );
            self.native_parameter_list_retained_for_dynamic_lookup =
                params_have_dynamic_lookup or body_has_dynamic_lookup;
        }
    }
    const param_capture_use_start = self.lexical_capture_uses.items.len;
    var pp = blk: {
        const saved_parameter_scope = self.current_scope;
        defer self.current_scope = saved_parameter_scope;
        if (!params_idx_old.isNone()) {
            if (self.outputOwnedScope(params_idx_old)) |parameter_scope| self.current_scope = parameter_scope;
        }
        break :blk try self.visitParamsCollectProperties(params_list_old);
    };
    defer pp.prop_names.deinit(self.allocator);
    // Native parameter initializers cannot see the body's `var`s: temps they
    // allocate stay with the enclosing function, as an arrow's do (#5552).
    const body_temp_start = if (!self.options.unsupported.default_params or self.native_parameter_list_retained_for_dynamic_lookup)
        self.temp_var_counter
    else
        saved_temp_counter;
    const param_needs_this = self.needs_this_var;
    const param_needs_arguments = self.needs_arguments_var;
    const param_needs_new_target = self.hasLexicalCaptureSince(param_capture_use_start, capture_frame.active_frame, .new_target_value);
    // V7 fix: object literal method 의 super 는 home object [[Prototype]]=Object.prototype
    // 기준이라 outer class super 와 무관. 이 method 가 object literal 의 일부이면
    // (in_object_literal_depth>0) super context 5종을 reset 한다. class method 면 no-op.
    const saved_super_class_v7 = self.current_super_class;
    const saved_super_class_old_idx_v7 = self.current_super_class_old_idx;
    const saved_super_is_static_v7 = self.current_super_is_static;
    const saved_super_static_receiver_v7 = self.current_super_static_receiver;
    const saved_super_in_extracted_fn_v7 = self.current_super_in_extracted_fn;
    if (self.in_object_literal_depth > 0) {
        self.current_super_class = null;
        self.current_super_class_old_idx = .none;
        self.current_super_is_static = false;
        self.current_super_static_receiver = null;
        self.current_super_in_extracted_fn = false;
    }
    defer self.current_super_class = saved_super_class_v7;
    defer self.current_super_class_old_idx = saved_super_class_old_idx_v7;
    defer self.current_super_is_static = saved_super_is_static_v7;
    defer self.current_super_static_receiver = saved_super_static_receiver_v7;
    defer self.current_super_in_extracted_fn = saved_super_in_extracted_fn_v7;

    var derived_capture: @import("../transformer.zig").NativeFieldCapturePlan = .{};
    const saved_native_capture = self.native_field_capture_plan;
    defer self.native_field_capture_plan = saved_native_capture;
    const timing_plan = self.native_constructor_timing_plans.get(@backingInt(self.capture_scope));
    const owns_derived_capture = timing_plan != null or try @import("../native_derived_this.zig").needsCell(self, source_owner, node);
    if (owns_derived_capture) {
        const plan = if (saved_native_capture) |existing| if (existing.scope == self.capture_scope) existing else &derived_capture else &derived_capture;
        plan.scope = self.capture_scope;
        plan.derived = true;
        plan.initialize_on_super = true;
        self.native_field_capture_plan = plan;
        try @import("semantic_edit.zig").ensureNativeConstructorCaptureBinding(self, plan, node.span);
    }

    var new_body = blk: {
        const source_body = self.readNodeIdx(e, 2);
        if (timing_plan == null) break :blk try self.visitBodyWorkletAware(source_body);
        const scope = self.capture_scope;
        const body_scope = try @import("../native_constructor_body_scope.zig").prepare(self, source_body, scope);
        const cells = try @import("../native_constructor_function_cells.zig").prepare(self, source_body, params_idx_old, scope, body_scope);
        var statements: std.ArrayList(NodeIndex) = .empty;
        defer statements.deinit(self.allocator);
        for (0..cells.entry_initializers.len) |i| try statements.append(self.allocator, self.ast.readExtraNode(cells.entry_initializers.start, @intCast(i)));
        for (0..cells.remaining_body.len) |i| try statements.append(self.allocator, self.ast.readExtraNode(cells.remaining_body.start, @intCast(i)));
        self.ast.nodes.items[@backingInt(source_body)].data.list = try self.ast.addNodeList(statements.items);
        const visited = try self.visitBodyWorkletAware(source_body);
        const capture = self.native_field_capture_plan.?;
        const declaration = self.ast.getNode(capture.this_declaration);
        const declarators = self.readU32(declaration.data.extra, 1);
        const actual_declarator: NodeIndex = @fromBackingInt(self.ast.extra_data.items[declarators]);
        const binding = self.readNodeIdx(self.ast.getNode(actual_declarator).data.extra, 0);
        const alias: es_helpers.TempIdentityCapture = .{ .span = self.ast.getNode(binding).data.string_ref, .symbol_id = @fromBackingInt(capture.symbol_id.?), .owner_scope = scope };
        const guards = @import("../native_constructor_guard.zig");
        try guards.instrumentSourceTries(self, visited, alias);
        break :blk try guards.wrap(self, visited, cells.storage_declarations, alias, scope, node.span);
    };

    if (owns_derived_capture and self.native_field_capture_plan.? == &derived_capture)
        new_body = try self.prependStatementsToBody(new_body, &.{derived_capture.this_declaration});

    // parameter property: derived class constructor 는 super() 후에, 그 외에는 body 앞에 prepend.
    // 전자에서 prepend 하면 `this` 가 super() 전 접근되어 ReferenceError.
    if (pp.prop_names.items.len > 0 and !new_body.isNone()) {
        if (is_ctor and self.current_super_class != null) {
            new_body = try self.insertParameterPropertyAssignmentsAfterSuper(new_body, pp.prop_names.items);
        } else {
            new_body = try self.insertParameterPropertyAssignments(new_body, pp.prop_names.items);
        }
    }

    // arrow가 this/arguments를 사용했으면 var _this = this; 등 삽입
    const needs_new_target_capture = self.hasLexicalCapture(capture_frame.active_frame, .new_target_value);
    if (self.options.unsupported.arrow and !new_body.isNone() and
        (self.needs_this_var or self.needs_arguments_var or needs_new_target_capture))
    {
        var capture_stmts: [3]NodeIndex = undefined;
        var capture_count: usize = 0;

        const field_owns_this = if (self.native_field_capture_plan) |plan|
            plan.scope == self.capture_scope and !plan.this_declaration.isNone()
        else
            false;
        if (self.needs_this_var and !field_owns_this) {
            const this_init = try self.ast.addNode(.{
                .tag = .this_expression,
                .span = node.span,
                .data = .{ .none = 0 },
            });
            capture_stmts[capture_count] = try self.buildVarDecl("_this", this_init, node.span);
            try self.bindLexicalCapture(capture_stmts[capture_count], .this_value);
            capture_count += 1;
        }
        if (self.needs_arguments_var) {
            const args_init = try self.makeCapturedArgumentsInit();
            capture_stmts[capture_count] = try self.buildVarDecl("_arguments", args_init, node.span);
            try self.bindLexicalCapture(capture_stmts[capture_count], .arguments_value);
            capture_count += 1;
        }
        if (needs_new_target_capture) {
            capture_stmts[capture_count] = try es_helpers.buildNewTargetCapture(self, node.span);
            capture_count += 1;
        }

        try es_helpers.recordParameterCaptures(self, capture_stmts[0..capture_count], param_needs_this, param_needs_arguments, param_needs_new_target);

        new_body = try self.prependStatementsToBody(new_body, capture_stmts[0..capture_count]);
    }

    if (self.temp_var_counter > body_temp_start and !new_body.isNone()) {
        new_body = if (self.semantic_edit_enabled)
            try self.hoistTempVarsInOriginalFunction(new_body, body_temp_start, node.span)
        else
            try self.hoistTempVars(new_body, body_temp_start, node.span);
    }
    self.temp_var_counter = body_temp_start;

    self.arrow_this_depth = saved_arrow_depth;
    self.needs_this_var = saved_needs_this;
    self.needs_arguments_var = saved_needs_args;
    self.super_call_this_alias = saved_super_alias;
    es_helpers.popCaptureFrame(self, capture_frame);

    // experimentalDecorators 모드에서는 decorator를 class 수준에서 처리하므로
    // method_definition에서는 제거한다.
    const new_decos = if (self.options.experimental_decorators)
        NodeList{ .start = 0, .len = 0 }
    else
        try self.visitExtraList(.{ .start = self.readU32(e, 4), .len = self.readU32(e, 5) });
    const old_body_idx = self.readNodeIdx(e, 2);
    const new_params_node = try self.ast.addFormalParameters(pp.new_params, params_span);
    try self.remapCopiedScopeOwner(params_idx_old, new_params_node);
    const result = try self.addExtraNode(.method_definition, node.span, &.{
        @backingInt(new_key), @backingInt(new_params_node), @backingInt(new_body),
        self.readU32(e, 3),   new_decos.start,              new_decos.len,
    });

    // A plugin can consume this method and create an ordinary function.
    // Publish its existing exact owner before handing the result to it.
    try self.remapCopiedScopeOwner(source_owner, result);

    // Plugin dispatch: worklet 등 AST 플러그인 적용
    // method_definition은 object/class 내부에 있으므로 IIFE 교체는 불가.
    // 대신 워크릿 플러그인이 method body 기반으로 function_expression을 생성하여
    // object_property value로 교체할 수 있도록 정보를 전달한다.
    const is_auto_worklet = self.plugins.worklet.auto_next;
    // method 이름 추출 (key가 identifier인 경우)
    const method_name: ?[]const u8 = blk: {
        const key_idx = self.readNodeIdx(e, 0);
        if (key_idx.isNone()) break :blk null;
        const key_node = self.ast.getNode(key_idx);
        if (key_node.tag == .identifier_reference) {
            break :blk self.ast.getText(key_node.span);
        }
        break :blk null;
    };
    if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(source_owner, result);
    if (try self.dispatchFunctionPlugins(result, .{
        .node_idx = result,
        .node_tag = .method_definition,
        .name = method_name,
        .body_idx = new_body,
        .params = pp.new_params,
        .original_params = params_list_old,
        .original_body_idx = old_body_idx,
        .flags = flags,
        .source_path = self.options.jsx_filename,
        .is_auto_worklet = is_auto_worklet,
    }, self.functionListInsertionScope(source_owner))) |replacement| {
        return replacement;
    }

    return result;
}

// property_definition: extra = [key, init_val, flags, deco_start, deco_len]
// abstract 프로퍼티 (flags bit5=0x20) 및 declare 필드 (flags bit6=0x40)는
// 런타임에 존재하면 안 되므로 완전히 제거.
// declare 필드가 남으면 undefined로 초기화되어 의미가 바뀜.
pub fn visitPropertyDefinition(self: *Transformer, source_owner: NodeIndex, node: Node) Error!NodeIndex {
    const e = node.data.extra;
    const flags = self.readU32(e, 2);
    // abstract, declare, 초깃값 없는 Flow variance 는 타입 전용이므로 완전히 스트리핑
    if (self.options.strip_types and (flags & ast_mod.PropertyFlags.type_only) != 0) return NodeIndex.none;
    const name_cell = @import("../retained_class_keys.zig").cellFor(self, self.readNodeIdx(e, 0));
    var new_key = try self.visitNode(self.readNodeIdx(e, 0));
    if (name_cell) |cell| new_key = try @import("../retained_class_keys.zig").memoize(self, cell, new_key, node.span);
    if (self.semantic_edit_enabled)
        try es_helpers.trackKnownHoistedComputedKeyRef(self, new_key, self.current_scope);
    var new_value = blk: {
        const env = if (self.options.unsupported.arrow and !self.options.unsupported.class) es_helpers.pushArrowEnv(self) else null;
        defer if (env) |saved| es_helpers.popArrowEnv(self, saved);
        const saved_name_cell = self.retained_field_name_cell;
        self.retained_field_name_cell = name_cell;
        defer self.retained_field_name_cell = saved_name_cell;
        const saved_frame = self.retained_field_initializer_frame;
        const saved_static = self.retained_field_initializer_static;
        const saved_plan = self.retained_field_this_plan;
        const saved_target = self.new_target_ctx;
        defer {
            self.retained_field_initializer_frame = saved_frame;
            self.retained_field_initializer_static = saved_static;
            self.retained_field_this_plan = saved_plan;
            self.new_target_ctx = saved_target;
        }
        if (env != null) {
            self.retained_field_initializer_frame = self.capture_frame;
            self.retained_field_initializer_static = flags & ast_mod.PropertyFlags.is_static != 0;
            self.retained_field_this_plan = null;
            self.new_target_ctx = .field_initializer;
        }
        break :blk try self.visitNode(self.readNodeIdx(e, 1));
    };
    new_value = try @import("../native_constructor_timing.zig").fieldValue(self, source_owner, new_key, new_value, if (name_cell) |cell| cell.capture else null, node.span);
    // styled-components: `class { static Child = styled.div\`\` }` 의 value 가 styled
    // tagged template 이면 field key 를 displayName 으로 사용해 wrap. 인스턴스 필드도
    // 동일하게 처리 (드물지만 가능). objectProperty 패턴 재사용.
    if (!new_key.isNone() and styled_components_mod.shouldAttemptWrap(self, new_value)) {
        if (styled_components_mod.objectPropertyKeyName(self, new_key)) |key_name| {
            new_value = try styled_components_mod.wrapStyledTagInExpr(self, new_value, key_name);
        }
    }
    // experimentalDecorators 모드에서는 decorator를 class 수준에서 처리하므로
    // property_definition에서는 제거한다.
    const new_decos = if (self.options.experimental_decorators)
        NodeList{ .start = 0, .len = 0 }
    else
        try self.visitExtraList(.{ .start = self.readU32(e, 3), .len = self.readU32(e, 4) });
    const result = try self.addExtraNode(.property_definition, node.span, &.{
        @backingInt(new_key), @backingInt(new_value), self.readU32(e, 2),
        new_decos.start,      new_decos.len,
    });
    try @import("../native_private_field_certificate.zig").record(self, .field_copy, source_owner, result);
    return result;
}

// accessor_property: extra = [key, init_val, flags, deco_start, deco_len]
pub fn visitAccessorProperty(self: *Transformer, node: Node) Error!NodeIndex {
    const e = node.data.extra;
    const flags = self.readU32(e, 2);
    // abstract/declare accessor는 타입 전용이므로 완전히 스트리핑
    if (self.options.strip_types and (flags & ast_mod.PropertyFlags.type_only) != 0) return NodeIndex.none;
    const new_key = try self.visitNode(self.readNodeIdx(e, 0));
    if (self.semantic_edit_enabled)
        try es_helpers.trackKnownHoistedComputedKeyRef(self, new_key, self.current_scope);
    var new_value = try self.visitNode(self.readNodeIdx(e, 1));
    // styled-components: property_definition 와 동일 — accessor 필드도 init 이 styled
    // tagged template 이면 wrap. 드물지만 symmetry.
    if (!new_key.isNone() and styled_components_mod.shouldAttemptWrap(self, new_value)) {
        if (styled_components_mod.objectPropertyKeyName(self, new_key)) |key_name| {
            new_value = try styled_components_mod.wrapStyledTagInExpr(self, new_value, key_name);
        }
    }
    const new_decos = if (self.options.experimental_decorators)
        NodeList{ .start = 0, .len = 0 }
    else
        try self.visitExtraList(.{ .start = self.readU32(e, 3), .len = self.readU32(e, 4) });
    return self.addExtraNode(.accessor_property, node.span, &.{
        @backingInt(new_key), @backingInt(new_value), self.readU32(e, 2),
        new_decos.start,      new_decos.len,
    });
}

/// object_property: binary = { left=key, right=value, flags }
pub fn visitObjectProperty(self: *Transformer, idx: NodeIndex, node: Node) Error!NodeIndex {
    // ES2015: shorthand property 확장 ({ x } → { x: x })
    // The value of a define has no name, either.
    if (node.data.binary.right.isNone() and (self.options.unsupported.object_extensions or
        try @import("define.zig").defineValueAt(self, node.data.binary.left) != null or
        try @import("../host_names.zig").readsRequire(self, node.data.binary.left)))
    {
        return es2015_shorthand.ES2015Shorthand(Transformer).expandShorthand(self, node);
    }
    // A namespace export shorthand has one parser node for both its static key
    // and value reference. Replace the value with the semantic member AST while
    // retaining that node as the original property key (`{ x: _N.x }`).
    if (node.data.binary.right.isNone()) {
        if (try self.namespaceExportAccess(node.data.binary.left)) |new_value| {
            return self.ast.addNode(.{
                .tag = .object_property,
                .span = node.span,
                .data = .{ .binary = .{
                    .left = node.data.binary.left,
                    .right = new_value,
                    .flags = node.data.binary.flags,
                } },
            });
        }
    }
    if (try expandBlockRenamedShorthand(self, node)) |expanded| return expanded;
    // non-computed key(identifier, string, numeric)는 property 이름이므로
    // block scoping rename 등 변수 치환을 적용하면 안 됨. copyNodeDirect 사용.
    // symbol_id는 항상 전파: shorthand({ x })에서 codegen이 rename을
    // 감지하여 { x: x$1 }로 확장하는 데 필요. non-shorthand/literal key는
    // codegen이 writeSpan으로 출력하므로 symbol_id가 있어도 무시됨.
    const key_idx = node.data.binary.left;
    const new_key = if (!key_idx.isNone() and self.ast.getNode(key_idx).tag != .computed_property_key)
        try self.copyNodeDirect(key_idx)
    else
        try self.visitNode(key_idx);
    try self.propagateSymbolId(key_idx, new_key);
    // A lowered anonymous class (an IIFE now) is no longer named by its
    // runtime computed key: capture the key once (before the class reads it)
    // and name the class inside its lowering, before its static elements run
    // (#5527).
    const pe = @import("../parameter_environment.zig");
    var keyed = new_key;
    var bound: ?u32 = null;
    if (!new_key.isNone() and try pe.runtimeKeyClass(self, key_idx, node.data.binary.right)) {
        const captured = try pe.captureRuntimeKey(self, self.ast.getNode(new_key).data.unary.operand, node.span);
        keyed = try self.ast.addNode(.{ .tag = .computed_property_key, .span = self.ast.getNode(new_key).span, .data = .{ .unary = .{ .operand = captured.key, .flags = 0 } } });
        bound = try pe.bindRuntimeKeyClassWithProducerId(
            self,
            key_idx,
            node.data.binary.right,
            try es_helpers.makeIdentifierRefFromSpan(self, captured.temp.span),
            captured.temp.temp_producer_id,
        );
    }
    var property_capture_context: ?es_helpers.NativeParameterPropertyCaptureContext = null;
    if (self.native_parameter_initializer_frame != 0 and
        self.native_parameter_initializer_frame == self.capture_frame)
    {
        if (pe.functionRoot(self, node.data.binary.right)) |raw| {
            const source: NodeIndex = @fromBackingInt(raw);
            if (self.ast.getNode(source).tag == .arrow_function_expression) {
                property_capture_context = .{
                    .source = source,
                    .static_name = try pe.keyName(self, key_idx, true),
                    .computed_key = !key_idx.isNone() and self.ast.getNode(key_idx).tag == .computed_property_key,
                };
            }
        }
    }
    var captured_property_arrow: ?es_helpers.NativeParameterPropertyCaptureContext = null;
    var new_value = blk: {
        const saved_property_capture_context = self.native_parameter_property_capture_context;
        defer self.native_parameter_property_capture_context = saved_property_capture_context;
        self.native_parameter_property_capture_context = property_capture_context;
        const value = try self.visitNode(node.data.binary.right);
        if (self.native_parameter_property_capture_context) |context| {
            if (context.capture_created and property_capture_context != null and
                context.source == property_capture_context.?.source)
            {
                captured_property_arrow = context;
            }
        }
        break :blk value;
    };
    new_value = try pe.finishRuntimeKeyClass(self, bound, node.data.binary.right, new_value, true, self.current_scope, node.span);
    if (captured_property_arrow) |context| {
        if (context.static_name) |name| {
            self.runtime_helpers.keep_names = true;
            const name_ref = try es_helpers.makeRuntimeHelperRef(self, "__name");
            const name_value = try es_helpers.buildQuotedKeyLiteral(self, name);
            new_value = try es_helpers.makeCallExpr(self, name_ref, &.{ new_value, name_value }, node.span);
        } else if (context.computed_key) {
            const key = if (!new_key.isNone() and self.ast.getNode(new_key).tag == .computed_property_key)
                self.ast.getNode(new_key).data.unary.operand
            else
                return giveUp(self, "computed native-parameter property lost its key node", .{});
            self.runtime_helpers.to_property_key = true;
            const to_property_key_ref = try es_helpers.makeRuntimeHelperRef(self, "__toPropertyKey");
            const converted_key = try es_helpers.makeCallExpr(self, to_property_key_ref, &.{key}, node.span);
            self.runtime_helpers.keep_names = true;
            self.runtime_helpers.native_parameter_named_property = true;
            const begin_ref = try es_helpers.makeRuntimeHelperRef(self, "__namedProperty");
            const begin = try es_helpers.makeBoolLiteral(self, true);
            const named_key = try es_helpers.makeCallExpr(self, begin_ref, &.{ begin, converted_key }, node.span);
            keyed = try self.ast.addNode(.{
                .tag = .computed_property_key,
                .span = self.ast.getNode(new_key).span,
                .data = .{ .unary = .{ .operand = named_key, .flags = 0 } },
            });
            const finish_ref = try es_helpers.makeRuntimeHelperRef(self, "__namedProperty");
            const finish = try es_helpers.makeBoolLiteral(self, false);
            new_value = try es_helpers.makeCallExpr(self, finish_ref, &.{ finish, new_value }, node.span);
        }
    }
    // styled-components: { One: styled.div`...` } 의 value 가 styled tagged template 이면
    // property key 이름을 displayName 으로 사용해 wrap. variable_declarator 와 동일 패턴.
    if (!new_key.isNone() and styled_components_mod.shouldAttemptWrap(self, new_value)) {
        if (styled_components_mod.objectPropertyKeyName(self, new_key)) |prop_name| {
            new_value = try styled_components_mod.wrapStyledTagInExpr(self, new_value, prop_name);
        }
    }
    if (keyed == key_idx and new_value == node.data.binary.right and self.keepsNode(idx)) return idx;
    return self.ast.addNode(.{
        .tag = .object_property,
        .span = node.span,
        .data = .{ .binary = .{
            .left = keyed,
            .right = new_value,
            .flags = node.data.binary.flags,
        } },
    });
}

/// The variable of `({ x } = v)` can get another name or become a member of a namespace. The
/// property keeps its name: `({ x: x$1 } = v)`, `({ x: _N.x } = v)`.
pub fn visitAssignmentTargetPropertyIdentifier(self: *Transformer, idx: NodeIndex, node: Node) Error!NodeIndex {
    const name = node.data.binary.left;
    const renamed = !name.isNone() and self.renamedNameOf(name) != null;
    if (if (renamed) try self.visitNode(name) else try self.namespaceExportAccess(name)) |member_target| {
        const target = if (node.data.binary.right.isNone()) member_target else blk: {
            const default_value = try self.visitNode(node.data.binary.right);
            break :blk try self.ast.addNode(.{
                .tag = .assignment_target_with_default,
                .span = node.span,
                .data = .{ .binary = .{
                    .left = member_target,
                    .right = default_value,
                    .flags = 0,
                } },
            });
        };
        return self.ast.addNode(.{
            .tag = .assignment_target_property_property,
            .span = node.span,
            .data = .{ .binary = .{
                .left = if (renamed) try es_helpers.makePropertyNameAt(self, self.ast.getNode(name).data.string_ref, self.ast.getNode(name).span) else name,
                .right = target,
                .flags = 0,
            } },
        });
    }
    return self.visitBinaryNode(idx);
}

/// formal_parameter:
///   extra = [pattern, type_ann, default, flags, deco_start, deco_len]
/// flags: parameter property modifier (public=0x01, private=0x02, protected=0x04, readonly=0x08, override=0x10)
/// parameter property (flags!=0)는 visitFunction/visitMethodDefinition에서 직접 처리하지만,
/// 다른 경로에서 도달할 수 있으므로 방어적으로 처리.
pub fn visitFormalParameter(self: *Transformer, node: Node) Error!NodeIndex {
    const e = node.data.extra;
    const flags = self.readU32(e, 3);
    // parameter property: modifier 제거하고 내부 패턴만 반환
    if (flags != 0) {
        return self.visitNode(self.readNodeIdx(e, 0));
    }
    const pattern_idx = self.readNodeIdx(e, 0);
    const default_idx = self.readNodeIdx(e, 2);
    const saved_initializer_frame = self.native_parameter_initializer_frame;
    const saved_default_root = self.native_parameter_default_root;
    const saved_name_hint = self.native_parameter_name_hint;
    self.native_parameter_initializer_frame = self.capture_frame;
    self.native_parameter_default_root = default_idx;
    self.native_parameter_name_hint = if (!pattern_idx.isNone() and self.ast.getNode(pattern_idx).tag == .binding_identifier)
        self.ast.getText(self.ast.getNode(pattern_idx).data.string_ref)
    else
        null;
    defer {
        self.native_parameter_initializer_frame = saved_initializer_frame;
        self.native_parameter_default_root = saved_default_root;
        self.native_parameter_name_hint = saved_name_hint;
    }
    // Patterns can contain their own default initializers (destructuring),
    // and both those and the formal parameter's default run before the body.
    const new_pattern = try self.visitNode(pattern_idx);
    const new_default = try self.visitNode(default_idx);
    // Class lowering to ES5 emits the decorators beside the class from the
    // source parameter. Visiting them here too would build a second copy.
    const lowered_decorators = self.options.experimental_decorators and self.options.unsupported.class;
    const new_decos = if (lowered_decorators)
        try self.ast.addNodeList(&.{})
    else
        try self.visitExtraList(.{ .start = self.readU32(e, 4), .len = self.readU32(e, 5) });
    const none = @backingInt(NodeIndex.none);
    return self.addExtraNode(.formal_parameter, node.span, &.{
        @backingInt(new_pattern), none,            @backingInt(new_default), // type_ann 제거
        0,                        new_decos.start, new_decos.len,
    });
}

/// Visit a parameter-list item while marking assignment-pattern initializers
/// as running in the parameter environment. The parser represents common
/// `name = default` parameters directly as `.assignment_pattern` items, so
/// they do not pass through `visitFormalParameter`.
pub fn visitParameterNode(self: *Transformer, idx: NodeIndex) Error!NodeIndex {
    if (idx.isNone()) return .none;
    const node = self.ast.getNode(idx);
    if (node.tag != .assignment_pattern) return self.visitNode(idx);

    const saved_initializer_frame = self.native_parameter_initializer_frame;
    const saved_default_root = self.native_parameter_default_root;
    const saved_name_hint = self.native_parameter_name_hint;
    const left = node.data.binary.left;
    self.native_parameter_initializer_frame = self.capture_frame;
    self.native_parameter_default_root = node.data.binary.right;
    // Arrow cover grammar retains an assignment-target identifier for the
    // binding position even after its assignment becomes a parameter pattern.
    self.native_parameter_name_hint = if (!left.isNone() and
        (self.ast.getNode(left).tag == .binding_identifier or self.ast.getNode(left).tag == .assignment_target_identifier))
        self.ast.getText(self.ast.getNode(left).data.string_ref)
    else
        null;
    defer {
        self.native_parameter_initializer_frame = saved_initializer_frame;
        self.native_parameter_default_root = saved_default_root;
        self.native_parameter_name_hint = saved_name_hint;
    }
    return self.visitBinaryNode(idx);
}

/// Visit a complete parameter list while preserving the parameter environment
/// marker for parser-native assignment-pattern entries.
pub fn visitParameterList(self: *Transformer, params: NodeList) Error!NodeList {
    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);
    var i: u32 = 0;
    while (i < params.len) : (i += 1) {
        const raw = self.ast.extra_data.items[params.start + i];
        const visited = try self.visitParameterNode(@fromBackingInt(@intCast(raw)));
        if (!visited.isNone()) try self.scratch.append(self.allocator, visited);
    }
    return self.ast.addNodeList(self.scratch.items[scratch_top..]);
}
