const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const ast_mod = @import("../../parser/ast.zig");
const token_mod = @import("../../lexer/token.zig");
const es_helpers = @import("../es_helpers.zig");
const es2022 = @import("../es2022.zig");

const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Span = token_mod.Span;
const Error = @import("../failure.zig").Error;
const ScopeId = @import("../../semantic/scope.zig").ScopeId;

/// ClassName.key = value; 할당문을 생성한다.
pub fn buildStaticFieldAssignment(self: anytype, class_name: NodeIndex, field: FieldAssignment, reference_scope: ScopeId) Error!NodeIndex {
    // ClassName
    const name_node = self.ast.getNode(class_name);
    const cls_ref = try self.makeUserRefNamedAtScope(
        self.ast.getText(name_node.data.string_ref),
        class_name,
        reference_scope,
    );
    // 타겟이 class field 를 모르는데 define 의미론이면 헬퍼로 정의한다 (#4629).
    if (self.options.use_define_for_class_fields)
        return buildPublicFieldCall(self, cls_ref, field, reference_scope);
    if (field.is_computed)
        try es_helpers.trackKnownHoistedComputedKeyRef(self, field.key, reference_scope);
    const member = if (field.is_computed) blk: {
        // computed: ClassName[key] — the member takes the key expression, not
        // its `[ … ]` wrapper (`C[[_a]]` reads the array's string, and a
        // symbol key throws).
        const key_node = self.ast.getNode(field.key);
        const actual_key = if (key_node.tag == .computed_property_key) key_node.data.unary.operand else field.key;
        const me_extra = try self.ast.addExtras(&.{
            @backingInt(cls_ref),
            @backingInt(actual_key),
            0,
        });
        break :blk try self.ast.addNode(.{
            .tag = .computed_member_expression,
            .span = field.span,
            .data = .{ .extra = me_extra },
        });
    } else blk: {
        break :blk try es_helpers.makeStaticMember(self, cls_ref, field.key, field.span);
    };
    // ClassName.key = value
    const assign = try self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = field.span,
        .data = .{ .binary = .{ .left = member, .right = try namedFieldValue(self, field, reference_scope), .flags = 0 } },
    });
    const statement = try self.ast.addNode(.{
        .tag = .expression_statement,
        .span = field.span,
        .data = .{ .unary = .{ .operand = assign, .flags = 0 } },
    });
    try @import("../legacy_assignment_field_certificate.zig").record(self, field.source_field, statement, cls_ref, field.key, self.ast.getNode(assign).data.binary.right, reference_scope);
    return statement;
}

/// define 의미론(`useDefineForClassFields=true`)으로 public field 를 낮출 때 쓰는 문장:
/// `__publicField(<obj>, <key>, <value>)`.
///
/// 왜 assign(`obj.k = v`)이 아닌가 — ES2022 public field 는 **own property 를 정의**한다.
/// 상위 클래스에 같은 이름의 setter 가 있으면 assign 은 그 setter 를 타지만 정의는 타지
/// 않고, 초기값 없는 `u;` 도 `'u' in obj === true` 여야 한다. 그 차이를 헬퍼가 메운다.
fn namedFieldValue(self: anytype, field: FieldAssignment, reference_scope: ScopeId) Error!NodeIndex {
    if (!field.name_by_key) return field.value;
    return @import("../parameter_environment.zig").nameByRuntimeKey(self, field.value, field.key, null, reference_scope, field.span);
}

fn buildPublicFieldCall(self: anytype, obj: NodeIndex, field: FieldAssignment, reference_scope: ScopeId) Error!NodeIndex {
    self.runtime_helpers.public_field = true;
    const key_arg = try es_helpers.buildDefinePropertyKeyArg(self, field.key);
    try es_helpers.trackKnownHoistedComputedKeyRef(self, key_arg, reference_scope);
    const callee = try es_helpers.makeRuntimeHelperRef(self, "__publicField");
    // Only an explicitly registered constructor-placement producer grants
    // this origin; static field/block helpers keep their existing contract.
    if (self.semantic_edit_enabled and self.native_constructor_placement_scopes.contains(@backingInt(reference_scope))) {
        const id = self.getSymbolIdAt(callee) orelse return giveUp(self, "public field callee has no exact helper identity", .{});
        try @import("../native_constructor_guard.zig").recordReference(self, callee, @fromBackingInt(id), .{ .read = true });
    }
    const value = try namedFieldValue(self, field, reference_scope);
    const call = try es_helpers.makeCallExpr(self, callee, &.{ obj, key_arg, value }, field.span);
    return es_helpers.makeExprStmt(self, call, field.span);
}

/// 클래스 밖 문장으로 옮길 static 필드 초기값을 방문한다 (#4801) — 문맥은 `enterStaticInitContext`.
fn visitStaticFieldInit(self: anytype, init_idx: NodeIndex, class_name_span: Span) Error!NodeIndex {
    const static_ctx = try es_helpers.enterStaticInitContext(self, class_name_span);
    defer es_helpers.leaveStaticInitContext(self, static_ctx);
    const class_scope = self.current_scope;
    const output_scope = if (self.semantic_edit_enabled) self.outputScopeParent(class_scope) else class_scope;
    const init = try @import("../class_strict_context.zig").visitInitializer(self, init_idx, class_scope, output_scope);
    if (self.semantic_edit_enabled)
        try self.reparentMovedStaticInitializerScopes(init, class_scope, output_scope);
    return init;
}

/// `static { this.key = init; }` for an assign-semantics static field kept in
/// the class: native static blocks run in source order with it (tsc, #5713).
fn buildStaticFieldBlock(self: anytype, source_class: NodeIndex, source_field: NodeIndex, key_idx: NodeIndex, init_idx: NodeIndex, span: Span) Error!NodeIndex {
    const class_scope = self.current_scope;
    const new_key = try self.visitNode(key_idx);
    const pe = @import("../parameter_environment.zig");
    const bound = try pe.bindRuntimeKeyClass(self, key_idx, init_idx, new_key);
    // The block body exists before its statement so the statement's
    // references and the initializer's scopes can live in the block scope.
    const body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = .{ .start = 0, .len = 0 } } });
    const block = try @import("../generated_static_block.zig").create(self, class_scope, body, span);
    const block_scope = block.scope;
    const publication = @import("../class_initializer_publication.zig").begin(self, source_class, source_field, init_idx, class_scope, block.node, body, block_scope) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return giveUp(self, "invalid class initializer creation", .{}),
    };
    if (self.semantic_edit_enabled) {
        const initializer = @import("../class_strict_context.zig");
        try initializer.moveInitializerScopes(self, init_idx, class_scope, class_scope, block_scope);
        try initializer.moveSourceReferences(self, init_idx, class_scope, class_scope, block_scope);
    }
    // New references must be born in the block that will execute the value.
    // Moving existing direct uses does not move nested bindings or their IDs.
    self.current_scope = block_scope;
    defer self.current_scope = class_scope;
    const visited_init = try self.visitNode(init_idx);
    if (self.semantic_edit_enabled)
        try self.reparentMovedStaticInitializerScopes(visited_init, class_scope, block_scope);
    const new_init = try pe.finishRuntimeKeyClass(self, bound, init_idx, visited_init, false, block_scope, span);
    const key_node = self.ast.getNode(key_idx);
    const is_computed = key_node.tag == .computed_property_key;
    if (is_computed) try es_helpers.trackKnownHoistedComputedKeyRef(self, new_key, block_scope);
    const stmt = try buildThisAssignment(self, .{
        .key = new_key,
        .value = new_init,
        .is_computed = is_computed,
        .span = span,
        .name_by_key = try pe.needsRuntimeKeyName(self, key_idx, init_idx),
    });
    self.ast.nodes.items[@backingInt(body)].data = .{ .list = try self.ast.addNodeList(&.{stmt}) };
    if (publication) |pending| @import("../class_initializer_publication.zig").seal(self, pending, new_key, new_init, stmt) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return giveUp(self, "invalid class initializer assembly", .{}),
    };
    return block.node;
}

/// Public assign/define lowering must not change private-brand installation.
/// Mixed classes retain their existing producer until its ordering contract is
/// separately implemented; no dummy private carrier or guessed scope is used.
pub fn canKeepNativePrivateInitializers(self: anytype, body: NodeIndex) bool {
    if (self.options.unsupported.privateLoweringPlan().fields) return false;
    const node = self.ast.getNode(body);
    if (node.tag != .class_body) return false;
    const list = node.data.list;
    const lower_public = !self.options.use_define_for_class_fields or self.options.unsupported.class_field;
    for (self.ast.extra_data.items[list.start .. list.start + list.len]) |raw| {
        const member = self.ast.nodes.items[raw];
        if (member.tag == .method_definition) {
            const key = self.ast.readExtraNode(member.data.extra, ast_mod.MethodExtra.key);
            if (es_helpers.isConstructorKey(self, key)) {
                const params = self.ast.functionParamsList(member);
                for (self.ast.extra_data.items[params.start .. params.start + params.len]) |parameter_raw| {
                    const parameter = self.ast.nodes.items[parameter_raw];
                    // TS parameter properties generate additional constructor
                    // assignments. Preserve that mixed producer unchanged.
                    if (parameter.tag == .formal_parameter and self.ast.readExtra(parameter.data.extra, ast_mod.FormalParameterExtra.flags) != 0) return false;
                }
            }
            continue;
        }
        if (member.tag == .static_block or member.tag == .empty_statement) continue;
        // Auto-accessors and unknown runtime member producers can add instance
        // initialization work of their own; they have no permission here.
        if (member.tag != .property_definition) return false;
        const flags = self.ast.readExtra(member.data.extra, ast_mod.PropertyExtra.flags);
        if (flags & ast_mod.PropertyFlags.type_only != 0) {
            if (self.options.strip_types) continue;
            return false;
        }
        const key = self.ast.readExtraNode(member.data.extra, ast_mod.PropertyExtra.key);
        if (self.ast.getNode(key).tag == .private_identifier) {
            if (self.ast.readExtra(member.data.extra, ast_mod.PropertyExtra.deco_len) != 0) return false;
            continue;
        }
        if (flags & ast_mod.PropertyFlags.is_static != 0) continue;
        const value = self.ast.readExtraNode(member.data.extra, ast_mod.PropertyExtra.init);
        if (lower_public and (!value.isNone() or self.options.use_define_for_class_fields)) return false;
    }
    return true;
}

pub const FieldInitializerPlan = struct {
    scope: ScopeId = .none,
    constructor_shell: NodeIndex = .none,
    capture: @import("../transformer.zig").NativeFieldCapturePlan = .{},
};

/// Allocate the actual constructor owner before any moved initializer is
/// visited. Existing source constructors retain their original exact scope.
pub fn prepareFieldInitializerPlan(self: anytype, body: NodeIndex, class_scope: ScopeId) Error!FieldInitializerPlan {
    if (!self.semantic_edit_enabled or (self.options.use_define_for_class_fields and !self.options.unsupported.class_field)) return .{};
    const list = self.ast.getNode(body).data.list;
    const keep_native_private = canKeepNativePrivateInitializers(self, body);
    var needs_constructor = false;
    var constructor: NodeIndex = .none;
    for (self.ast.extra_data.items[list.start .. list.start + list.len]) |raw| {
        const member = self.ast.nodes.items[raw];
        if (member.tag == .method_definition) {
            if (self.ast.readExtra(member.data.extra, ast_mod.MethodExtra.flags) & ast_mod.MethodFlags.is_static == 0 and
                es_helpers.isConstructorKey(self, self.ast.readExtraNode(member.data.extra, ast_mod.MethodExtra.key))) constructor = @fromBackingInt(raw);
        } else if (member.tag == .property_definition) {
            const flags = self.ast.readExtra(member.data.extra, ast_mod.PropertyExtra.flags);
            if (flags & (ast_mod.PropertyFlags.is_static | ast_mod.PropertyFlags.is_abstract | ast_mod.PropertyFlags.is_declare) != 0) continue;
            if (self.options.strip_types and flags & ast_mod.PropertyFlags.flow_variance != 0) continue;
            const key = self.ast.readExtraNode(member.data.extra, ast_mod.PropertyExtra.key);
            const init = self.ast.readExtraNode(member.data.extra, ast_mod.PropertyExtra.init);
            if (keep_native_private and self.ast.getNode(key).tag == .private_identifier) continue;
            if (!init.isNone() or (self.options.use_define_for_class_fields and self.ast.getNode(key).tag != .private_identifier)) needs_constructor = true;
        }
    }
    if (!needs_constructor) return .{};
    if (!constructor.isNone()) {
        const scope = self.outputOwnedScope(constructor) orelse
            return giveUp(self, "field initializer source constructor has no exact scope", .{});
        return .{ .scope = scope };
    }
    const zero = Span{ .start = 0, .end = 0 };
    const key = try es_helpers.makePropertyName(self, "constructor");
    const params = try self.ast.addFormalParameters(try self.ast.addNodeList(&.{}), zero);
    const empty_body = try self.ast.addNode(.{ .tag = .block_statement, .span = zero, .data = .{ .list = try self.ast.addNodeList(&.{}) } });
    const shell = try self.addExtraNode(.method_definition, zero, &.{ @backingInt(key), @backingInt(params), @backingInt(empty_body), 0, 0, 0 });
    return .{ .constructor_shell = shell, .scope = try self.addGeneratedFunctionScope(class_scope, shell) };
}

/// 단일 클래스 멤버를 분류하여 적절한 목록에 추가한다.
/// - property_definition: assign semantics 대상이면 field_assignments에, 아니면 class_members에
/// - method_definition: constructor면 기록, 일반 메서드면 class_members에
/// - 기타: class_members에 그대로 추가
/// visitClassWithAssignSemantics에서 멤버 분류에 사용되는 컨텍스트.
/// 6개 포인터 파라미터를 하나로 묶어 함수 시그니처를 단순화.
pub const ClassMemberContext = struct {
    source_class: NodeIndex = .none,
    keep_native_private_initializers: bool = false,
    field_initializer_plan: FieldInitializerPlan = .{},
    class_members: *std.ArrayList(NodeIndex),
    field_assignments: *std.ArrayList(FieldAssignment),
    member_decorators: *std.ArrayList(MemberDecoratorInfo),
    existing_constructor: *?NodeIndex,
    existing_constructor_pos: *?usize,
    /// ES2022 다운레벨링: static block → IIFE (target < es2022 일 때 사용)
    static_block_iifes: ?*std.ArrayList(NodeIndex) = null,
    /// `static_block_iifes[i]` 앞에 놓여야 할 static field 개수 (#4629).
    /// static field 와 static block 은 **소스 순서대로** 평가돼야 하는데 둘이 다른
    /// 리스트에 쌓이므로, 이 개수로 emit 때 다시 끼워 넣는다.
    static_block_field_counts: ?*std.ArrayList(u32) = null,
    /// ES2022 static block 안의 this → 클래스 이름 치환에 사용
    class_name_span: ?Span = null,
    /// useDefineForClassFields=false: static field → class 밖 할당문
    static_field_assignments: ?*std.ArrayList(FieldAssignment) = null,
    /// Native static blocks stay in the class: an assign-semantics static
    /// field becomes `static { this.x = … }` in place so both run in source
    /// order (tsc, #5713).
    static_fields_as_blocks: bool = false,
    /// constructor parameter decorator → class-level __decorateClass에 포함
    ctor_param_decos: *std.ArrayList(NodeIndex),
    /// super class가 있으면 field initializer visit 시 this → _this 치환
    has_super: bool = false,
    /// emitDecoratorMetadata: constructor 파라미터 위치 (원본 AST에서 수집)
    ctor_params: *ast_mod.NodeList = undefined,
};

pub fn classifyClassMember(
    self: anytype,
    raw_idx: u32,
    ctx: *ClassMemberContext,
) Error!void {
    const member_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
    if (member_idx.isNone()) return;
    const member = self.ast.getNode(member_idx);

    // property_definition: extra = [key, init_val, flags, deco_start, deco_len]
    if (member.tag == .property_definition) {
        try classifyPropertyDefinition(self, raw_idx, member, ctx);
        return;
    }

    // method_definition: extra = [key, params_start, params_len, body, flags, deco_start, deco_len]
    if (member.tag == .method_definition) {
        try classifyMethodDefinition(self, member_idx, member, ctx);
        return;
    }

    // ES2022 다운레벨링: static block → IIFE (target < es2022)
    if (member.tag == .static_block and ctx.static_block_iifes != null) {
        const Self = @TypeOf(self.*);
        const iife = try es2022.ES2022(Self).buildStaticBlockIIFE(self, member_idx, ctx.class_name_span);
        if (ctx.static_block_field_counts) |counts| {
            const before: u32 = if (ctx.static_field_assignments) |sfa| @intCast(sfa.items.len) else 0;
            try counts.append(self.allocator, before);
        }
        try ctx.static_block_iifes.?.append(self.allocator, iife);
        return;
    }

    if (member.tag == .accessor_property) try collectFieldDecorators(self, member_idx, ctx.member_decorators);

    // 기타 멤버 (static_block, accessor_property 등): 그대로 방문
    const new_member = try self.visitNode(@fromBackingInt(@intCast(raw_idx)));
    if (!new_member.isNone()) {
        try ctx.class_members.append(self.allocator, new_member);
    }
}

/// property_definition 멤버를 분류한다.
/// - abstract/declare → 스트리핑 (스킵)
/// - experimental decorators → member_decorators에 수집
/// - assign semantics (non-static, non-abstract, non-declare, 초기화 있음) → field_assignments에
/// - 나머지 → class_members에 그대로 방문
pub fn classifyPropertyDefinition(
    self: anytype,
    raw_idx: u32,
    member: Node,
    ctx: *ClassMemberContext,
) Error!void {
    const class_members = ctx.class_members;
    const field_assignments = ctx.field_assignments;
    const me = member.data.extra;
    const flags = self.readU32(me, ast_mod.PropertyExtra.flags);
    const is_static = (flags & ast_mod.PropertyFlags.is_static) != 0;
    const type_only = (flags & ast_mod.PropertyFlags.type_only) != 0;

    // decorator 수집 (experimental decorators — 경로와 무관하게 한 번만)
    try collectFieldDecorators(self, @fromBackingInt(raw_idx), ctx.member_decorators);
    // The type-only field itself emits nothing.
    if (self.options.strip_types and type_only) return;

    const actual_key = self.readNodeIdx(me, ast_mod.PropertyExtra.key);
    if (ctx.keep_native_private_initializers and self.ast.getNode(actual_key).tag == .private_identifier) {
        const kept = try self.visitNode(@fromBackingInt(@intCast(raw_idx)));
        if (!kept.isNone()) try class_members.append(self.allocator, kept);
        return;
    }

    // 낮추는 조건 둘: (a) useDefineForClassFields=false — 옵션이 assign 의미론을 요구,
    // (b) 타겟이 ES2022 public class field 를 모른다 (#4629) — 이땐 define 의미론을
    // 유지해야 하므로 위 buildThisAssignment 가 __publicField 로 내보낸다.
    const lower_fields = !self.options.use_define_for_class_fields or self.options.unsupported.class_field;
    if (lower_fields and !is_static and !type_only) {
        const key_idx = self.readNodeIdx(me, ast_mod.PropertyExtra.key);
        const init_idx = self.readNodeIdx(me, ast_mod.PropertyExtra.init);
        const key_node_pre = self.ast.getNode(key_idx);
        const is_private = key_node_pre.tag == .private_identifier;
        if (!init_idx.isNone()) {
            const new_key = try self.visitNode(key_idx);
            // super class가 있으면 field value의 this → _this 치환
            const saved_super_alias = self.super_call_this_alias;
            // `_this` 별칭은 **class 를 함수로 낮출 때만** 존재한다(`__callSuper` 가
            // Reflect.construct 로 새 객체를 돌려주므로). class 가 네이티브로 남는
            // es2015~es2021 에서 켜면 정의되지 않은 `_this` 를 참조하는 산출물이
            // 나온다 (#4629 에서 이 경로를 그 타겟들이 타게 되며 드러났다).
            if (ctx.has_super and self.options.unsupported.class) self.super_call_this_alias = true;
            defer self.super_call_this_alias = saved_super_alias;
            const saved_initializer_scope = self.current_scope;
            defer self.current_scope = saved_initializer_scope;
            if (!ctx.field_initializer_plan.scope.isNone()) {
                try self.reparentGeneratedBodyScopes(saved_initializer_scope, ctx.field_initializer_plan.scope, init_idx);
                try @import("../class_strict_context.zig").moveSourceReferences(self, init_idx, saved_initializer_scope, saved_initializer_scope, ctx.field_initializer_plan.scope);
                self.current_scope = ctx.field_initializer_plan.scope;
            }
            const saved_temps = self.initializer_temps;
            defer self.initializer_temps = saved_temps;
            if (!ctx.field_initializer_plan.scope.isNone())
                self.initializer_temps = @import("../class_strict_context.zig").initializerTemps(self, ctx.field_initializer_plan.scope, saved_initializer_scope);
            const field_capture_env = if (!ctx.field_initializer_plan.scope.isNone() and self.options.unsupported.arrow and !self.options.unsupported.class)
                es_helpers.pushArrowEnv(self)
            else
                null;
            defer if (field_capture_env) |env| es_helpers.popArrowEnv(self, env);
            const saved_field_capture_plan = self.native_field_capture_plan;
            defer self.native_field_capture_plan = saved_field_capture_plan;
            if (field_capture_env) |env| {
                const capture = &ctx.field_initializer_plan.capture;
                if (capture.frame == 0) capture.frame = env.capture.active_frame;
                capture.scope = ctx.field_initializer_plan.scope;
                capture.derived = ctx.has_super;
                self.capture_frame = capture.frame;
                self.capture_scope = capture.scope;
                self.native_field_capture_plan = capture;
            }
            const saved_new_target_ctx = self.new_target_ctx;
            self.new_target_ctx = .field_initializer;
            const pe = @import("../parameter_environment.zig");
            const bound = try pe.bindRuntimeKeyClass(self, key_idx, init_idx, new_key);
            const new_init = try pe.finishRuntimeKeyClass(self, bound, init_idx, try self.visitNode(init_idx), false, self.current_scope, member.span);
            self.new_target_ctx = saved_new_target_ctx;
            const key_node = self.ast.getNode(key_idx);
            const is_computed = (key_node.tag == .computed_property_key);
            if (is_computed and !self.options.use_define_for_class_fields)
                try es_helpers.trackKnownHoistedComputedKeyRef(self, new_key, self.current_scope);
            try field_assignments.append(self.allocator, .{
                .source_field = @fromBackingInt(@intCast(raw_idx)),
                .key = new_key,
                .value = new_init,
                .is_computed = is_computed,
                .span = member.span,
                .name_by_key = try @import("../parameter_environment.zig").needsRuntimeKeyName(self, key_idx, init_idx),
            });
            // Private field: class body 의 declaration 도 유지해야 JS engine 이 인식. fall through
            // 해서 아래 `visitNode` 분기로 가서 `#x;` (또는 init 까지 포함된) declaration emit.
            // (constructor 안 assignment 와 별개 — `#x = 1;` 형태는 declaration `#x;` 도 필요.)
            if (is_private) {
                // init 은 constructor 로 옮겼으니 declaration 만 남기기 위해 PropertyExtra.init 을
                // .none 으로 emit. 직접 새 노드 build:
                const empty_init = ast_mod.NodeIndex.none;
                // The constructor's `this.#x` already owns `new_key`; the
                // declaration takes its own copy so no node has two parents (#5677).
                const decl_key = try self.ast.addNode(self.ast.getNode(new_key));
                const new_prop_extra = try self.ast.addExtras(&.{
                    @backingInt(decl_key),
                    @backingInt(empty_init),
                    flags,
                    self.readU32(me, ast_mod.PropertyExtra.deco_start),
                    self.readU32(me, ast_mod.PropertyExtra.deco_len),
                });
                const new_prop = try self.ast.addNode(.{
                    .tag = .property_definition,
                    .span = member.span,
                    .data = .{ .extra = new_prop_extra },
                });
                try ctx.class_members.append(self.allocator, new_prop);
            }
            return;
        }
        // init 이 없을 때 — assign 의미론에선 public field 를 elide 해도 된다(TS 규칙).
        // 하지만 define 의미론에선 필드가 **존재해야** 한다(`'u' in obj === true`) →
        // `void 0` 으로 정의한다 (#4629).
        if (!is_private and self.options.use_define_for_class_fields) {
            const new_key = try self.visitNode(key_idx);
            const key_node2 = self.ast.getNode(key_idx);
            try field_assignments.append(self.allocator, .{
                .key = new_key,
                .value = try es_helpers.makeVoidZero(self, member.span),
                .is_computed = (key_node2.tag == .computed_property_key),
                .span = member.span,
            });
            return;
        }
        if (is_private) {
            const new_member = try self.visitNode(@fromBackingInt(@intCast(raw_idx)));
            if (!new_member.isNone()) {
                try ctx.class_members.append(self.allocator, new_member);
            }
        }
        return;
    }

    // static field — 같은 두 조건. A private field keeps define semantics:
    // it reaches here only when the target supports it natively, and
    // `C.#x = v` outside the class body is a SyntaxError (tsc keeps it too).
    const is_private_key = self.ast.getNode(self.readNodeIdx(me, ast_mod.PropertyExtra.key)).tag == .private_identifier;
    if (lower_fields and is_static and !is_private_key) {
        const key_idx = self.readNodeIdx(me, ast_mod.PropertyExtra.key);
        const init_idx = self.readNodeIdx(me, ast_mod.PropertyExtra.init);
        // 초기값 없음: assign 의미론에선 타입 선언일 뿐이라 제거(TS 규칙), define 의미론에선
        // 필드가 **존재해야** 한다(`'u' in C === true`) → `void 0` 으로 정의 (#5714).
        if (init_idx.isNone() and !self.options.use_define_for_class_fields) return;
        if (init_idx.isNone()) {
            if (ctx.static_field_assignments) |sfa| {
                try sfa.append(self.allocator, .{
                    .key = try self.visitNode(key_idx),
                    .value = try es_helpers.makeVoidZero(self, member.span),
                    .is_computed = self.ast.getNode(key_idx).tag == .computed_property_key,
                    .span = member.span,
                });
            }
            return;
        }
        if (ctx.static_fields_as_blocks) {
            try ctx.class_members.append(self.allocator, try buildStaticFieldBlock(self, ctx.source_class, @fromBackingInt(raw_idx), key_idx, init_idx, member.span));
            return;
        }
        // 초기값 있음 → class 밖 할당문으로 이동 (Foo.z = 2)
        if (ctx.static_field_assignments) |sfa| {
            const new_key = try self.visitNode(key_idx);
            const pe = @import("../parameter_environment.zig");
            const bound = try pe.bindRuntimeKeyClass(self, key_idx, init_idx, new_key);
            const visited_init = if (ctx.class_name_span) |class_span|
                try visitStaticFieldInit(self, init_idx, class_span)
            else
                try self.visitNode(init_idx);
            const new_init = try pe.finishRuntimeKeyClass(self, bound, init_idx, visited_init, false, self.current_scope, member.span);
            const key_node = self.ast.getNode(key_idx);
            try sfa.append(self.allocator, .{
                .source_field = @fromBackingInt(@intCast(raw_idx)),
                .key = new_key,
                .value = new_init,
                .is_computed = (key_node.tag == .computed_property_key),
                .span = member.span,
                .name_by_key = try @import("../parameter_environment.zig").needsRuntimeKeyName(self, key_idx, init_idx),
            });
            return;
        }
        // static_field_assignments가 없으면 (use_define_for_class_fields=true) 그대로 유지
    }

    // 그 외: 그대로 방문
    const new_member = try self.visitNode(@fromBackingInt(@intCast(raw_idx)));
    if (!new_member.isNone()) {
        try class_members.append(self.allocator, new_member);
    }
}

/// method_definition 멤버를 분류한다.
/// - constructor → existing_constructor/existing_constructor_pos에 기록
/// - experimental decorators가 있는 일반 메서드 → member_decorators에 수집
/// - 나머지 → class_members에 추가
pub fn classifyMethodDefinition(
    self: anytype,
    member_idx: NodeIndex,
    member: Node,
    ctx: *ClassMemberContext,
) Error!void {
    const class_members = ctx.class_members;
    const member_decorators = ctx.member_decorators;
    const me = member.data.extra;
    const flags = self.readU32(me, ast_mod.MethodExtra.flags);
    const is_static = (flags & ast_mod.MethodFlags.is_static) != 0;
    const params_list_m = self.ast.functionParamsList(member);

    // constructor 감지
    const is_ctor = !is_static and es_helpers.isConstructorKey(self, self.readNodeIdx(me, ast_mod.MethodExtra.key));

    if (is_ctor) {
        const saved_field_capture_plan = self.native_field_capture_plan;
        defer self.native_field_capture_plan = saved_field_capture_plan;
        if (!ctx.field_initializer_plan.scope.isNone() and self.options.unsupported.arrow and !self.options.unsupported.class) {
            ctx.field_initializer_plan.capture.scope = ctx.field_initializer_plan.scope;
            ctx.field_initializer_plan.capture.derived = ctx.has_super;
            self.native_field_capture_plan = &ctx.field_initializer_plan.capture;
        }
        // constructor parameter decorator → class-level __decorateClass에 포함
        if (self.options.experimental_decorators) {
            try self.collectParamDecorators(ctx.ctor_param_decos, params_list_m);
            // emitDecoratorMetadata: 원본 AST에서 constructor 파라미터 위치 저장
            ctx.ctor_params.* = params_list_m;
        }

        const new_member = try self.visitMethodDefinition(member_idx, member);
        if (!new_member.isNone()) try self.remapCopiedScopeOwner(member_idx, new_member);
        if (!new_member.isNone()) {
            ctx.existing_constructor.* = new_member;
            ctx.existing_constructor_pos.* = class_members.items.len;
            try class_members.append(self.allocator, new_member);
        }
        return;
    }

    // 일반 메서드: member decorator + parameter decorator 수집 (single-pass)
    if (self.options.experimental_decorators) {
        const deco_start = self.readU32(me, ast_mod.MethodExtra.deco_start);
        const deco_len = self.readU32(me, ast_mod.MethodExtra.deco_len);
        if (deco_len > 0 or params_list_m.len > 0) {
            const key_idx = self.readNodeIdx(me, ast_mod.MethodExtra.key);
            const new_key = (try es_helpers.makeLegacyDecoratorComputedKeyRef(self, key_idx)) orelse
                try self.visitNode(key_idx);
            try self.collectMemberDecorators(
                member_decorators,
                deco_start,
                deco_len,
                params_list_m,
                new_key,
                is_static,
                1,
                params_list_m,
                member_idx,
            );
        }
    }

    const new_member = try self.visitMethodDefinition(member_idx, member);
    if (!new_member.isNone()) try self.remapCopiedScopeOwner(member_idx, new_member);
    if (!new_member.isNone()) {
        try class_members.append(self.allocator, new_member);
    }
}

/// 수집된 field assignments를 constructor에 삽입한다.
/// 기존 constructor가 있으면 body에 삽입하고, 없으면 새로 생성한다.
pub fn applyFieldAssignments(
    self: anytype,
    class_members: *std.ArrayList(NodeIndex),
    fields: []const FieldAssignment,
    existing_constructor: ?NodeIndex,
    existing_constructor_pos: ?usize,
    has_super: bool,
    class_scope: ScopeId,
    plan: FieldInitializerPlan,
) Error!void {
    const saved_scope = self.current_scope;
    defer self.current_scope = saved_scope;
    if (!plan.scope.isNone()) self.current_scope = plan.scope;
    if (existing_constructor) |ctor_idx| {
        // 기존 constructor의 body에 field assignments 삽입
        const updated_ctor = try insertFieldAssignmentsIntoConstructor(self, ctor_idx, fields, has_super, plan.capture.this_declaration);
        // position으로 직접 교체 (선형 검색 불필요)
        if (existing_constructor_pos) |pos| {
            class_members.items[pos] = updated_ctor;
        }
    } else {
        // constructor가 없으면 새로 생성
        const new_ctor = try buildConstructorWithFieldAssignments(self, fields, has_super, class_scope, plan);
        // class body 맨 앞에 삽입
        try class_members.insert(self.allocator, 0, new_ctor);
    }
}

/// useDefineForClassFields=false: instance field → constructor this.x = value 정보
pub const FieldAssignment = struct {
    source_field: NodeIndex = .none,
    key: NodeIndex,
    value: NodeIndex,
    is_computed: bool,
    span: Span,
    /// The value is an anonymous function/class named by a runtime computed
    /// key; the key temp names it where the assignment is built (#5527).
    name_by_key: bool = false,
};

/// experimentalDecorators: member decorator 정보
pub const MemberDecoratorInfo = struct {
    /// decorator expression들 (new AST)
    decorators: []NodeIndex,
    /// member key (new AST)
    key: NodeIndex,
    /// static 여부
    is_static: bool,
    /// descriptor 종류: 1=method, 2=property
    kind: u32,
    /// emitDecoratorMetadata: 원본 AST 파라미터 리스트
    params: ast_mod.NodeList = .{ .start = 0, .len = 0 },
    /// emitDecoratorMetadata: 원본 AST member (method / property) — its kind and
    /// type annotations decide the metadata (#5587).
    member: NodeIndex = .none,
};

/// decorator 노드에서 expression 부분을 visit하여 반환.
/// decorator 태그이면 operand(expression)를, 아니면 노드 자체를 visit.
pub fn visitDecoratorExpression(self: anytype, raw_idx: u32) Error!NodeIndex {
    const deco_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
    if (deco_idx.isNone()) return .none;
    const deco_node = self.ast.getNode(deco_idx);
    return if (deco_node.tag == .decorator)
        self.visitNode(deco_node.data.unary.operand)
    else
        self.visitNode(@fromBackingInt(@intCast(raw_idx)));
}

/// TypeScript decorates every instance member before the static ones.
pub fn orderMembersForDecoration(members: []MemberDecoratorInfo) void {
    std.mem.sort(MemberDecoratorInfo, members, {}, struct {
        fn before(_: void, a: MemberDecoratorInfo, b: MemberDecoratorInfo) bool {
            return !a.is_static and b.is_static;
        }
    }.before);
}

/// experimentalDecorators: 필드(`x`)와 자동 접근자(`accessor x`)의 decorator 를 수집한다. 자동 접근자는
/// 프로토타입의 getter/setter 라서 메서드처럼 descriptor 를 넘긴다.
pub fn collectFieldDecorators(self: anytype, member_idx: NodeIndex, list: *std.ArrayList(MemberDecoratorInfo)) Error!void {
    if (!self.options.experimental_decorators) return;
    const member = self.ast.getNode(member_idx);
    const extra = member.data.extra;
    const deco_len = self.readU32(extra, ast_mod.PropertyExtra.deco_len);
    if (deco_len == 0) return;
    const deco_start = self.readU32(extra, ast_mod.PropertyExtra.deco_start);
    const is_static = self.readU32(extra, ast_mod.PropertyExtra.flags) & ast_mod.PropertyFlags.is_static != 0;
    const key_idx = self.readNodeIdx(extra, ast_mod.PropertyExtra.key);
    const new_key = (try es_helpers.makeLegacyDecoratorComputedKeyRef(self, key_idx)) orelse
        try self.visitNode(key_idx);
    const empty: ast_mod.NodeList = .{ .start = 0, .len = 0 };
    const kind: u32 = if (member.tag == .accessor_property) 1 else 2;
    try self.collectMemberDecorators(list, deco_start, deco_len, empty, new_key, is_static, kind, empty, member_idx);
}

/// experimentalDecorators: member/parameter decorator를 수집하여 MemberDecoratorInfo에 저장.
/// parameter decorator는 __decorateParam(index, dec) 호출 노드로 래핑.
/// params_start/params_len이 0이면 parameter decorator 수집을 건너뜀.
pub fn collectMemberDecorators(
    self: anytype,
    list: *std.ArrayList(MemberDecoratorInfo),
    deco_start: u32,
    deco_len: u32,
    params: ast_mod.NodeList,
    key: NodeIndex,
    is_static: bool,
    kind: u32,
    orig_params: ast_mod.NodeList,
    member: NodeIndex,
) Error!void {
    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);

    // 1) member decorator (method/property 자체에 붙은 decorator)
    if (deco_len > 0) {
        var deco_i: u32 = 0;
        while (deco_i < deco_len) : (deco_i += 1) {
            const raw_idx = self.ast.extra_data.items[deco_start + deco_i];
            try self.scratch.append(self.allocator, try self.visitDecoratorExpression(raw_idx));
        }
    }

    // 2) parameter decorator → __decorateParam(index, dec). 식은 목록 순서로 평가하고 적용은
    //    뒤에서부터 하므로, tsc 처럼 뒤에 둬야 parameter → method 순서로 적용된다.
    if (params.len > 0) {
        try self.appendParamDecorators(&self.scratch, params);
    }

    const collected = self.scratch.items[scratch_top..];
    if (collected.len == 0) return;

    const deco_nodes = try self.allocator.alloc(NodeIndex, collected.len);
    @memcpy(deco_nodes, collected);

    try list.append(self.allocator, .{
        .decorators = deco_nodes,
        .key = key,
        .is_static = is_static,
        .kind = kind,
        .params = orig_params,
        .member = member,
    });
}

/// __decorateParam(index, decorator) 호출 expression 노드 생성
/// constructor의 parameter decorator만 수집하여 __decorateParam 노드 리스트에 추가.
/// collectMemberDecorators의 param 수집 부분과 동일한 appendParamDecorators를 사용.
pub fn collectParamDecorators(
    self: anytype,
    list: *std.ArrayList(NodeIndex),
    params: ast_mod.NodeList,
) Error!void {
    try self.appendParamDecorators(list, params);
}

/// parameter decorator를 __decorateParam(index, dec) 형태로 변환하여 list에 추가.
/// collectMemberDecorators와 collectParamDecorators 양쪽에서 사용.
pub fn appendParamDecorators(
    self: anytype,
    list: anytype,
    params: ast_mod.NodeList,
) Error!void {
    const zero_span = Span{ .start = 0, .end = 0 };
    var param_i: u32 = 0;
    while (param_i < params.len) : (param_i += 1) {
        const raw_idx = self.ast.extra_data.items[params.start + param_i];
        const p_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
        if (p_idx.isNone()) continue;
        const param = self.ast.getNode(p_idx);
        if (param.tag != .formal_parameter) continue;
        const pe = param.data.extra;
        const pdeco_start = self.ast.extra_data.items[pe + 4];
        const pdeco_len = self.ast.extra_data.items[pe + 5];
        if (pdeco_len == 0) continue;

        var pdeco_i: u32 = 0;
        while (pdeco_i < pdeco_len) : (pdeco_i += 1) {
            const deco_raw_idx = self.ast.extra_data.items[pdeco_start + pdeco_i];
            const dec_expr = try self.visitDecoratorExpression(deco_raw_idx);
            const param_deco = try self.buildDecorateParamCall(param_i, dec_expr, zero_span);
            try list.append(self.allocator, param_deco);
        }
        // The exact expressions now belong to the emitted __decorateParam
        // calls. Remove their old parameter-metadata edges before visiting
        // or copying the method; a later analyzer must not visit both sites.
        self.ast.extra_data.items[pe + ast_mod.FormalParameterExtra.deco_start] = 0;
        self.ast.extra_data.items[pe + ast_mod.FormalParameterExtra.deco_len] = 0;
    }
}

pub fn buildDecorateParamCall(
    self: anytype,
    param_index: usize,
    dec_expr: NodeIndex,
    span: Span,
) Error!NodeIndex {
    // callee: __decorateParam (#1621: minify 시 $dK 축약)
    const callee = try es_helpers.makeRuntimeHelperRef(self, "__decorateParam");

    // arg1: index (numeric literal)
    var index_buf: [10]u8 = undefined;
    const index_text = std.fmt.bufPrint(&index_buf, "{d}", .{param_index}) catch "0";
    const index_span = try self.ast.addString(index_text);
    const index_node = try self.ast.addNode(.{
        .tag = .numeric_literal,
        .span = index_span,
        .data = .{ .number_bytes = @bitCast(@as(f64, @floatFromInt(param_index))) },
    });

    // arg2: decorator expression
    const args = try self.ast.addNodeList(&.{ index_node, dec_expr });
    return self.addExtraNode(.call_expression, span, &.{
        @backingInt(callee), args.start, args.len, 0,
    });
}

/// useDefineForClassFields=false: 기존 constructor body에 field assignments 삽입.
/// super()가 있으면 그 뒤에, 없으면 body 맨 앞에 삽입.
pub fn insertFieldAssignmentsIntoConstructor(
    self: anytype,
    ctor_idx: NodeIndex,
    fields: []const FieldAssignment,
    has_super: bool,
    capture_declaration: NodeIndex,
) Error!NodeIndex {
    // method_definition: extra = [key(0), params(1), body(2), flags(3), deco_start(4), deco_len(5)]
    const ctor_node = self.ast.getNode(ctor_idx);
    const ce = ctor_node.data.extra;
    // extra_data에서 값만 미리 복사 (이후 AST 변형으로 슬라이스가 무효화될 수 있음)
    const ctor_e0 = self.ast.extra_data.items[ce];
    const ctor_e1 = self.ast.extra_data.items[ce + 1];
    const ctor_e2 = self.ast.extra_data.items[ce + 2];
    const ctor_e3 = self.ast.extra_data.items[ce + 3];
    const ctor_e4 = self.ast.extra_data.items[ce + 4];
    const ctor_e5 = self.ast.extra_data.items[ce + 5];
    const body_idx: NodeIndex = @fromBackingInt(@intCast(ctor_e2));

    if (body_idx.isNone()) return ctor_idx;
    if (self.ast.getNode(body_idx).tag != .block_statement) return ctor_idx;

    if (self.semantic_edit_enabled) {
        const owner = self.outputOwnedScope(ctor_idx) orelse return giveUp(self, "public initializer constructor has no actual owner", .{});
        if (owner != self.current_scope) return giveUp(self, "public initializer lost its selected constructor scope", .{});
        try @import("../native_constructor_timing.zig").registerPlacementOwner(self, owner);
    }

    // field assignments 를 먼저 빌드 (buildThisAssignment 가 AST 변형 — splice 전에 완료).
    const prefix: usize = if (capture_declaration.isNone()) 0 else 1;
    const field_stmts = try self.allocator.alloc(NodeIndex, fields.len + prefix);
    defer self.allocator.free(field_stmts);
    if (prefix != 0) field_stmts[0] = capture_declaration;
    for (fields, 0..) |field, i| field_stmts[i + prefix] = try buildThisAssignment(self, field);

    // The initializer plan already selected this exact constructor scope.
    // Share the native super-site producer rather than guessing a top-level
    // statement position (which prepended before a deferred arrow call).
    const new_body = if (has_super)
        try self.insertStatementsAfterSuper(body_idx, field_stmts)
    else
        try spliceBlockStmtsAt(self, body_idx, 0, field_stmts);

    // constructor method_definition을 새 body로 재생성
    // extra: [key(0), params(1), body(2), flags(3), deco_start(4), deco_len(5)]
    const updated = try self.addExtraNode(.method_definition, ctor_node.span, &.{
        ctor_e0,               ctor_e1,
        @backingInt(new_body), ctor_e3,
        ctor_e4,               ctor_e5,
    });
    // The rebuilt constructor keeps its function scope. A retained non-simple
    // parameter list keeps its own parameter scope (#5652); without the
    // constructor's owner the body fell outside that scope and lost the
    // parameter bindings (`this.value = value` became a global read).
    if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(ctor_idx, updated);
    return updated;
}

/// `this.#storage_name` private field access 노드 생성. private_field_expression 태그 사용.
/// 일반 static_member_expression + private_identifier child 조합은 transformer 의 private field
/// WeakMap dispatch 를 못 타므로 이 helper 로 통일.
pub fn makeThisPrivateField(self: anytype, storage_span: Span) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    const this_node = try self.ast.addNode(.{
        .tag = .this_expression,
        .span = zero_span,
        .data = .{ .none = 0 },
    });
    const storage_ref = try self.ast.addNode(.{
        .tag = .private_identifier,
        .span = storage_span,
        .data = .{ .string_ref = storage_span },
    });
    return self.addExtraNode(.private_field_expression, zero_span, &.{
        @backingInt(this_node), @backingInt(storage_ref), 0,
    });
}

/// block_statement body에서 첫 super() 호출 뒤에 stmt를 삽입한 새 block_statement 반환.
/// super() 없으면 body 시작에 prepend. block_statement 가 아니면 prependStatementsToBody fallback.
pub fn insertAfterSuperCall(self: anytype, body_idx: NodeIndex, stmt: NodeIndex) Error!NodeIndex {
    if (body_idx.isNone()) return body_idx;
    if (self.ast.getNode(body_idx).tag != .block_statement) {
        return self.prependStatementsToBody(body_idx, &.{stmt});
    }
    const insert_pos = findSuperCallInsertPos(self, body_idx) orelse 0;
    return spliceBlockStmtsAt(self, body_idx, insert_pos, &.{stmt});
}

/// super() 호출 expression_statement인지 판별
pub fn isSuperCallStatement(self: anytype, idx: NodeIndex) bool {
    if (idx.isNone()) return false;
    const stmt = self.ast.getNode(idx);
    if (stmt.tag != .expression_statement) return false;
    const expr_idx = stmt.data.unary.operand;
    if (expr_idx.isNone()) return false;
    var expr = self.ast.getNode(expr_idx);
    // Native constructor capture cells store the successful super result.
    if (expr.tag == .assignment_expression) expr = self.ast.getNode(expr.data.binary.right);
    if (expr.tag != .call_expression) return false;
    // call_expression: extra = [callee, args_start, args_len, flags]
    const ce = expr.data.extra;
    if (ce >= self.ast.extra_data.items.len) return false;
    const callee_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[ce]));
    if (callee_idx.isNone()) return false;
    const callee = self.ast.getNode(callee_idx);
    return callee.tag == .super_expression;
}

/// block_statement body 에서 첫 super() 호출 stmt 직후 인덱스 반환. 없으면 null.
/// body_idx 가 block_statement 가 아니면 null.
fn findSuperCallInsertPos(self: anytype, body_idx: NodeIndex) ?u32 {
    if (body_idx.isNone()) return null;
    const body = self.ast.getNode(body_idx);
    if (body.tag != .block_statement) return null;
    const list = body.data.list;
    const stmts = self.ast.extra_data.items[list.start .. list.start + list.len];
    for (stmts, 0..) |raw, idx| {
        if (isSuperCallStatement(self, @fromBackingInt(@intCast(raw)))) return @intCast(idx + 1);
    }
    return null;
}

pub const SuperSpreadArgsShell = struct {
    params_node: NodeIndex,
    super_stmt: NodeIndex,
    args_binding: NodeIndex,
    args_ref: NodeIndex,
};

/// derived class 합성 constructor 의 기본 shell `(...args)` 과 `super(...args);` 를 생성.
/// has_super=true 경로에서만 호출. 두 노드는 독립 반환 — caller 가 scratch/body 조립에 배치.
pub fn buildSuperSpreadArgsShell(self: anytype, class_scope: ScopeId) Error!SuperSpreadArgsShell {
    return buildSuperSpreadArgsShellInScope(self, class_scope, .none);
}

fn buildSuperSpreadArgsShellInScope(self: anytype, class_scope: ScopeId, constructor_scope: ScopeId) Error!SuperSpreadArgsShell {
    const zero_span = Span{ .start = 0, .end = 0 };
    const args_name = try es_helpers.resolveSyntheticNameAvoidingDynamicEval(self, "args", class_scope);
    const args_span = try self.ast.addString(args_name);

    // ...args formal parameter
    const args_id = try es_helpers.makeSyntheticBinding(self, args_span);
    const rest = try self.ast.addNode(.{
        .tag = .rest_element,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = args_id, .flags = 0 } },
    });
    const params_list = try self.ast.addNodeList(&.{rest});
    const params_node = try self.ast.addFormalParameters(params_list, zero_span);

    // super(...args) expression_statement
    const super_expr = try self.ast.addNode(.{
        .tag = .super_expression,
        .span = zero_span,
        .data = .{ .none = 0 },
    });
    const args_ref = if (!constructor_scope.isNone()) blk: {
        const id = try self.declareSyntheticInScope(args_id, zero_span, .parameter, constructor_scope);
        break :blk try es_helpers.makeTempRefFromIdentity(self, .{ .span = args_span, .symbol_id = id, .owner_scope = constructor_scope, .reference_scope = constructor_scope }, zero_span, .{ .read = true });
    } else try es_helpers.makeSyntheticRefFromSpan(self, args_span);
    const spread_args = try self.ast.addNode(.{
        .tag = .spread_element,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = args_ref, .flags = 0 } },
    });
    const call_args = try self.ast.addNodeList(&.{spread_args});
    const super_call = try self.addExtraNode(.call_expression, zero_span, &.{
        @backingInt(super_expr), call_args.start, call_args.len, 0,
    });
    const super_stmt = try self.ast.addNode(.{
        .tag = .expression_statement,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = super_call, .flags = 0 } },
    });

    return .{
        .params_node = params_node,
        .super_stmt = super_stmt,
        .args_binding = args_id,
        .args_ref = args_ref,
    };
}

/// Register the generated rest parameter and its `super(...args)` read in the
/// exact function scope owned by the synthesized constructor method.
pub fn bindSuperSpreadArgs(
    self: anytype,
    owner: NodeIndex,
    parent_scope: ScopeId,
    binding: NodeIndex,
    reference: NodeIndex,
) Error!void {
    if (!self.semantic_edit_enabled) return;
    if (owner.isNone() or self.ast.getNode(owner).tag != .method_definition or parent_scope.isNone())
        return giveUp(self, "invalid generated super constructor semantic owner", .{});
    const function_scope = try self.addGeneratedFunctionScope(parent_scope, owner);
    const binding_span = self.ast.getNode(binding).span;
    const symbol = try self.declareSyntheticInScope(binding, binding_span, .parameter, function_scope);
    try self.addSyntheticRefInScope(reference, symbol, function_scope, .{ .read = true });
}

/// block_statement body 에 new_stmts 를 insert_pos 위치에 splice 한 새 block_statement 반환.
/// body 가 block_statement 가 아니면 body_idx 그대로 반환 (caller 가 fallback 처리).
/// 선행 조건: new_stmts 생성 시 발생하는 AST 변형은 이 함수 호출 전에 완료되어야 함 —
/// 본 함수는 old stmts 인덱스를 extra_data 재할당 후에도 `self.ast.extra_data.items` 로
/// 재접근하여 읽기만 수행.
fn spliceBlockStmtsAt(
    self: anytype,
    body_idx: NodeIndex,
    insert_pos: u32,
    new_stmts: []const NodeIndex,
) Error!NodeIndex {
    if (body_idx.isNone()) return body_idx;
    const body = self.ast.getNode(body_idx);
    if (body.tag != .block_statement) return body_idx;

    const old_list = body.data.list;
    const old_start = old_list.start;
    const old_len = old_list.len;
    const clamped: u32 = if (insert_pos > old_len) old_len else insert_pos;

    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);

    var i: u32 = 0;
    while (i < clamped) : (i += 1) {
        const raw = self.ast.extra_data.items[old_start + i];
        try self.scratch.append(self.allocator, @fromBackingInt(@intCast(raw)));
    }
    for (new_stmts) |s| try self.scratch.append(self.allocator, s);
    while (i < old_len) : (i += 1) {
        const raw = self.ast.extra_data.items[old_start + i];
        try self.scratch.append(self.allocator, @fromBackingInt(@intCast(raw)));
    }

    const new_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    return self.ast.addNode(.{
        .tag = .block_statement,
        .span = body.span,
        .data = .{ .list = new_list },
    });
}

/// useDefineForClassFields=false: constructor가 없을 때 새로 생성.
/// extends가 있으면 super(...args) 호출 포함.
pub fn buildConstructorWithFieldAssignments(
    self: anytype,
    fields: []const FieldAssignment,
    has_super: bool,
    class_scope: ScopeId,
    plan: FieldInitializerPlan,
) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };

    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);

    // extends가 있으면: constructor(...args) { super(...args); this.x = v; }
    var super_shell: ?SuperSpreadArgsShell = null;
    const params_node: NodeIndex = if (has_super) blk: {
        const shell = try buildSuperSpreadArgsShellInScope(self, class_scope, plan.scope);
        super_shell = shell;
        try self.scratch.append(self.allocator, shell.super_stmt);
        break :blk shell.params_node;
    } else blk: {
        const empty_params = try self.ast.addNodeList(&.{});
        break :blk try self.ast.addFormalParameters(empty_params, zero_span);
    };

    // The field capture reads `this` only after a derived super() has returned.
    if (!plan.capture.this_declaration.isNone()) try self.scratch.append(self.allocator, plan.capture.this_declaration);

    // this.x = value 할당들
    for (fields) |field| {
        const stmt = try buildThisAssignment(self, field);
        try self.scratch.append(self.allocator, stmt);
    }

    const body_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    const body = try self.ast.addNode(.{
        .tag = .block_statement,
        .span = zero_span,
        .data = .{ .list = body_list },
    });

    // constructor key
    const ctor_key = try es_helpers.makePropertyName(self, "constructor");

    const empty_decos = try self.ast.addNodeList(&.{});
    const ctor_extra = try self.ast.addExtras(&.{
        @backingInt(ctor_key), @backingInt(params_node),
        @backingInt(body), 0, // flags=0 (non-static, normal method)
        empty_decos.start, empty_decos.len,
    });
    const constructor = if (!plan.constructor_shell.isNone()) blk: {
        self.ast.nodes.items[@backingInt(plan.constructor_shell)].data.extra = ctor_extra;
        break :blk plan.constructor_shell;
    } else try self.ast.addNode(.{ .tag = .method_definition, .span = zero_span, .data = .{ .extra = ctor_extra } });
    if (plan.scope.isNone()) if (super_shell) |shell| try bindSuperSpreadArgs(self, constructor, class_scope, shell.args_binding, shell.args_ref);
    return constructor;
}

/// this.key = value; expression statement 생성
pub fn buildThisAssignment(self: anytype, field: FieldAssignment) Error!NodeIndex {
    if (self.options.use_define_for_class_fields) {
        const this_for_define = try es_helpers.makeThisExpr(self, field.span);
        return buildPublicFieldCall(self, this_for_define, field, self.current_scope);
    }
    const this_node = try self.ast.addNode(.{
        .tag = .this_expression,
        .span = field.span,
        .data = .{ .none = 0 },
    });

    // computed key 또는 string/numeric literal key: this[key] = value
    // 일반 identifier key: this.key = value
    // string literal ("foo")이나 numeric literal (0)은 dot notation 불가 → bracket notation
    const key_node = self.ast.getNode(field.key);
    const needs_bracket = field.is_computed or key_node.tag == .string_literal or key_node.tag == .numeric_literal;
    const member = if (needs_bracket) blk: {
        // computed_property_key의 내부 expression을 꺼냄
        const actual_key = if (key_node.tag == .computed_property_key) key_node.data.unary.operand else field.key;
        const member_extra = try self.ast.addExtras(&.{ @backingInt(this_node), @backingInt(actual_key), 0 });
        break :blk try self.ast.addNode(.{
            .tag = .computed_member_expression,
            .span = field.span,
            .data = .{ .extra = member_extra },
        });
    } else blk: {
        const member_extra = try self.ast.addExtras(&.{ @backingInt(this_node), @backingInt(field.key), 0 });
        break :blk try self.ast.addNode(.{
            .tag = .static_member_expression,
            .span = field.span,
            .data = .{ .extra = member_extra },
        });
    };

    const assign = try self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = field.span,
        .data = .{ .binary = .{ .left = member, .right = try namedFieldValue(self, field, self.current_scope), .flags = 0 } },
    });
    const statement = try self.ast.addNode(.{
        .tag = .expression_statement,
        .span = field.span,
        .data = .{ .unary = .{ .operand = assign, .flags = 0 } },
    });
    try @import("../legacy_assignment_field_certificate.zig").record(self, field.source_field, statement, this_node, field.key, self.ast.getNode(assign).data.binary.right, self.current_scope);
    return statement;
}
