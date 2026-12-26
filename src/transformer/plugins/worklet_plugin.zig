//! Reanimated Worklet Plugin
//!
//! "worklet" 디렉티브가 있는 함수를 감지하고,
//! __workletHash, __closure, __initData 프로퍼티 할당을 주입한다.
//!
//! function_declaration (statement 위치) → trailing_nodes로 뒤에 삽입
//! function_expression (expression 위치) → IIFE factory로 감싸서 교체
//!
//! Auto-workletization:
//!   scheduleOnUI, runOnUI, runOnJS 등 알려진 함수의 인자를 자동 worklet 변환.
//!   'worklet' 디렉티브 없이도 FunctionInfo.is_auto_worklet == true이면 변환.

const std = @import("std");
const wyhash = @import("../../util/wyhash.zig");
const ast_mod = @import("../../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Span = @import("../../lexer/token.zig").Span;
const ast_plugin = @import("../ast_plugin.zig");
const AstTransformCtx = ast_plugin.AstTransformCtx;
const FunctionInfo = ast_plugin.FunctionInfo;
const worklet_mod = @import("../transformer/worklet.zig");
const es_helpers = @import("../es_helpers.zig");
const cooked_name = @import("../cooked_name.zig");
const plugin_mod = @import("../../bundler/ports/plugin.zig");
const Plugin = plugin_mod.Plugin;
const PluginError = plugin_mod.PluginError;
const AutoWorkletCallee = plugin_mod.AutoWorkletCallee;
const Transformer = @import("../transformer.zig").Transformer;

const METHOD_FLAG_STATIC = ast_mod.MethodFlags.is_static;
const METHOD_FLAG_GETTER = ast_mod.MethodFlags.is_getter;
const METHOD_FLAG_SETTER = ast_mod.MethodFlags.is_setter;
const METHOD_FLAG_ASYNC = ast_mod.MethodFlags.is_async;
const METHOD_FLAG_GENERATOR = ast_mod.MethodFlags.is_generator;

pub fn plugin() Plugin {
    return .{
        .name = "reanimated-worklet",
        .onFunction = onFunction,
        .autoWorkletCallees = &auto_worklet_callees,
        .visitor = .{
            .on_program = onProgram,
            .on_object_expression = onObjectExpression,
            .on_call_expression = onCallExpression,
            .on_class_declaration = onClassDeclaration,
            .on_class_expression = onClassDeclaration,
        },
    };
}

/// Reanimated/Worklets auto-workletization 대상 함수 목록.
/// Babel react-native-worklets/plugin과 동일.
const auto_worklet_callees = [_]AutoWorkletCallee{
    // Scheduling functions (arg 0) — Babel plugin reanimatedFunctionHooks
    .{ .name = "runOnUI" },
    .{ .name = "runOnUISync" },
    .{ .name = "runOnUIAsync" },
    .{ .name = "scheduleOnUI" },
    .{ .name = "executeOnUIRuntimeSync" },
    // NOTE: runOnJS(fn)은 JS thread에서 실행할 함수를 받는 것이라 worklet이 아님 — 제외.
    // Scheduling functions (arg 1)
    .{ .name = "runOnRuntime", .arg_indices = .{ 1, 0xFF, 0xFF, 0xFF } },
    .{ .name = "runOnRuntimeSync", .arg_indices = .{ 1, 0xFF, 0xFF, 0xFF } },
    .{ .name = "runOnRuntimeAsync", .arg_indices = .{ 1, 0xFF, 0xFF, 0xFF } },
    .{ .name = "scheduleOnRuntime", .arg_indices = .{ 1, 0xFF, 0xFF, 0xFF } },
    .{ .name = "runOnRuntimeSyncWithId", .arg_indices = .{ 1, 0xFF, 0xFF, 0xFF } },
    .{ .name = "scheduleOnRuntimeWithId", .arg_indices = .{ 1, 0xFF, 0xFF, 0xFF } },
    // Hooks (arg 0)
    .{ .name = "useFrameCallback" },
    .{ .name = "useAnimatedStyle" },
    .{ .name = "useAnimatedProps" },
    .{ .name = "createAnimatedPropAdapter" },
    .{ .name = "useDerivedValue" },
    // Object hooks — 객체 리터럴 인자의 property value도 worklet으로 변환
    .{ .name = "useAnimatedScrollHandler", .accept_object = true },
    // Gesture Handler object hooks (gestureHandlerAutoworkletization.ts:41-51)
    .{ .name = "useTapGesture", .accept_object = true },
    .{ .name = "usePanGesture", .accept_object = true },
    .{ .name = "usePinchGesture", .accept_object = true },
    .{ .name = "useRotationGesture", .accept_object = true },
    .{ .name = "useFlingGesture", .accept_object = true },
    .{ .name = "useLongPressGesture", .accept_object = true },
    .{ .name = "useNativeGesture", .accept_object = true },
    .{ .name = "useManualGesture", .accept_object = true },
    .{ .name = "useHoverGesture", .accept_object = true },
    // useAnimatedReaction (args 0 and 1)
    .{ .name = "useAnimatedReaction", .arg_indices = .{ 0, 1, 0xFF, 0xFF } },
    // Animation callbacks
    .{ .name = "withTiming", .arg_indices = .{ 2, 0xFF, 0xFF, 0xFF } },
    .{ .name = "withSpring", .arg_indices = .{ 2, 0xFF, 0xFF, 0xFF } },
    .{ .name = "withDecay", .arg_indices = .{ 1, 0xFF, 0xFF, 0xFF } },
    .{ .name = "withRepeat", .arg_indices = .{ 3, 0xFF, 0xFF, 0xFF } },
    // Gesture handler method callbacks — receiver 검증 필수 (임의 `.onStart()` 오인 방지).
    // Babel plugin의 isGestureObjectEventCallbackMethod 참고: `Gesture.Foo()[.method()*].onX(cb)` 패턴만 매칭.
    .{ .name = "onBegin", .is_method = true, .receiver_kind = .gesture_object },
    .{ .name = "onStart", .is_method = true, .receiver_kind = .gesture_object },
    .{ .name = "onEnd", .is_method = true, .receiver_kind = .gesture_object },
    .{ .name = "onFinalize", .is_method = true, .receiver_kind = .gesture_object },
    .{ .name = "onUpdate", .is_method = true, .receiver_kind = .gesture_object },
    .{ .name = "onChange", .is_method = true, .receiver_kind = .gesture_object },
    .{ .name = "onTouchesDown", .is_method = true, .receiver_kind = .gesture_object },
    .{ .name = "onTouchesMove", .is_method = true, .receiver_kind = .gesture_object },
    .{ .name = "onTouchesUp", .is_method = true, .receiver_kind = .gesture_object },
    .{ .name = "onTouchesCancelled", .is_method = true, .receiver_kind = .gesture_object },
    // Layout Animation callback — receiver 검증 필수 (임의 .withCallback() 오인 방지).
    // `FadeIn.withCallback(cb)`, `new FadeIn().withCallback(cb)`, `FadeIn.build().withCallback(cb)` 등.
    .{ .name = "withCallback", .is_method = true, .receiver_kind = .layout_animation },
};

/// Layout Animation 클래스 이름 집합.
/// Reanimated의 EntryExit 애니메이션 + Layout Transition.
/// Babel plugin(src/layoutAnimationAutoworkletization.ts)과 동일.
pub const LAYOUT_ANIMATION_CLASSES = [_][]const u8{
    // EntryExit animations
    "BounceIn",            "BounceInDown",      "BounceInLeft",
    "BounceInRight",       "BounceInUp",        "BounceOut",
    "BounceOutDown",       "BounceOutLeft",     "BounceOutRight",
    "BounceOutUp",         "FadeIn",            "FadeInDown",
    "FadeInLeft",          "FadeInRight",       "FadeInUp",
    "FadeOut",             "FadeOutDown",       "FadeOutLeft",
    "FadeOutRight",        "FadeOutUp",         "FlipInEasyX",
    "FlipInEasyY",         "FlipInXDown",       "FlipInXUp",
    "FlipInYLeft",         "FlipInYRight",      "FlipOutEasyX",
    "FlipOutEasyY",        "FlipOutXDown",      "FlipOutXUp",
    "FlipOutYLeft",        "FlipOutYRight",     "LightSpeedInLeft",
    "LightSpeedInRight",   "LightSpeedOutLeft", "LightSpeedOutRight",
    "PinwheelIn",          "PinwheelOut",       "RollInLeft",
    "RollInRight",         "RollOutLeft",       "RollOutRight",
    "RotateInDownLeft",    "RotateInDownRight", "RotateInUpLeft",
    "RotateInUpRight",     "RotateOutDownLeft", "RotateOutDownRight",
    "RotateOutUpLeft",     "RotateOutUpRight",  "SlideInDown",
    "SlideInLeft",         "SlideInRight",      "SlideInUp",
    "SlideOutDown",        "SlideOutLeft",      "SlideOutRight",
    "SlideOutUp",          "StretchInX",        "StretchInY",
    "StretchOutX",         "StretchOutY",       "ZoomIn",
    "ZoomInDown",          "ZoomInEasyDown",    "ZoomInEasyUp",
    "ZoomInLeft",          "ZoomInRight",       "ZoomInRotate",
    "ZoomInUp",            "ZoomOut",           "ZoomOutDown",
    "ZoomOutEasyDown",     "ZoomOutEasyUp",     "ZoomOutLeft",
    "ZoomOutRight",        "ZoomOutRotate",     "ZoomOutUp",
    // Layout transitions
    "Layout",              "LinearTransition",  "SequencedTransition",
    "FadingTransition",    "JumpingTransition", "CurvedTransition",
    "EntryExitTransition",
};

/// Reanimated web 플랫폼 체크 함수 — `substituteWebPlatformChecks` 옵션에서 `true`로 치환 대상.
pub const WEB_PLATFORM_CHECK_NAMES = [_][]const u8{ "isWeb", "shouldBeUseWeb" };

/// `Gesture.Foo()`의 `Foo` 후보 이름 집합 — gesture handler builder method의 receiver 검증에 사용.
/// Babel plugin의 `gestureHandlerGestureObjects` 그대로.
pub const GESTURE_OBJECT_NAMES = [_][]const u8{
    "Tap",        "Pan",    "Pinch",  "Rotation", "Fling",        "LongPress",
    "ForceTouch", "Native", "Manual", "Race",     "Simultaneous", "Exclusive",
    "Hover",
};

/// Layout Animation 클래스의 체이닝 메서드 집합.
/// `FadeIn.duration(300).withCallback(cb)` 같은 체인 추적용.
pub const LAYOUT_ANIMATION_CHAINABLE_METHODS = [_][]const u8{
    // Base
    "build",              "duration",          "delay",                 "getDuration",
    "randomDelay",        "getDelay",          "getDelayFunction",
    // Complex
         "easing",
    "rotate",             "springify",         "damping",               "mass",
    "stiffness",          "overshootClamping", "energyThreshold",       "restDisplacementThreshold",
    "restSpeedThreshold", "withInitialValues", "getAnimationAndConfig",
    // DefaultTransition
    "easingX",
    "easingY",            "easingWidth",       "easingHeight",          "entering",
    "exiting",            "reverse",
};

fn onFunction(ctx: ?*anyopaque, api: *AstTransformCtx, info: FunctionInfo) PluginError!void {
    _ = ctx;

    if (info.body_idx.isNone()) return;

    const has_directive = api.hasDirective(info.body_idx, "worklet");
    const display_name = api.transformer.plugins.worklet.class_factory_display_names.fetchRemove(
        @backingInt(info.original_body_idx),
    );
    if (display_name != null and !has_directive)
        return @import("../failure.zig").giveUp(api.transformer, "class factory worklet lost its directive", .{});
    if (!has_directive and !info.is_auto_worklet) return;

    // 두 body를 별도 strip해야 함 (각각 다른 AST):
    // 1) visited body (info.body_idx): JS thread 실행용. inner 변환(auto-worklet 등) 보존.
    //    function_declaration/expression은 dispatcher가 modified_body로 result 노드를 패치하지만,
    //    method_definition은 직접 function_expression을 새로 빌드하므로 stripped body를 명시 전달.
    // 2) original body (info.original_body_idx): __initData.code용 (TS 포함/ES5 미적용).
    const stripped_body = if (has_directive)
        try api.stripDirective(info.body_idx)
    else
        info.body_idx;
    const code_body = if (has_directive)
        try worklet_mod.stripWorkletDirective(api.transformer, info.original_body_idx)
    else
        info.original_body_idx;

    // Babel 호환: 익명 worklet에 `<sanitizedFile>_null<N>` 이름 부여.
    // 같은 이름의 worklet이 동일 파일에서 충돌해도 sequence index로 구분 가능.
    var anon_name_buf: [256]u8 = undefined;
    var sanitize_buf: [128]u8 = undefined;
    const func_name = if (display_name) |name| api.transformer.ast.getText(name.value) else if (info.name) |n| n else blk: {
        const idx = api.transformer.plugins.worklet.anonymous_counter;
        api.transformer.plugins.worklet.anonymous_counter += 1;
        const file_marker = sanitizeFilename(info.source_path, &sanitize_buf);
        const name = std.fmt.bufPrint(&anon_name_buf, "{s}_null{d}", .{ file_marker, idx }) catch return error.OutOfMemory;
        break :blk name;
    };

    // ctx가 캐시 소유 — 해제는 dispatcher의 deinitClosureCache()가 담당 (#1114).
    const closure_vars = try api.getClosureVars(&info);

    const init_code = try api.generateCode(
        func_name,
        code_body,
        closure_vars,
        info.original_params,
        info.flags,
    );
    defer api.getAllocator().free(init_code);

    const hash = @as(u32, @truncate(wyhash.hashU64(init_code)));

    const function_binding = if (info.node_tag == .function_declaration) info.node_idx else NodeIndex.none;
    const method_accessor = if (info.node_tag == .method_definition) blk: {
        const method_node = api.transformer.ast.getNode(info.node_idx);
        const method_flags = api.transformer.ast.extra_data.items[method_node.data.extra + 3];
        break :blk (method_flags & (METHOD_FLAG_GETTER | METHOD_FLAG_SETTER)) != 0;
    } else false;
    if (info.node_tag == .function_declaration) {
        const stmts = try worklet_mod.buildWorkletPropertyAssignments(
            api.transformer,
            func_name,
            closure_vars,
            init_code,
            hash,
            info.source_path,
            api.insertion_scope,
            function_binding,
        );
        // statement 위치: trailing_nodes로 함수 뒤에 삽입
        for (stmts.slice()) |stmt| {
            try api.addTrailingStatement(stmt);
        }
        // 함수 body에서 "worklet" directive 제거 (dispatcher가 result 노드 body slot 패치)
        if (has_directive) api.modified_body = stripped_body;
    } else if (info.node_tag == .method_definition) {
        const t = api.transformer;
        const method_node = t.ast.getNode(info.node_idx);
        const me = method_node.data.extra;
        const func_expr = try buildFunctionExprFromMethod(api, info, stripped_body, !method_accessor);

        if (method_accessor) {
            const stmts = try worklet_mod.buildWorkletPropertyAssignments(
                t,
                func_name,
                closure_vars,
                init_code,
                hash,
                info.source_path,
                t.current_scope,
                NodeIndex.none,
            );
            // class body의 getter/setter는 IIFE object_property로 교체 불가 (class syntax 제약).
            // Babel 호환: body를 `var _w=function(){...}; _w.__workletHash=...; return _w;`로 치환.
            // getter 접근 시 worklet 함수를 반환 (Reanimated runtime 동작과 일치).
            const local_name = try chooseFactoryLocalName(api, func_name, closure_vars, true);
            api.modified_body = try buildFactoryBody(api, func_expr, local_name, stmts, t.current_scope);
            return;
        }

        // 일반 object method → `{ key: (function(){ var fn=...; fn.__workletHash=...; return fn; })() }`
        if (t.semantic_edit_enabled) try t.remapCopiedScopeOwner(info.node_idx, func_expr);
        const iife = try buildWorkletIIFE(
            api,
            func_expr,
            func_name,
            closure_vars,
            init_code,
            hash,
            info.source_path,
        );
        const key_idx: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[me]));
        const prop = try t.ast.addNode(.{
            .tag = .object_property,
            .span = method_node.span,
            .data = .{ .binary = .{ .left = key_idx, .right = iife, .flags = 0 } },
        });
        api.replaced_node = prop;
    } else {
        // expression 위치 (function_expression/arrow): IIFE factory로 감싸서 교체
        const iife = try buildWorkletIIFE(
            api,
            info.node_idx,
            func_name,
            closure_vars,
            init_code,
            hash,
            info.source_path,
        );
        api.replaced_node = iife;
    }
}

/// method_definition에서 function_expression을 추출한다.
/// 메서드 이름은 원본에서 lexical binding이 아니므로 새 함수도 익명으로 만든다.
/// body_idx: directive가 제거된 stripped body (caller가 전달).
fn buildFunctionExprFromMethod(api: *AstTransformCtx, info: FunctionInfo, body_idx: NodeIndex, consumes_method: bool) PluginError!NodeIndex {
    const t = api.transformer;
    var method = info.node_idx;
    var params = info.params;
    var body = body_idx;
    if (!consumes_method) {
        var cloned = try @import("../initializer_clone.zig").cloneWorkletMethod(t, method, t.current_scope);
        defer cloned.deinit(t.allocator);
        try @import("../worklet_class_clone.zig").registerMethod(t, &cloned);
        method = cloned.roots[0];
        const copied = t.ast.getNode(method);
        const parameters = t.ast.readExtraNode(copied.data.extra, ast_mod.MethodExtra.params);
        params = t.ast.getNode(parameters).data.list;
        const previous_body = t.ast.readExtraNode(copied.data.extra, ast_mod.MethodExtra.body);
        body = try worklet_mod.stripWorkletDirective(t, previous_body);
        try t.remapCopiedScopeOwner(previous_body, body);
    }
    const method_node = t.ast.getNode(method);
    const me = method_node.data.extra;

    // method_definition extra = [key(0), params(1), body(2), flags(3), deco_start(4), deco_len(5)]
    const name_node = NodeIndex.none;

    // method flags → function flags (async=bit0 of method flags bit3, generator=bit4)
    const method_flags = t.ast.extra_data.items[me + 3];
    var func_flags: u32 = 0;
    if ((method_flags & METHOD_FLAG_ASYNC) != 0) func_flags |= 0x01; // function async
    if ((method_flags & METHOD_FLAG_GENERATOR) != 0) func_flags |= 0x02; // function generator

    const none = @backingInt(NodeIndex.none);
    // function_expression: extra = [name(0), params(1), body(2), flags(3), ret_type(4)]
    const params_list_node = t.ast.addFormalParameters(params, method_node.span) catch return error.OutOfMemory;
    const old_params = t.ast.readExtraNode(me, ast_mod.MethodExtra.params);
    try t.remapCopiedScopeOwner(old_params, params_list_node);
    const func_extra = t.ast.addExtras(&.{
        @backingInt(name_node),
        @backingInt(params_list_node),
        @backingInt(body),
        func_flags,
        none, // return type
    }) catch return error.OutOfMemory;
    const function = t.ast.addNode(.{
        .tag = .function_expression,
        .span = method_node.span,
        .data = .{ .extra = func_extra },
    }) catch return error.OutOfMemory;
    try t.remapCopiedScopeOwner(method, function);
    return function;
}

/// Worklet factory block: `{ var name = func; name.__workletHash=...; ...; return name; }`
/// IIFE 및 getter/setter 바디 양쪽에서 재사용.
fn buildFactoryBody(
    api: *AstTransformCtx,
    func_node: NodeIndex,
    local_name: FactoryLocalName,
    prop_stmts: worklet_mod.PropertyAssignments,
    scope: @import("../../semantic/scope.zig").ScopeId,
) PluginError!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    const t = api.transformer;

    // var funcName = <original function>;
    const name_span = try t.ast.addString(local_name.ast_name);
    const binding = try es_helpers.makeExactSyntheticBindingFromSpan(t, name_span);
    const binding_symbol = if (t.semantic_edit_enabled)
        try t.declareSyntheticInScope(binding, zero_span, .variable_var, scope)
    else
        null;
    if (binding_symbol) |symbol_id| {
        if (t.semantic_editor) |*editor| {
            const symbol = &editor.symbols.items[@backingInt(symbol_id)];
            symbol.synthetic_kind = .worklet_factory_local;
            symbol.output_name_hint = local_name.output_name_hint orelse "";
        } else unreachable;
    }
    const binding_name_span = t.ast.getNode(binding).data.string_ref;
    const none = @backingInt(NodeIndex.none);
    const declarator = try t.addExtraNode(.variable_declarator, zero_span, &.{
        @backingInt(binding),
        none, // type annotation
        @backingInt(func_node), // init = original function
    });
    const decl_list = try t.ast.addNodeList(&.{declarator});
    const var_decl = try t.addExtraNode(.variable_declaration, zero_span, &.{
        0, // var
        decl_list.start,
        decl_list.len,
    });

    // Each generated property assignment reads the factory-local binding.
    // Bind the reads after this IIFE's output scope and local SymbolId exist.
    for (prop_stmts.slice()) |stmt| {
        const statement = t.ast.getNode(stmt);
        const assignment = t.ast.getNode(statement.data.unary.operand);
        const member = t.ast.getNode(assignment.data.binary.left);
        const name_ref: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[member.data.extra]));
        t.ast.nodes.items[@backingInt(name_ref)].data.string_ref = binding_name_span;
        try t.addSyntheticRefInScope(name_ref, binding_symbol, scope, .{ .read = true });
    }

    // return funcName;
    const return_ref = try es_helpers.makeExactSyntheticRefFromSpan(t, name_span);
    try t.addSyntheticRefInScope(return_ref, binding_symbol, scope, .{ .read = true });
    const return_stmt = try t.ast.addNode(.{
        .tag = .return_statement,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = return_ref, .flags = 0 } },
    });

    // factory body: [var_decl, ...prop_stmts, return_stmt]
    var body: [prop_stmts.nodes.len + 2]NodeIndex = undefined;
    body[0] = var_decl;
    @memcpy(body[1..][0..prop_stmts.len], prop_stmts.slice());
    body[prop_stmts.len + 1] = return_stmt;
    const body_list = try t.ast.addNodeList(body[0 .. prop_stmts.len + 2]);
    return t.ast.addNode(.{
        .tag = .block_statement,
        .span = zero_span,
        .data = .{ .list = body_list },
    });
}

/// function_expression worklet을 IIFE factory로 감싼다.
/// The wrapper evaluates outside the original function. Its named-expression
/// frame and separate parameter environment move with that exact function.
fn workletFunctionBoundary(t: *Transformer, function: NodeIndex) Transformer.Error!@import("../../semantic/scope.zig").ScopeId {
    const scope = t.outputOwnedScope(function) orelse return @import("../failure.zig").giveUp(t, "worklet function has no published source owner", .{});
    const scopes = if (t.semantic_editor) |*editor| editor.scopes.items else t.scopes;
    const symbols = if (t.semantic_editor) |*editor| editor.symbols.items else t.symbols;
    const maps = if (t.semantic_editor) |*editor| editor.scope_maps.items else t.scope_maps;
    if (scope.isNone() or scope.toIndex() >= scopes.len or scopes[scope.toIndex()].kind != .function)
        return @import("../failure.zig").giveUp(t, "worklet function has an invalid source frame", .{});
    const node = t.ast.getNode(function);
    const params = t.ast.readExtraNode(node.data.extra, if (node.tag == .arrow_function_expression) 0 else ast_mod.FunctionExtra.params);
    var boundary = scope;
    if (t.outputOwnedScope(params)) |parameters| {
        if (parameters != scope) {
            if (parameters.isNone() or parameters.toIndex() >= scopes.len or
                scopes[parameters.toIndex()].kind != .function or scopes[scope.toIndex()].parent != parameters)
                return @import("../failure.zig").giveUp(t, "worklet parameters lost their actual function frame", .{});
            boundary = parameters;
        }
    }
    if (node.tag != .arrow_function_expression) {
        const name = t.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name);
        if (!name.isNone()) {
            const sid = t.getSymbolIdAt(name) orelse return @import("../failure.zig").giveUp(t, "worklet function name lost its attached SID", .{});
            if (sid >= symbols.len) return @import("../failure.zig").giveUp(t, "worklet function name has an invalid SID", .{});
            const name_scope = symbols[sid].scope_id;
            if (name_scope != boundary) {
                if (name_scope.isNone() or name_scope.toIndex() >= scopes.len or
                    scopes[boundary.toIndex()].parent != name_scope or
                    symbols[sid].origin_scope != name_scope or
                    scopes[name_scope.toIndex()].kind != .block or
                    scopes[name_scope.toIndex()].symbol_count != 1)
                    return @import("../failure.zig").giveUp(t, "worklet name lost its source self frame", .{});
                const map = &maps[name_scope.toIndex()];
                if (map.count() == 0) return @import("../failure.zig").giveUp(t, "worklet name frame has no source binding", .{});
                var names = map.valueIterator();
                while (names.next()) |known| if (known.* != sid) return @import("../failure.zig").giveUp(t, "worklet name frame contains a foreign binding", .{});
                boundary = name_scope;
            }
        }
    }
    return boundary;
}

fn buildWorkletIIFE(
    api: *AstTransformCtx,
    func_node: NodeIndex,
    func_name: []const u8,
    closure_vars: []const worklet_mod.ClosureVar,
    init_code: []const u8,
    hash: u32,
    source_location: []const u8,
) PluginError!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    const t = api.transformer;
    const none = @backingInt(NodeIndex.none);

    // function() { ... } (wrapper — 파라미터 없는 익명 함수)
    const empty_params = try t.ast.addNodeList(&.{});
    const empty_params_node = try t.ast.addFormalParameters(empty_params, zero_span);
    const wrapper_func = try t.addExtraNode(.function_expression, zero_span, &.{
        none, // name (anonymous)
        @backingInt(empty_params_node),
        none, // body filled after its output scope is registered
        0, // flags
        none, // return type
    });
    const source_boundary = if (t.semantic_edit_enabled) try workletFunctionBoundary(t, func_node) else .none;
    const evaluation_scope = if (t.semantic_edit_enabled) t.outputScopeParent(source_boundary) else t.current_scope;
    const wrapper_scope = if (t.semantic_edit_enabled)
        try t.addGeneratedFunctionScope(evaluation_scope, wrapper_func)
    else
        .none;
    if (t.semantic_edit_enabled) try t.reparentGeneratedScope(source_boundary, wrapper_scope);
    const prop_stmts = try worklet_mod.buildWorkletPropertyAssignments(
        t,
        func_name,
        closure_vars,
        init_code,
        hash,
        source_location,
        wrapper_scope,
        NodeIndex.none,
    );
    const local_name = try chooseFactoryLocalName(api, func_name, closure_vars, false);
    const body = try buildFactoryBody(api, func_node, local_name, prop_stmts, wrapper_scope);
    const wrapper_extra = t.ast.getNode(wrapper_func).data.extra;
    t.ast.extra_data.items[wrapper_extra + ast_mod.FunctionExtra.body] = @backingInt(body);

    // (function() { ... })() — IIFE 호출
    const call_args = try t.ast.addNodeList(&.{});
    const call_extra = try t.ast.addExtras(&.{
        @backingInt(wrapper_func),
        call_args.start,
        call_args.len,
        0,
    });
    return t.ast.addNode(.{
        .tag = .call_expression,
        .span = zero_span,
        .data = .{ .extra = call_extra },
    });
}

const FactoryLocalName = struct {
    /// Collision-free spelling used while semantic edits are assembled. This
    /// prevents a generated local from rebinding source references by text.
    ast_name: []const u8,
    /// The preferred emitted spelling. It is resolved after the exact SymbolId
    /// and final output scopes are available.
    output_name_hint: ?[]const u8 = null,
};

/// A method's name is a property key, not a binding. With semantic editing,
/// use a private staging spelling while the graph is edited and defer the
/// actual emitted name until the linker can inspect captured references. The
/// semantic-less fallback still chooses its output spelling here.
fn chooseFactoryLocalName(
    api: *AstTransformCtx,
    func_name: []const u8,
    closure_vars: []const worklet_mod.ClosureVar,
    force_unique: bool,
) PluginError!FactoryLocalName {
    // Bundler semantic edits give this local an exact SymbolId. Leave its
    // emitted spelling as a hint; keep a unique staging name in the AST until
    // all source references have their final semantic owners.
    if (api.transformer.semantic_edit_enabled) {
        var counter: u32 = 0;
        const staging_name = es_helpers.uniqueSyntheticName(api.transformer, "__zntcWorkletFactoryLocal", &counter) catch return error.OutOfMemory;
        const output_name_hint = if (api.transformer.current_scope.isNone())
            es_helpers.resolveSyntheticNameAvoidingAnyDynamicEval(api.transformer, func_name) catch return error.OutOfMemory
        else
            es_helpers.resolveSyntheticNameAvoidingDynamicEval(
                api.transformer,
                func_name,
                api.transformer.current_scope,
            ) catch return error.OutOfMemory;
        const owned_output_name_hint = api.getAllocator().dupe(u8, output_name_hint) catch return error.OutOfMemory;
        return .{ .ast_name = staging_name, .output_name_hint = owned_output_name_hint };
    }

    var needs_unique = force_unique;
    if (!needs_unique) {
        for (closure_vars) |closure| {
            if (cooked_name.eql(closure.name, func_name)) {
                needs_unique = true;
                break;
            }
        }
    }
    if (!needs_unique) {
        const resolved = if (api.transformer.current_scope.isNone())
            es_helpers.resolveSyntheticNameAvoidingAnyDynamicEval(api.transformer, func_name) catch return error.OutOfMemory
        else
            es_helpers.resolveSyntheticNameAvoidingDynamicEval(
                api.transformer,
                func_name,
                api.transformer.current_scope,
            ) catch return error.OutOfMemory;
        return .{ .ast_name = resolved };
    }
    var counter: u32 = 0;
    const unique = if (api.transformer.current_scope.isNone())
        es_helpers.uniqueSyntheticNameAvoidingAnyDynamicEval(api.transformer, func_name, &counter) catch return error.OutOfMemory
    else
        es_helpers.uniqueSyntheticNameAvoidingDynamicEval(
            api.transformer,
            func_name,
            &counter,
            api.transformer.current_scope,
        ) catch return error.OutOfMemory;
    return .{ .ast_name = unique };
}

// ================================================================
// Visitor hooks — Babel plugin visitor 포팅
// core transformer에 worklet-specific 로직이 leak되지 않도록 plugin에 응집.
// ================================================================

/// Program 노드: 파일 최상단 `'worklet';` directive 감지 시 top-level 함수/클래스를
/// auto-worklet으로 표시하고 전체 program을 재구성.
fn onProgram(ctx: ?*anyopaque, api: *AstTransformCtx, node_idx: NodeIndex) PluginError!?NodeIndex {
    _ = ctx;
    const t = api.transformer;
    const node = t.ast.getNode(node_idx);
    if (node.tag != .program) return null;
    if (!hasFileWorkletDirective(t, node.data.list.start, node.data.list.len)) return null;
    return try visitFileWorkletProgram(t, node);
}

/// Object expression: `{ ..., __workletContextObject: X }` 마커 감지 시 factory로 교체.
fn onObjectExpression(ctx: ?*anyopaque, api: *AstTransformCtx, node_idx: NodeIndex) PluginError!?NodeIndex {
    _ = ctx;
    const t = api.transformer;
    const node = t.ast.getNode(node_idx);
    if (node.tag != .object_expression) return null;
    if (!hasWorkletContextObjectMarker(t, node)) return null;
    return try lowerWorkletContextObject(t, node);
}

/// Call expression: `isWeb()` / `shouldBeUseWeb()` → `true` 리터럴 (옵션 플래그 기반).
fn onCallExpression(ctx: ?*anyopaque, api: *AstTransformCtx, node_idx: NodeIndex) PluginError!?NodeIndex {
    _ = ctx;
    const t = api.transformer;
    if (!t.options.substitute_web_platform_checks) return null;
    const node = t.ast.getNode(node_idx);
    if (node.tag != .call_expression) return null;
    const e = node.data.extra;
    if (e + 3 >= t.ast.extra_data.items.len) return null;
    const callee_idx: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[e]));
    const args_len = t.ast.extra_data.items[e + 2];
    if (args_len != 0 or callee_idx.isNone()) return null;
    const callee = t.ast.getNode(callee_idx);
    if (callee.tag != .identifier_reference) return null;
    const name = t.ast.getText(callee.span);
    for (WEB_PLATFORM_CHECK_NAMES) |n| {
        if (std.mem.eql(u8, n, name)) {
            const true_span = try t.ast.addString("true");
            return try t.ast.addNode(.{
                .tag = .boolean_literal,
                .span = true_span,
                .data = .{ .string_ref = true_span },
            });
        }
    }
    return null;
}

// ================================================================
// Helpers — visitor 훅에서 호출 (transformer.zig에서 이관)
// ================================================================

fn hasFileWorkletDirective(t: *Transformer, list_start: u32, list_len: u32) bool {
    var i: u32 = 0;
    while (i < list_len) : (i += 1) {
        const idx: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[list_start + i]));
        // prologue 종료 감지: directive 가 아닌 첫 문장에서 바로 false.
        const text = worklet_mod.directiveText(t.ast, idx) orelse return false;
        if (std.mem.eql(u8, text, "worklet")) return true;
    }
    return false;
}

fn visitFileWorkletProgram(t: *Transformer, node: Node) !NodeIndex {
    const list_start = node.data.list.start;
    const list_len = node.data.list.len;

    const scratch_top = t.scratch.items.len;
    defer t.scratch.shrinkRetainingCapacity(scratch_top);
    const pending_top = t.pending_nodes.items.len;
    defer t.pending_nodes.shrinkRetainingCapacity(pending_top);
    const trailing_top = t.trailing_nodes.items.len;
    defer t.trailing_nodes.shrinkRetainingCapacity(trailing_top);

    // CommonJS `exports.X = Y` 는 Babel 호환을 위해 파일 하단으로 이동.
    var deferred_exports: std.ArrayList(NodeIndex) = .empty;
    defer deferred_exports.deinit(t.allocator);

    var i: u32 = 0;
    while (i < list_len) : (i += 1) {
        const raw = t.ast.extra_data.items[list_start + i];
        const child_idx: NodeIndex = @fromBackingInt(@intCast(raw));
        if (!child_idx.isNone()) {
            const child = t.ast.getNode(child_idx);
            if (isCommonJSExport(t, child)) {
                const visited = try t.visitNode(child_idx);
                if (!visited.isNone()) try deferred_exports.append(t.allocator, visited);
                continue;
            }
            switch (child.tag) {
                .function_declaration, .class_declaration, .variable_declaration, .export_named_declaration, .export_default_declaration => t.plugins.worklet.auto_next = true,
                else => {},
            }
        }
        if (t.pending_nodes.items.len > pending_top) {
            try t.scratch.appendSlice(t.allocator, t.pending_nodes.items[pending_top..]);
            t.pending_nodes.shrinkRetainingCapacity(pending_top);
        }
        const new_child = try t.visitNode(child_idx);
        t.plugins.worklet.auto_next = false;
        if (!new_child.isNone()) try t.scratch.append(t.allocator, new_child);
        if (t.trailing_nodes.items.len > trailing_top) {
            try t.scratch.appendSlice(t.allocator, t.trailing_nodes.items[trailing_top..]);
            t.trailing_nodes.shrinkRetainingCapacity(trailing_top);
        }
    }

    for (deferred_exports.items) |e| try t.scratch.append(t.allocator, e);

    const new_list = try t.ast.addNodeList(t.scratch.items[scratch_top..]);
    return t.ast.addNode(.{
        .tag = node.tag,
        .span = node.span,
        .data = .{ .list = new_list },
    });
}

/// `exports.X = Y` 형태의 statement인지 판정. Babel 동일 (module.X는 처리 안 함).
/// 원본: react-native-worklets/plugin/src/file.ts::isCommonJSExport
fn isCommonJSExport(t: *Transformer, node: Node) bool {
    if (node.tag != .expression_statement) return false;
    const inner_idx = node.data.unary.operand;
    if (inner_idx.isNone()) return false;
    const expr = t.ast.getNode(inner_idx);
    if (expr.tag != .assignment_expression) return false;
    const lhs_idx = expr.data.binary.left;
    if (lhs_idx.isNone()) return false;
    const lhs = t.ast.getNode(lhs_idx);
    if (lhs.tag != .static_member_expression) return false;
    const me = lhs.data.extra;
    if (me >= t.ast.extra_data.items.len) return false;
    const obj_idx: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[me]));
    if (obj_idx.isNone()) return false;
    const obj = t.ast.getNode(obj_idx);
    if (obj.tag != .identifier_reference) return false;
    const obj_name = t.ast.getText(obj.span);
    return std.mem.eql(u8, obj_name, "exports");
}

fn hasWorkletContextObjectMarker(t: *Transformer, node: Node) bool {
    const list_start = node.data.list.start;
    const list_len = node.data.list.len;
    var i: u32 = 0;
    while (i < list_len) : (i += 1) {
        const idx: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[list_start + i]));
        if (idx.isNone()) continue;
        if (isWorkletContextObjectMarker(t, t.ast.getNode(idx))) return true;
    }
    return false;
}

fn isWorkletContextObjectMarker(t: *Transformer, member: Node) bool {
    if (member.tag != .object_property) return false;
    const key_idx = member.data.binary.left;
    if (key_idx.isNone()) return false;
    const key = t.ast.getNode(key_idx);
    return key.tag == .identifier_reference and
        std.mem.eql(u8, t.ast.getText(key.span), "__workletContextObject");
}

fn lowerWorkletContextObject(t: *Transformer, node: Node) !NodeIndex {
    const list_start = node.data.list.start;
    const list_len = node.data.list.len;

    // 멤버를 방문하면 원본 노드의 스코프·참조 기록이 옮겨지므로 복사가 먼저다.
    const factory = try buildContextObjectFactory(t, list_start, list_len);

    const scratch_top = t.scratch.items.len;
    defer t.scratch.shrinkRetainingCapacity(scratch_top);

    var i: u32 = 0;
    while (i < list_len) : (i += 1) {
        const child_raw = t.ast.extra_data.items[list_start + i];
        const child_idx: NodeIndex = @fromBackingInt(@intCast(child_raw));
        const prop = t.ast.getNode(child_idx);
        if (!isWorkletContextObjectMarker(t, prop)) {
            const visited = try t.visitNode(child_idx);
            if (!visited.isNone()) try t.scratch.append(t.allocator, visited);
            continue;
        }

        // __workletContextObjectFactory: function() { 'worklet'; return { ...members... }; }
        // factory가 호출되면 marker 없는 원본 object를 재구성해 반환 (runtime 정확성).
        const new_key = try es_helpers.makePropertyName(t, "__workletContextObjectFactory");
        const visited_fn = try t.visitNode(factory);
        const new_prop = try t.ast.addNode(.{
            .tag = .object_property,
            .span = prop.span,
            .data = .{ .binary = .{ .left = new_key, .right = visited_fn, .flags = 0 } },
        });
        try t.scratch.append(t.allocator, new_prop);
    }

    const new_list = try t.ast.addNodeList(t.scratch.items[scratch_top..]);
    return t.ast.addNode(.{
        .tag = .object_expression,
        .span = node.span,
        .data = .{ .list = new_list },
    });
}

/// `function() { 'worklet'; return { ...marker 를 뺀 멤버 복사본... }; }` 를 만든다.
///
/// 원본 object 도 그대로 남으므로 같은 함수가 두 벌이 된다. 스코프·심볼은 한 함수만
/// 소유할 수 있어, 멤버를 factory 스코프 아래로 복사해 새 정체성을 준다.
/// 일반 method(`foo() {...}`)는 object_property + function_expression 으로 풀어 쓴다.
/// getter/setter 는 그 형태로 쓸 수 없으므로 method_definition 그대로 둔다.
fn buildContextObjectFactory(t: *Transformer, list_start: u32, list_len: u32) !NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    const none = @backingInt(NodeIndex.none);
    const empty_params = try t.ast.addNodeList(&.{});
    const empty_params_node = try t.ast.addFormalParameters(empty_params, zero_span);
    const factory = try t.addExtraNode(.function_expression, zero_span, &.{
        none, @backingInt(empty_params_node), none, 0, none,
    });
    const factory_scope = try t.addGeneratedFunctionScope(t.current_scope, factory);

    const scratch_top = t.scratch.items.len;
    defer t.scratch.shrinkRetainingCapacity(scratch_top);
    var i: u32 = 0;
    while (i < list_len) : (i += 1) {
        const child_idx: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[list_start + i]));
        if (child_idx.isNone() or isWorkletContextObjectMarker(t, t.ast.getNode(child_idx))) continue;
        try t.scratch.append(t.allocator, child_idx);
    }

    var cloned = try @import("../initializer_clone.zig").cloneWorkletMembers(
        t,
        t.scratch.items[scratch_top..],
        t.current_scope,
        factory_scope,
    );
    defer cloned.deinit(t.allocator);
    if (t.semantic_edit_enabled) try @import("../worklet_class_clone.zig").registerMethod(t, &cloned);

    for (cloned.roots, t.scratch.items[scratch_top..]) |copy, *slot| {
        slot.* = copy;
        const member = t.ast.getNode(copy);
        if (member.tag != .method_definition) continue;
        const me = member.data.extra;
        const m_flags = t.ast.extra_data.items[me + ast_mod.MethodExtra.flags];
        if ((m_flags & (METHOD_FLAG_GETTER | METHOD_FLAG_SETTER)) != 0) continue;
        // method → function expression flags: async/generator만 전파
        var fn_flags: u32 = 0;
        if ((m_flags & METHOD_FLAG_ASYNC) != 0) fn_flags |= 0x01;
        if ((m_flags & METHOD_FLAG_GENERATOR) != 0) fn_flags |= 0x02;
        const fn_expr = try t.addExtraNode(.function_expression, member.span, &.{
            none,
            t.ast.extra_data.items[me + ast_mod.MethodExtra.params],
            t.ast.extra_data.items[me + ast_mod.MethodExtra.body],
            fn_flags,
            none,
        });
        if (t.semantic_edit_enabled) try t.remapCopiedScopeOwner(copy, fn_expr);
        const key_idx: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[me]));
        slot.* = try t.ast.addNode(.{
            .tag = .object_property,
            .span = member.span,
            .data = .{ .binary = .{ .left = key_idx, .right = fn_expr, .flags = 0 } },
        });
    }

    const object = try t.ast.addNode(.{
        .tag = .object_expression,
        .span = zero_span,
        .data = .{ .list = try t.ast.addNodeList(t.scratch.items[scratch_top..]) },
    });
    const body = try buildWorkletReturnBlock(t, object, &.{});
    t.ast.extra_data.items[t.ast.getNode(factory).data.extra + ast_mod.FunctionExtra.body] = @backingInt(body);
    return factory;
}

/// `{ 'worklet'; return <ret_value>; }` block 생성. worklet factory body 공통 구조.
/// 추가 선언이 필요하면 `extra_stmts`에 var_decl 등을 넘기면 순서대로 삽입.
fn buildWorkletReturnBlock(t: *Transformer, ret_value: NodeIndex, extra_stmts: []const NodeIndex) !NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    const dir_span = try t.ast.addString("\"worklet\"");
    const dir_str = try t.ast.addNode(.{
        .tag = .string_literal,
        .span = dir_span,
        .data = .{ .string_ref = dir_span },
    });
    const dir_stmt = try t.ast.addNode(.{
        .tag = .expression_statement,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = dir_str, .flags = 0 } },
    });
    const ret_stmt = try t.ast.addNode(.{
        .tag = .return_statement,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = ret_value, .flags = 0 } },
    });
    const top = t.scratch.items.len;
    defer t.scratch.shrinkRetainingCapacity(top);
    try t.scratch.append(t.allocator, dir_stmt);
    try t.scratch.appendSlice(t.allocator, extra_stmts);
    try t.scratch.append(t.allocator, ret_stmt);
    const body_list = try t.ast.addNodeList(t.scratch.items[top..]);
    return t.ast.addNode(.{
        .tag = .block_statement,
        .span = zero_span,
        .data = .{ .list = body_list },
    });
}

/// `{ 'worklet'; return null; }` — stub factory body.
fn buildWorkletContextStubBody(t: *Transformer) !NodeIndex {
    const null_span = try t.ast.addString("null");
    const null_node = try t.ast.addNode(.{
        .tag = .null_literal,
        .span = null_span,
        .data = .{ .none = 0 },
    });
    return buildWorkletReturnBlock(t, null_node, &.{});
}

// ================================================================
// Worklet class (__workletClass marker) — Phase 5
// ================================================================

/// `class Foo { __workletClass = X; ... }` 감지 시 factory 생성.
/// 반환값 non-null 시 default 방문 건너뛰고 visited class + trailing factory 할당.
fn onClassDeclaration(ctx: ?*anyopaque, api: *AstTransformCtx, node_idx: NodeIndex) PluginError!?NodeIndex {
    _ = ctx;
    const t = api.transformer;
    const node = t.ast.getNode(node_idx);
    if (node.tag != .class_declaration and node.tag != .class_expression) return null;

    // class body = extra[2] (.list)
    const class_extra = node.data.extra;
    if (class_extra + 2 >= t.ast.extra_data.items.len) return null;
    const body_idx: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[class_extra + 2]));
    if (body_idx.isNone()) return null;

    // marker 검사를 먼저 — 없으면 early return (synthetic class_expression의 경우
    // getClassName이 string_table span을 source로 읽어 panic 유발하는 걸 방지).
    if (!hasWorkletClassMarker(t, body_idx)) return null;
    const class_name = getClassName(t, node) orelse return null;

    // __workletClass property를 strip한 새 body 생성 + default 방문 수행.
    const stripped_body = try stripWorkletClassMarker(t, body_idx);
    const source_class_self = t.class_self_symbol_map.get(@backingInt(node_idx));
    const source_class_scope = t.outputOwnedScope(node_idx) orelse if (t.semantic_edit_enabled)
        return @import("../failure.zig").giveUp(t, "worklet source class has no exact scope owner", .{})
    else
        @as(@import("../../semantic/scope.zig").ScopeId, .none);
    // 원본 class extra를 복사하여 body만 교체한 새 class 노드.
    const none = @backingInt(NodeIndex.none);
    const new_name_idx = t.ast.extra_data.items[class_extra];
    const source_super: NodeIndex = @fromBackingInt(t.ast.extra_data.items[class_extra + 1]);
    // Capture the evaluated heritage at the source class, not when the
    // reconstruction factory is called later. Its exact temp SID crosses
    // the factory closure; no superclass expression is evaluated twice.
    const super_identity: ?es_helpers.TempIdentityCapture = if (!source_super.isNone())
        if (t.semantic_edit_enabled)
            try es_helpers.reserveTrackedTempIdentityInOutputScope(t, node.span, t.outputScopeParent(source_class_scope), source_class_scope)
        else
            try es_helpers.reserveTrackedTempIdentity(t, node.span)
    else
        null;
    const new_super_idx = if (super_identity) |identity| @backingInt(try es_helpers.makeAssignExpr(t, try es_helpers.makeTempRefFromIdentity(t, identity, node.span, .{ .write = true }), source_super, node.span, 0)) else @backingInt(NodeIndex.none);
    const deco_start = t.ast.extra_data.items[class_extra + 6];
    const deco_len = t.ast.extra_data.items[class_extra + 7];
    const new_class = try t.addExtraNode(node.tag, node.span, &.{
        new_name_idx, new_super_idx, @backingInt(stripped_body),
        none,         0,             0,
        deco_start,   deco_len,
    });
    // visit은 skip (default 경로가 __workletClass 필드 없는 상태로 이미 완료).
    // Trailing: `Foo.Foo__classFactory = <worklet IIFE>`
    const factory_stmt = buildClassFactoryAssignment(
        t,
        class_name,
        @fromBackingInt(@intCast(new_name_idx)),
        stripped_body,
        source_class_self,
        source_class_scope,
        node_idx,
        super_identity,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.PluginFailed,
    };
    // pending_nodes 또는 trailing_nodes에 추가해야 program/block이 반영.
    try t.trailing_nodes.append(t.allocator, factory_stmt);
    return new_class;
}

fn getClassName(t: *Transformer, node: Node) ?[]const u8 {
    const e = node.data.extra;
    const name_idx: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[e]));
    if (name_idx.isNone()) return null;
    const name_node = t.ast.getNode(name_idx);
    if (name_node.tag != .binding_identifier) return null;
    return t.ast.getText(name_node.span);
}

fn hasWorkletClassMarker(t: *Transformer, body_idx: NodeIndex) bool {
    const body = t.ast.getNode(body_idx);
    if (body.tag != .class_body) return false;
    const ls = body.data.list.start;
    const ll = body.data.list.len;
    var i: u32 = 0;
    while (i < ll) : (i += 1) {
        const m: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[ls + i]));
        if (m.isNone()) continue;
        const mn = t.ast.getNode(m);
        if (mn.tag != .property_definition) continue;
        const me = mn.data.extra;
        if (me >= t.ast.extra_data.items.len) continue;
        const key_idx: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[me]));
        if (key_idx.isNone()) continue;
        const key = t.ast.getNode(key_idx);
        if (key.tag != .identifier_reference) continue;
        const name = t.ast.getText(key.span);
        if (std.mem.eql(u8, name, "__workletClass")) return true;
    }
    return false;
}

fn stripWorkletClassMarker(t: *Transformer, body_idx: NodeIndex) !NodeIndex {
    const body = t.ast.getNode(body_idx);
    const ls = body.data.list.start;
    const ll = body.data.list.len;

    const top = t.scratch.items.len;
    defer t.scratch.shrinkRetainingCapacity(top);

    var i: u32 = 0;
    while (i < ll) : (i += 1) {
        const m: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[ls + i]));
        if (m.isNone()) continue;
        const mn = t.ast.getNode(m);
        var is_marker = false;
        if (mn.tag == .property_definition) {
            const me = mn.data.extra;
            if (me < t.ast.extra_data.items.len) {
                const key_idx: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[me]));
                if (!key_idx.isNone()) {
                    const key = t.ast.getNode(key_idx);
                    if (key.tag == .identifier_reference) {
                        const name = t.ast.getText(key.span);
                        is_marker = std.mem.eql(u8, name, "__workletClass");
                    }
                }
            }
        }
        if (!is_marker) try t.scratch.append(t.allocator, m);
    }

    const new_list = try t.ast.addNodeList(t.scratch.items[top..]);
    return t.ast.addNode(.{ .tag = .class_body, .span = body.span, .data = .{ .list = new_list } });
}

/// Class factory body — `{ 'worklet'; var <Class> = class { stripped_body }; return <Class>; }`
/// factory 호출 시 UI 스레드에서 클래스를 재생성해 반환 (runtime 정확성).
const ClassFactoryBody = struct {
    node: NodeIndex,
    class_self_symbol: ?@import("../../semantic/symbol.zig").SymbolId,
};

fn buildClassFactoryBody(
    t: *Transformer,
    class_name_span: Span,
    stripped_body: NodeIndex,
    factory_scope: @import("../../semantic/scope.zig").ScopeId,
    source_class_scope: @import("../../semantic/scope.zig").ScopeId,
    source_class_self: ?u32,
    factory_function: NodeIndex,
    factory_binding: NodeIndex,
    factory_function_symbol: ?@import("../../semantic/symbol.zig").SymbolId,
    wrapper_scope: @import("../../semantic/scope.zig").ScopeId,
    source_class: NodeIndex,
    super_identity: ?es_helpers.TempIdentityCapture,
) !ClassFactoryBody {
    const zero_span = Span{ .start = 0, .end = 0 };
    const none = @backingInt(NodeIndex.none);

    // `var Foo = class Foo {}` has two bindings: the factory local and the
    // class expression's immutable inner name. Keep their AST nodes and IDs
    // separate, then attach the inner binding to this generated class scope.
    const class_binding = try es_helpers.makeSyntheticBinding(t, class_name_span);
    const class_self_binding = try es_helpers.makeSyntheticBinding(t, class_name_span);
    const class_expr = try t.addExtraNode(.class_expression, zero_span, &.{
        @backingInt(class_self_binding), none, none,
        none,                            0,    0,
        0,                               0,
    });
    try t.generated_class_without_source_anchor.put(t.allocator, @backingInt(class_expr), {});

    var class_self_symbol: ?@import("../../semantic/symbol.zig").SymbolId = null;
    const class_scope = if (t.semantic_edit_enabled) try t.addGeneratedScope(factory_scope, class_expr, .class_body) else .none;
    if (t.semantic_edit_enabled) {
        // Class syntax creates a strict environment even when its factory
        // is evaluated in a sloppy enclosing source environment. Set this
        // before cloning any owned method or parameter scopes.
        t.semantic_editor.?.scopes.items[class_scope.toIndex()].is_strict = true;
        class_self_symbol = (try t.declareSyntheticInScope(
            class_self_binding,
            class_name_span,
            .class_decl,
            class_scope,
        )).?;
        try t.class_self_symbol_map.put(t.allocator, @backingInt(class_expr), @backingInt(class_self_symbol.?));
        if (t.semantic_editor) |*editor| {
            editor.symbols.items[@backingInt(class_self_symbol.?)].decl_flags.is_const = true;
            editor.symbols.items[@backingInt(class_self_symbol.?)].decl_flags.preserve_class_name = true;
        } else unreachable;
    }
    if (super_identity) |identity| {
        var read = identity;
        read.reference_scope = class_scope;
        const superclass = try es_helpers.makeTempRefFromIdentity(t, read, zero_span, .{ .read = true });
        t.ast.extra_data.items[t.ast.getNode(class_expr).data.extra + ast_mod.ClassExtra.super] = @backingInt(superclass);
    }
    const BoundaryBinding = @import("../../semantic/runtime_subtree_clone.zig").BoundaryBinding;
    const mappings: []const BoundaryBinding = if (t.semantic_edit_enabled) &.{.{
        .source = @fromBackingInt(source_class_self orelse return @import("../failure.zig").giveUp(t, "worklet class copy has no source self SID", .{})),
        .target = class_self_symbol orelse return @import("../failure.zig").giveUp(t, "worklet class copy has no target self SID", .{}),
    }} else &.{};
    var cloned = try @import("../initializer_clone.zig").cloneWithBindings(
        t,
        &.{stripped_body},
        source_class_scope,
        class_scope,
        mappings,
    );
    defer cloned.deinit(t.allocator);
    const class_body = cloned.roots[0];
    t.ast.extra_data.items[t.ast.getNode(class_expr).data.extra + ast_mod.ClassExtra.body] = @backingInt(class_body);
    if (t.semantic_edit_enabled) try @import("../worklet_class_clone.zig").register(t, .{
        .ast_owner = t.ast,
        .function = factory_function,
        .binding = factory_binding,
        .symbol = factory_function_symbol orelse return @import("../failure.zig").giveUp(t, "worklet factory has no known declaration SID", .{}),
        .scope = factory_scope,
        .parent = wrapper_scope,
        .source_class = source_class,
        .source_scope = source_class_scope,
        .source_self = mappings[0].source,
        .target_class = class_expr,
        .target_scope = class_scope,
        .target_self = mappings[0].target,
    }, &cloned, class_self_binding);

    const factory_symbol = try t.declareSyntheticInScope(class_binding, zero_span, .variable_var, factory_scope);
    // var <Class> = class_expr;
    const declarator = try t.addExtraNode(.variable_declarator, zero_span, &.{
        @backingInt(class_binding), none, @backingInt(class_expr),
    });
    const decl_list = try t.ast.addNodeList(&.{declarator});
    const var_decl = try t.addExtraNode(.variable_declaration, zero_span, &.{
        0, // var
        decl_list.start,
        decl_list.len,
    });
    const return_ref = try es_helpers.makeExactSyntheticRefFromSpan(t, class_name_span);
    try t.addSyntheticRefInScope(return_ref, factory_symbol, factory_scope, .{ .read = true });
    return .{
        .node = try buildWorkletReturnBlock(t, return_ref, &.{var_decl}),
        .class_self_symbol = class_self_symbol,
    };
}

/// 생성. plugin의 onFunction이 자동으로 함수를 worklet으로 변환.
/// stripped_body: `__workletClass` 마커 제거된 class_body (factory가 클래스 재생성에 사용).
/// class_name_node: 원래 클래스 이름 binding_identifier (`ClassName.…` 참조에 심볼을 물려줌).
fn buildClassFactoryAssignment(
    t: *Transformer,
    class_name: []const u8,
    class_name_node: NodeIndex,
    stripped_body: NodeIndex,
    source_class_self: ?u32,
    source_class_scope: @import("../../semantic/scope.zig").ScopeId,
    source_class: NodeIndex,
    super_identity: ?es_helpers.TempIdentityCapture,
) !NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };

    // factory 이름: `<ClassName>__classFactory`
    const factory_name = std.fmt.allocPrint(t.allocator, "{s}__classFactory", .{class_name}) catch return error.OutOfMemory;
    defer t.allocator.free(factory_name);
    const factory_name_span = try t.ast.addString(factory_name);
    const class_name_span = try t.ast.addString(class_name);

    // The generated function name is visible from its body. If it uses the
    // public factory spelling, a same-named source capture inside the
    // reconstructed class resolves to this function instead of the source
    // binding. Direct eval inside a reconstructed method can also observe the
    // enclosing factory binding, so reserve eval-visible names when choosing
    // its final spelling as well as using a private staging name.
    var factory_name_counter: u32 = 0;
    const binding_name = if (t.semantic_edit_enabled)
        try es_helpers.uniqueSyntheticName(t, "__zntcWorkletClassFactory", &factory_name_counter)
    else
        try es_helpers.uniqueSyntheticNameAvoidingAnyDynamicEval(t, factory_name, &factory_name_counter);
    const binding_name_span = try t.ast.addString(binding_name);
    const binding_node = try es_helpers.makeExactSyntheticBindingFromSpan(t, binding_name_span);
    const empty_params = try t.ast.addNodeList(&.{});
    const empty_params_node = try t.ast.addFormalParameters(empty_params, zero_span);
    const wrapper_params_node = try t.ast.addFormalParameters(try t.ast.addNodeList(&.{}), zero_span);
    const none = @backingInt(NodeIndex.none);
    const inner_fn = try t.addExtraNode(.function_declaration, zero_span, &.{
        @backingInt(binding_node), @backingInt(empty_params_node),
        none,                      0,
        none,
    });

    // Register both generated function owners before visiting the class
    // expression. Its class scope must be nested under the factory function,
    // which is the final output owner for this synthetic body.
    const wrapper_fn = try t.addExtraNode(.function_expression, zero_span, &.{
        none, @backingInt(wrapper_params_node), none, 0, none,
    });
    // This assignment is emitted after the source class, in its actual
    // lexical evaluation environment rather than inside the class body.
    const evaluation_scope = if (t.semantic_edit_enabled) t.outputScopeParent(source_class_scope) else t.current_scope;
    const wrapper_scope = if (t.semantic_edit_enabled)
        try t.addGeneratedFunctionScope(evaluation_scope, wrapper_fn)
    else
        @as(@import("../../semantic/scope.zig").ScopeId, .none);
    const factory_scope = if (t.semantic_edit_enabled)
        try t.addGeneratedFunctionScope(wrapper_scope, inner_fn)
    else
        @as(@import("../../semantic/scope.zig").ScopeId, .none);
    const factory_symbol = try t.declareSyntheticInScope(binding_node, binding_name_span, .function_decl, wrapper_scope);
    if (factory_symbol) |symbol_id| {
        const editor = if (t.semantic_editor) |*existing| existing else unreachable;
        const symbol = &editor.symbols.items[@backingInt(symbol_id)];
        symbol.synthetic_kind = .worklet_factory_local;
        const output_name_hint = if (t.current_scope.isNone())
            try es_helpers.resolveSyntheticNameAvoidingAnyDynamicEval(t, factory_name)
        else
            try es_helpers.resolveSyntheticNameAvoidingDynamicEval(t, factory_name, t.current_scope);
        symbol.output_name_hint = try t.allocator.dupe(u8, output_name_hint);
    }
    const factory_body = try buildClassFactoryBody(t, class_name_span, stripped_body, factory_scope, source_class_scope, source_class_self, inner_fn, binding_node, factory_symbol, wrapper_scope, source_class, super_identity);
    t.ast.extra_data.items[t.ast.getNode(inner_fn).data.extra + ast_mod.FunctionExtra.body] = @backingInt(factory_body.node);
    const body_raw = @backingInt(factory_body.node);
    if (t.plugins.worklet.class_factory_display_names.contains(body_raw))
        return @import("../failure.zig").giveUp(t, "class factory display name was registered twice", .{});
    try t.plugins.worklet.class_factory_display_names.put(t.allocator, body_raw, factory_name_span);

    // IIFE: (function() { function <fn>(){...} return <fn>; })()
    const fn_ref = try es_helpers.makeExactSyntheticRefFromSpan(t, binding_name_span);
    try t.addSyntheticRefInScope(fn_ref, factory_symbol, wrapper_scope, .{ .read = true });
    const ret_stmt = try t.ast.addNode(.{
        .tag = .return_statement,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = fn_ref, .flags = 0 } },
    });
    const iife_body_list = try t.ast.addNodeList(&.{ inner_fn, ret_stmt });
    const iife_body = try t.ast.addNode(.{ .tag = .block_statement, .span = zero_span, .data = .{ .list = iife_body_list } });
    t.ast.extra_data.items[t.ast.getNode(wrapper_fn).data.extra + ast_mod.FunctionExtra.body] = @backingInt(iife_body);
    const call_args = try t.ast.addNodeList(&.{});
    const call_extra = try t.ast.addExtras(&.{ @backingInt(wrapper_fn), call_args.start, call_args.len, 0 });
    const iife = try t.ast.addNode(.{ .tag = .call_expression, .span = zero_span, .data = .{ .extra = call_extra } });

    // visit을 돌려 plugin의 onFunction이 IIFE 내부 function_declaration을 worklet화하도록.
    // Fast Refresh 등록은 억제: IIFE 내부 factory는 최상위 바인딩이 아니라 `_cN = <name>`가 ReferenceError.
    const previous_copy_source_self = t.generated_class_copy_source_self_symbol;
    const previous_copy_target_self = t.generated_class_copy_target_self_symbol;
    if (t.semantic_edit_enabled) {
        t.generated_class_copy_source_self_symbol = source_class_self;
        t.generated_class_copy_target_self_symbol = if (factory_body.class_self_symbol) |id| @backingInt(id) else null;
    }
    defer {
        t.generated_class_copy_source_self_symbol = previous_copy_source_self;
        t.generated_class_copy_target_self_symbol = previous_copy_target_self;
    }
    const visited_iife = try t.visitWithRefreshSuppressed(iife);

    // LHS: ClassName.ClassName__classFactory — ClassName 은 사용자 클래스라 그 심볼을 물려받는다.
    const obj_ref = try t.makeIdentifierRefWithSymbol(class_name_span, class_name_node);
    try t.trackUserReadFromBinding(obj_ref, class_name_node, evaluation_scope);
    const prop_ref = try es_helpers.makePropertyNameFromSpan(t, factory_name_span);
    const member = try t.addExtraNode(.static_member_expression, zero_span, &.{
        @backingInt(obj_ref), @backingInt(prop_ref), 0,
    });
    // assignment_expression: binary = { left, right, flags }
    const assign = try t.ast.addNode(.{
        .tag = .assignment_expression,
        .span = zero_span,
        .data = .{ .binary = .{ .left = member, .right = visited_iife, .flags = 0 } },
    });
    return t.ast.addNode(.{
        .tag = .expression_statement,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = assign, .flags = 0 } },
    });
}

// `buildWorkletContextStubBody` 재사용 (동일한 `'worklet'; return null;` body).

/// 파일 경로에서 마지막 segment를 추출 후 alphanumeric만 남겨 worklet 이름에 사용.
/// `/foo/App.tsx` → `AppTsx`, `/dev/null` → `null`. Babel의 makeWorkletName과 유사.
/// caller가 buffer 제공 — race-free, 호출간 결과 보존.
fn sanitizeFilename(path: []const u8, buf: []u8) []const u8 {
    if (path.len == 0) return "anon";
    var start: usize = 0;
    var i: usize = path.len;
    while (i > 0) : (i -= 1) {
        if (path[i - 1] == '/' or path[i - 1] == '\\') {
            start = i;
            break;
        }
    }
    const basename = path[start..];
    var len: usize = 0;
    for (basename) |ch| {
        if (len >= buf.len) break;
        if ((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9')) {
            buf[len] = ch;
            len += 1;
        }
    }
    if (len == 0) return "anon";
    return buf[0..len];
}
