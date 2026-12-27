//! Class + Decorator 변환
//!
//! visitClass, visitClassWithAssignSemantics, experimental decorators,
//! field assignments, constructor injection 등.

const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const ast_mod = @import("../../parser/ast.zig");
const ast_walk = @import("../../parser/ast_walk.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const transformer_mod = @import("../transformer.zig");
const Transformer = transformer_mod.Transformer;
const Error = Transformer.Error;
const ScopeId = @import("../../semantic/scope.zig").ScopeId;
const Span = @import("../../lexer/token.zig").Span;
const class_visit_mod = @import("class_visit.zig");
pub const visitClass = class_visit_mod.visitClass;
const shouldDropClassExprName = class_visit_mod.shouldDropClassExprName;
const classBodyHasLowerableMember = class_visit_mod.classBodyHasLowerableMember;
// #3/#4: assign-semantics 경로의 private member 다운레벨용 (fast path 와 공유).
const classBodyHasStaticPrivateMember = class_visit_mod.classBodyHasStaticPrivateMember;
const wrapClassExprInIIFE = class_visit_mod.wrapClassExprInIIFE;
const es_helpers = @import("../es_helpers.zig");
const es2022 = @import("../es2022.zig");
const class_private_fields = @import("../es2015_class/private_fields.zig");
const PrivateMethodMapping = Transformer.PrivateMethodMapping;

/// Preserve the producer handle for class computed-key memo temps. The
/// eventual `var` binding is hoisted outside the class, but references created
/// here belong to this lexical owner and should not rediscover their identity
/// from the generated spelling and source span.
fn captureClassComputedKey(self: *Transformer, value: NodeIndex, span: Span) Error!es_helpers.TempCapture {
    return es_helpers.captureToTrackedTemp(self, value, span);
}

fn captureHoistedClassComputedKey(self: *Transformer, value: NodeIndex, span: Span) Error!es_helpers.TempCapture {
    const saved_scope = self.current_scope;
    defer self.current_scope = saved_scope;
    if (self.semantic_edit_enabled) {
        const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
        if (!saved_scope.isNone() and scopes[saved_scope.toIndex()].kind == .class_body)
            self.current_scope = self.outputScopeParent(saved_scope);
    }
    // This assignment executes before the class. Its read inside the class
    // will use the same producer identity with that consumer's actual scope.
    const capture = try captureClassComputedKey(self, value, span);
    const target = self.ast.getNode(capture.paren_assign).data.binary.left;
    self.ast.setTag(target, .assignment_target_identifier);
    return capture;
}

fn makeClassComputedKeyRead(self: *Transformer, capture: es_helpers.TempCapture, span: Span) Error!NodeIndex {
    var scoped = capture;
    scoped.reference_scope = self.current_scope;
    // In the default of a parameter the variable belongs to the body of the function, where the
    // class moves to later. The read waits until then.
    if (capture.symbol_id) |id| if (self.semantic_editor) |*editor| if (!editor.visibleFrom(id, self.current_scope)) {
        if (capture.temp_producer_id orelse self.tempProducerIdForSymbolId(id)) |producer| {
            const read = try es_helpers.makeTempVarRef(self, capture.span, span);
            try self.trackCapturedTempReference(producer, capture.span, read, self.current_scope, .{ .read = true });
            return read;
        }
    };
    return es_helpers.makeCapturedTempRef(self, scoped, span, .{ .read = true });
}

pub const MovedFieldComputedKey = struct {
    capture: es_helpers.TempCapture,
    read: NodeIndex,
};

pub fn captureMovedFieldComputedKey(self: *Transformer, value: NodeIndex, span: Span) Error!MovedFieldComputedKey {
    const property_key = try es_helpers.makeToPropertyKey(self, value, span);
    const capture = try captureHoistedClassComputedKey(self, property_key, span);
    return .{ .capture = capture, .read = try makeClassComputedKeyRead(self, capture, span) };
}

fn trackPrivateHelperPrelude(
    self: *Transformer,
    source_idx: NodeIndex,
    pre_stmts: []const NodeIndex,
    static_descriptors: []const NodeIndex,
    static_block_iifes: []const NodeIndex,
    class_result: NodeIndex,
    method_mappings: []const PrivateMethodMapping,
    field_mappings: []const Transformer.PrivateFieldMapping,
) Error!void {
    if (!self.semantic_edit_enabled or (method_mappings.len == 0 and field_mappings.len == 0)) return;
    var statements: std.ArrayList(NodeIndex) = .empty;
    defer statements.deinit(self.allocator);
    try statements.appendSlice(self.allocator, pre_stmts);
    try statements.appendSlice(self.allocator, static_descriptors);
    try statements.append(self.allocator, class_result);
    try statements.appendSlice(self.allocator, static_block_iifes);
    try trackPrivateHelperStatements(self, source_idx, statements.items, self.ast.getNode(class_result).span, method_mappings, field_mappings);
}

fn trackPrivateHelperStatements(
    self: *Transformer,
    source_idx: NodeIndex,
    statements: []const NodeIndex,
    span: Span,
    method_mappings: []const PrivateMethodMapping,
    field_mappings: []const Transformer.PrivateFieldMapping,
) Error!void {
    if (!self.semantic_edit_enabled or (method_mappings.len == 0 and field_mappings.len == 0)) return;
    const class_scope = self.outputOwnedScope(source_idx) orelse
        return giveUp(self, "private helper class has no source scope", .{});
    const root_scope = self.outputScopeParent(class_scope);
    const root = try self.ast.addNode(.{
        .tag = .block_statement,
        .span = span,
        .data = .{ .list = try self.ast.addNodeList(statements) },
    });
    try class_private_fields.PrivateFields(Transformer).trackPrivateMethodSymbols(self, root, method_mappings, field_mappings, root_scope);
}

/// 원래 static block 이 있거나 private 이름을 그대로 두는 클래스인가. 그런 클래스의 static
/// field 초기값은 클래스 밖으로 빼지 않고 static block 에 둔다. 밖에서는 `#x` 를 못 읽는다.
fn staticFieldsNeedClassBody(self: *Transformer, body_idx: NodeIndex) bool {
    const body = self.ast.getNode(body_idx);
    for (self.ast.extra_data.items[body.data.list.start .. body.data.list.start + body.data.list.len]) |raw| {
        const member = self.ast.getNode(@fromBackingInt(@intCast(raw)));
        const key = switch (member.tag) {
            .static_block => return true,
            .method_definition => self.readNodeIdx(member.data.extra, ast_mod.MethodExtra.key),
            .property_definition, .accessor_property => self.readNodeIdx(member.data.extra, ast_mod.PropertyExtra.key),
            else => continue,
        };
        if (!key.isNone() and self.ast.getNode(key).tag == .private_identifier) return true;
    }
    return false;
}

const StaticParts = struct {
    descriptors: []const NodeIndex,
    descriptor_orders: []const es2022.StaticDescriptorOrder,
    fields: []const FieldAssignment,
    block_field_counts: []const u32,
    blocks: []const NodeIndex,
};

/// 클래스 뒤에 올 문장들: private static descriptor(V_ASSIGN fix — class 뒤라
/// receiver=D 의 TDZ 회피), static field, static block. 셋은 **소스 순서**대로
/// 평가돼야 한다 (#4629, #5696) — `static a = …; static { … } static #b = …` 에서
/// 순서가 밀리면 block 이 보는 값이 달라진다.
fn appendStaticStatements(
    self: *Transformer,
    out: *std.ArrayListUnmanaged(NodeIndex),
    class_name: NodeIndex,
    field_ref_scope: ScopeId,
    parts: StaticParts,
) Error!void {
    const capture_position = out.items.len;
    var static_elements: std.ArrayList(es2022.StaticElement) = .empty;
    defer static_elements.deinit(self.allocator);
    try es2022.orderStaticElements(
        self.allocator,
        &static_elements,
        parts.descriptor_orders,
        parts.fields.len,
        parts.block_field_counts,
        parts.blocks.len,
    );
    for (static_elements.items) |element| try out.append(self.allocator, switch (element) {
        .descriptor => |i| parts.descriptors[i],
        .field => |i| try self.buildStaticFieldAssignment(class_name, parts.fields[i], field_ref_scope),
        .block => |i| parts.blocks[i],
    });
    if (try @import("../static_class_capture.zig").takeDeclaration(self, self.current_class_name_node, self.ast.getNode(class_name).span)) |capture|
        try out.insert(self.allocator, capture_position, capture);
}

/// `(_a = key(), class {…})`. JavaScript names a class after what it is assigned to only when it
/// stands there directly, so a class without a name gets the inferred one here.
fn classBehindKeys(self: *Transformer, source_idx: NodeIndex, span: Span, keys: *std.ArrayListUnmanaged(NodeIndex), class: NodeIndex) Error!NodeIndex {
    const names = @import("../parameter_environment.zig");
    const output = self.ast.getNode(class);
    var value = class;
    if (output.tag == .class_expression and self.readNodeIdx(output.data.extra, ast_mod.ClassExtra.name).isNone()) {
        if (names.takeAnonymousClassName(self, source_idx)) |name| {
            if (name.end > name.start and !try names.definesStaticName(self, source_idx)) value = try names.nameValue(self, class, name, span);
        }
    }
    try keys.append(self.allocator, value);
    const seq = try self.ast.addListNode(.sequence_expression, span, try self.ast.addNodeList(keys.items));
    return self.ast.addNode(.{ .tag = .parenthesized_expression, .span = span, .data = .{ .unary = .{ .operand = seq, .flags = 0 } } });
}

/// useDefineForClassFields=false / experimentalDecorators 처리.
/// 멤버를 개별 분류하여 instance field를 constructor로 이동하고,
/// experimental decorator를 __decorateClass 호출로 변환한다.
pub fn visitClassWithAssignSemantics(self: *Transformer, source_idx: NodeIndex, node: Node) Error!NodeIndex {
    // computed field 키의 선평가 대입(`_a = f()`)을 모은다. 클래스 **선언**은 앞 문장으로
    // 끼우면 되지만, 클래스 **식**은 값 자리라 문장을 끼울 수 없다 — pending_nodes 로
    // 넣으면 감싼 목록(예: `const` 선언자 목록)에 끼어들어 `const var _a;,_a = f();,C = …`
    // 같은 깨진 코드가 나온다. 그래서 식은 `(_a = f(), class {…})` 쉼표 식으로 낸다. (#4723)
    var key_assigns: std.ArrayListUnmanaged(NodeIndex) = .empty;
    defer key_assigns.deinit(self.allocator);
    const result = try visitClassWithAssignSemanticsInner(self, source_idx, node, &key_assigns);
    if (key_assigns.items.len == 0 or result.isNone()) return result;
    return classBehindKeys(self, source_idx, node.span, &key_assigns, result);
}

fn visitClassWithAssignSemanticsInner(self: *Transformer, source_idx: NodeIndex, node: Node, key_assigns: *std.ArrayListUnmanaged(NodeIndex)) Error!NodeIndex {
    // `export default class {}` is an anonymous declaration: lowering that
    // needs a class name treats it as a class expression (IIFE wrapper).
    const as_expression = node.tag == .class_expression or
        (node.tag == .class_declaration and self.ast.readExtraNode(node.data.extra, ast_mod.ClassExtra.name).isNone());
    // Legacy decorators turn a class declaration into surrounding statements
    // (`let C = class C {}; C = __decorateClass(...)`). That output has no
    // class-expression IIFE, even though anonymous default declarations use
    // the expression lowering paths below to synthesize their class name.
    const legacy_decorator_statement_class = self.options.experimental_decorators and
        node.tag == .class_declaration and classHasLegacyDecorators(self, node);
    const legacy_decorator_class_expression = legacy_decorator_statement_class and
        source_idx == self.default_export_operand and
        self.ast.readExtraNode(node.data.extra, ast_mod.ClassExtra.name).isNone();
    const e = node.data.extra;
    const super_idx = self.readNodeIdx(e, ast_mod.ClassExtra.super);
    const has_super = !super_idx.isNone();
    const raw_name_idx = self.readNodeIdx(e, ast_mod.ClassExtra.name);
    var new_name = try self.visitNode(raw_name_idx);
    const raw_body = self.readNodeIdx(e, ast_mod.ClassExtra.body);
    const scoped_keys = try keysNeedClassScope(self, source_idx, raw_body, as_expression);
    const new_super = if (heritageMovesWithKeys(self, source_idx, super_idx) and
        (scoped_keys or classBodyHasFieldAndComputedKey(self, raw_body)))
        try hoistHeritageBeforeKeys(self, source_idx, node.tag, super_idx, key_assigns)
    else
        try self.visitNode(super_idx);
    var prepared_wrapper_scope: ScopeId = .none;
    // 뒤에서 임시 이름으로 바꾸면 span 이 달라져 makeCurrentClassRef 가 심볼을 붙이지 않는다.
    try self.enterClassName(.{ .node = new_name, .self_symbol = self.class_self_symbol_map.get(@backingInt(source_idx)) });
    defer self.leaveClassName();

    // #4 fix(super_class): fast path(class_visit.zig)와 동일하게 private method body 내 super.x 가
    // 올바른 super class span 으로 lowering 되도록 current_super_class 를 set. assign-semantics
    // 경로가 이 set 을 누락하면 lowerPrivateMembers 의 standalone fn body visit / classifyClassMember
    // 의 method body visit 에서 super-prop lowering 이 null/stale 참조로 깨진다.
    const saved_super_class = self.current_super_class;
    const saved_super_class_old_idx = self.current_super_class_old_idx;
    // #3680-F5/F6: inner class 가 extends 없으면 null 로 명시적 reset (outer 누수 차단).
    // F6: super_class 와 동시에 old_idx 도 set — fast path 에서도 super lowering 활성화돼 symbol propagation 필요.
    if (has_super) {
        self.current_super_class = self.ast.getNode(super_idx).span;
        self.current_super_class_old_idx = super_idx;
    } else {
        self.current_super_class = null;
        self.current_super_class_old_idx = .none;
    }
    defer self.current_super_class = saved_super_class;
    defer self.current_super_class_old_idx = saved_super_class_old_idx;
    // 클래스 안의 `super` 는 이 클래스 기준 — 바깥 객체 메서드의 home 을 끊는다 (#4729).
    const saved_super_home = self.current_super_home_object;
    self.current_super_home_object = null;
    defer self.current_super_home_object = saved_super_home;
    // V4 fix: es2015_class.zig (IIFE path) parity — outer is_static/static_receiver 누수 차단.
    const saved_super_is_static = self.current_super_is_static;
    const saved_super_static_receiver = self.current_super_static_receiver;
    self.current_super_is_static = false;
    self.current_super_static_receiver = null;
    defer self.current_super_is_static = saved_super_is_static;
    defer self.current_super_static_receiver = saved_super_static_receiver;
    const saved_method_is_static = self.current_method_is_static;
    self.current_method_is_static = false;
    defer self.current_method_is_static = saved_method_is_static;
    // #3680: inner class body 안의 super 는 lexical 로 valid — outer standalone fn flag reset.
    const saved_super_in_extracted_fn = self.current_super_in_extracted_fn;
    self.current_super_in_extracted_fn = false;
    defer self.current_super_in_extracted_fn = saved_super_in_extracted_fn;

    // #3/#4 fix(이중-visit 회피): lowerPrivateMembers 를 skip_visit_and_keep_private=true 로 호출하면
    // current_private_* 를 호출자가 set/복원해야 한다(lowerPrivateMembers 내부 defer 가 건너뛴다).
    // 그래야 classifyClassMember 의 단일 visit 이 current_private set 상태로 this.# rewrite +
    // decorator 수집을 둘 다 수행한다(이중-visit + decorator strip 회피).
    const enclosing_private_depth = self.enclosing_private_scopes.items.len;
    defer while (self.enclosing_private_scopes.items.len > enclosing_private_depth) self.leavePrivateScope();

    // #3/#4: assign-semantics(experimental_decorators / useDefineForClassFields:false) 경로도
    // private member 를 다운레벨해야 한다 — 안 하면 es2021 타깃에서 raw `#` 가 남아 실행 불가.
    // fast path(class_visit.zig)와 동일하게 lowerPrivateMembers 로 new_body(private 제거 +
    // this.# rewrite + ctor init prepend)를 만들고, weakset 선언(priv_pre_stmts)은 emitPrivatePrelude
    // 가 class 정의 앞에 emit 한다. (lowerPrivateMembers 가 current_private 를 set 후 new_body 를
    // 통째 visit 하므로 this.# 가 그 안에서 rewrite 된다.)
    var body_idx = self.readNodeIdx(e, ast_mod.ClassExtra.body);
    const legacy_default_class_inferred_name: ?Span = if (legacy_decorator_class_expression) blk: {
        const parameter_environment = @import("../parameter_environment.zig");
        const inferred = parameter_environment.takeAnonymousClassName(self, source_idx);
        const name = if (inferred) |span|
            (if (span.end > span.start) span else try self.ast.addString("default"))
        else
            try self.ast.addString("default");
        break :blk if (try parameter_environment.definesStaticNameBeforeFields(self, source_idx)) null else name;
    } else null;
    // The generated outer binding used for an anonymous default export is an
    // implementation detail. Restore the source-level name before any static
    // element runs, so both static initializers and decorators observe
    // `default`, even when the target can otherwise keep the class native.
    if (legacy_default_class_inferred_name) |name| {
        if (!self.options.unsupported.class_static_block) {
            const parameter_environment = @import("../parameter_environment.zig");
            const class_scope = if (self.semantic_edit_enabled)
                self.outputOwnedScope(source_idx) orelse return giveUp(self, "anonymous decorated default class has no class scope", .{})
            else
                self.current_scope;
            const block_body = try self.ast.addNode(.{
                .tag = .block_statement,
                .span = node.span,
                .data = .{ .list = try self.ast.addNodeList(&.{}) },
            });
            const name_block = try @import("../generated_static_block.zig").create(self, class_scope, block_body, node.span);
            const block_scope = name_block.scope;
            const this_ref = try es_helpers.makeThisExpr(self, node.span);
            const name_statement = try parameter_environment.classNameStatement(self, this_ref, name, block_scope, node.span);
            self.ast.nodes.items[@backingInt(block_body)].data.list = try self.ast.addNodeList(&.{name_statement});

            const old_members = self.ast.getNode(body_idx).data.list;
            var members: std.ArrayList(NodeIndex) = .empty;
            defer members.deinit(self.allocator);
            try members.append(self.allocator, name_block.node);
            for (self.ast.extra_data.items[old_members.start .. old_members.start + old_members.len]) |raw|
                try members.append(self.allocator, @fromBackingInt(@intCast(raw)));
            self.ast.nodes.items[@backingInt(body_idx)].data.list = try self.ast.addNodeList(members.items);
        }
    }
    if (!self.options.unsupported.class_static_block) if (@import("../decorated_class_alias.zig").find(self, source_idx)) |known| {
        const class_scope = self.outputOwnedScope(source_idx) orelse return giveUp(self, "decorated class has no class scope", .{});
        const block_body = try self.ast.addNode(.{ .tag = .block_statement, .span = node.span, .data = .{ .list = try self.ast.addNodeList(&.{}) } });
        const block = try @import("../generated_static_block.zig").create(self, class_scope, block_body, node.span);
        const assignment = try @import("../decorated_class_alias.zig").assign(self, known, try es_helpers.makeThisExpr(self, node.span), block.scope);
        self.ast.nodes.items[@backingInt(block_body)].data.list = try self.ast.addNodeList(&.{try es_helpers.makeExprStmt(self, assignment, node.span)});
        var members: std.ArrayList(NodeIndex) = .empty;
        defer members.deinit(self.allocator);
        try members.append(self.allocator, block.node);
        var source_members = self.ast.iterateExtraList(self.ast.getNode(body_idx).data.list);
        while (source_members.next()) |member| try members.append(self.allocator, member);
        self.ast.nodes.items[@backingInt(body_idx)].data.list = try self.ast.addNodeList(members.items);
    };
    const private_plan = self.options.unsupported.privateLoweringPlan();
    const lower_pm = private_plan.methods;
    const lower_pf = private_plan.fields;
    var priv_pre_stmts: std.ArrayList(NodeIndex) = .empty;
    defer priv_pre_stmts.deinit(self.allocator);
    // V_ASSIGN fix: assign-semantics path 도 static descriptor 를 별도 array 로 받아
    // class declaration 뒤에 emit — receiver=D 의 TDZ 회피.
    var assign_static_descriptors: std.ArrayList(NodeIndex) = .empty;
    defer assign_static_descriptors.deinit(self.allocator);
    var static_descriptor_orders: std.ArrayList(es2022.StaticDescriptorOrder) = .empty;
    defer static_descriptor_orders.deinit(self.allocator);
    var pm_mappings: std.ArrayList(PrivateMethodMapping) = .empty;
    defer {
        for (pm_mappings.items) |pm| {
            self.allocator.free(pm.weakset_name);
            self.allocator.free(pm.func_name);
        }
        pm_mappings.deinit(self.allocator);
    }
    var pf_mappings: std.ArrayList(Transformer.PrivateFieldMapping) = .empty;
    defer {
        for (pf_mappings.items) |pf| {
            self.allocator.free(pf.var_name);
        }
        pf_mappings.deinit(self.allocator);
    }
    // 필드를 낮추면 멤버들이 생성자·IIFE 등 **다른 자리**로 흩어진다. 그 경우 모든 멤버의
    // computed 키를 소스 순서대로 **클래스 앞에서 한 번** 평가해 temp 로 바꿔 둔다 (#4723).
    //  - 필드 키가 생성자로 들어가면 인스턴스마다 재평가된다(스펙: 정의 시점 1회).
    //  - 메서드/접근자 키가 IIFE 안에 남으면 키의 `yield`/`await` 가 새 함수 안으로 들어가
    //    파싱조차 안 되고, 필드 키만 빼면 키 평가 순서가 뒤바뀐다.
    // private 멤버 lowering 보다 먼저 한다 — 그 경로가 인스턴스 필드 키를 따로 빼면
    // static 키보다 늦게 평가된다 (#5669).
    var deferred: PrivateKeys = .{ .source = source_idx };
    defer deferred.items.deinit(self.allocator);
    var pre_hoisted_keys = false;
    if (scoped_keys or classBodyHasFieldAndComputedKey(self, body_idx)) {
        body_idx = try hoistAllComputedKeys(self, source_idx, node.tag, body_idx, key_assigns, if (scoped_keys) &deferred else null);
        pre_hoisted_keys = true;
    }
    if (lower_pm or lower_pf) {
        // class_expression + static private → 이름 부여(static init 참조 / IIFE).
        if (as_expression and new_name.isNone() and
            classBodyHasStaticPrivateMember(self, body_idx, lower_pm, lower_pf))
        {
            const tmp_span = try es_helpers.makeTempVarSpan(self);
            new_name = try es_helpers.makeSyntheticBinding(self, tmp_span);
            es_helpers.consumeTempVarSpan(self, tmp_span);
            if (self.semantic_edit_enabled) {
                const class_name_scope = if (legacy_decorator_statement_class) blk: {
                    const class_scope = self.outputOwnedScope(source_idx) orelse
                        return giveUp(self, "anonymous decorated class has no source scope", .{});
                    break :blk if (legacy_decorator_class_expression)
                        class_scope
                    else
                        self.outputScopeParent(class_scope);
                } else blk: {
                    prepared_wrapper_scope = try class_visit_mod.prepareClassExprWrapperScope(self, source_idx, new_name);
                    break :blk prepared_wrapper_scope;
                };
                const id = try self.declareSyntheticInScope(new_name, node.span, .class_decl, class_name_scope) orelse
                    return giveUp(self, "anonymous static-private class name has no direct SymbolId", .{});
                es_helpers.markStandaloneLateSyntheticTemp(self, id, class_name_scope);
                self.current_class_name_node = new_name;
                self.current_class_self_symbol_id = @backingInt(id);
                try self.class_self_symbol_map.put(self.allocator, @backingInt(source_idx), @backingInt(id));
                if (!legacy_decorator_statement_class) {
                    (Transformer.WrapperClassSelf{
                        .source_class = source_idx,
                        .declaration = .none,
                        .binding = new_name,
                        .symbol = @backingInt(id),
                        .wrapper_scope = prepared_wrapper_scope,
                        .wrapper = .none,
                    }).insert(self.allocator, &self.wrapper_class_self_bindings) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.DuplicateSourceClass => return giveUp(self, "fresh class wrapper self source recorded twice", .{}),
                    };
                }
            }
        }
        var new_body_pl: NodeIndex = .none;
        var ctor_stmts_pl: std.ArrayList(NodeIndex) = .empty;
        defer ctor_stmts_pl.deinit(self.allocator);
        const class_name_text: ?[]const u8 = if (self.getClassNameSpan(new_name)) |s|
            self.ast.getText(s)
        else
            null;
        if (self.semantic_edit_enabled and as_expression and !legacy_decorator_statement_class and
            prepared_wrapper_scope.isNone() and (scoped_keys or classBodyHasLowerableMember(self, body_idx, lower_pm, lower_pf, false)))
        {
            prepared_wrapper_scope = try class_visit_mod.prepareClassExprWrapperScope(self, source_idx, new_name);
        }
        const private_helper_scope = if (!self.semantic_edit_enabled)
            @as(ScopeId, .none)
        else if (as_expression and !legacy_decorator_statement_class)
            prepared_wrapper_scope
        else blk: {
            const class_scope = self.outputOwnedScope(source_idx) orelse
                return giveUp(self, "private helper class has no source scope", .{});
            break :blk self.outputScopeParent(class_scope);
        };
        const had_any = try es2022.ES2022(Transformer).lowerPrivateMembers(
            self,
            body_idx,
            &new_body_pl,
            &priv_pre_stmts,
            &ctor_stmts_pl,
            &pm_mappings,
            &pf_mappings,
            lower_pm,
            lower_pf,
            has_super,
            class_name_text,
            new_name,
            true, // skip_visit_and_keep_private — public member 는 classifyClassMember 가 단일 visit.
            private_helper_scope,
            // V_ASSIGN fix: descriptor 를 별도 array 로 받아 class 뒤에 emit (TDZ 회피).
            &assign_static_descriptors,
            &static_descriptor_orders,
            pre_hoisted_keys,
        );
        if (had_any) body_idx = new_body_pl;
        try deferred.emit(self, &priv_pre_stmts, private_helper_scope, false);
    }

    // 원본(또는 private 다운레벨된) class_body를 직접 순회
    const body_node = self.ast.getNode(body_idx);
    const body_members_start = body_node.data.list.start;
    const body_members_len = body_node.data.list.len;

    // 멤버 분류: class_members(새 body), field_assignments(constructor 이동 대상),
    // member_decorators(experimental decorator 대상)를 동시에 수집한다.
    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);

    var class_members: std.ArrayList(NodeIndex) = .empty;
    defer class_members.deinit(self.allocator);

    var field_assignments: std.ArrayList(FieldAssignment) = .empty;
    defer field_assignments.deinit(self.allocator);

    var member_decorators: std.ArrayList(MemberDecoratorInfo) = .empty;
    defer {
        for (member_decorators.items) |md| {
            self.allocator.free(md.decorators);
        }
        member_decorators.deinit(self.allocator);
    }

    var existing_constructor: ?NodeIndex = null;
    var existing_constructor_pos: ?usize = null;

    // ES2022 다운레벨링: static block → IIFE (target < es2022)
    var static_block_iifes: std.ArrayList(NodeIndex) = .empty;
    defer static_block_iifes.deinit(self.allocator);

    var static_block_field_counts: std.ArrayList(u32) = .empty;
    defer static_block_field_counts.deinit(self.allocator);
    var static_field_assignments: std.ArrayList(FieldAssignment) = .empty;
    defer static_field_assignments.deinit(self.allocator);

    var ctor_param_decos: std.ArrayList(NodeIndex) = .empty;
    defer ctor_param_decos.deinit(self.allocator);

    // emitDecoratorMetadata: constructor 파라미터 위치 (원본 AST에서 수집)
    var ctor_params: ast_mod.NodeList = .{ .start = 0, .len = 0 };

    // static field 를 class 밖으로 옮겨야 하는 조건은 instance field 와 같다 —
    // 옵션이 assign 의미론이거나, 타겟이 class field 를 모르거나 (#4629).
    // They also move when the class's alias can only be set after the class.
    const alias = @import("../decorated_class_alias.zig").find(self, source_idx);
    const lowers_static_fields = !self.options.use_define_for_class_fields or self.options.unsupported.class_field or
        (alias != null and self.options.unsupported.class_static_block);
    const lowers_static_blocks = self.options.unsupported.class_static_block;
    const initializer_class_scope = if (self.semantic_edit_enabled)
        self.outputOwnedScope(source_idx) orelse return giveUp(self, "field initializer class has no exact scope", .{})
    else
        self.current_scope;
    const initializer_plan = try class_member_helpers.prepareFieldInitializerPlan(self, body_idx, initializer_class_scope);
    var ctx = ClassMemberContext{
        .source_class = source_idx,
        .keep_native_private_initializers = class_member_helpers.canKeepNativePrivateInitializers(self, body_idx),
        .field_initializer_plan = initializer_plan,
        .class_members = &class_members,
        .field_assignments = &field_assignments,
        .member_decorators = &member_decorators,
        .existing_constructor = &existing_constructor,
        .existing_constructor_pos = &existing_constructor_pos,
        .static_block_iifes = if (lowers_static_blocks) &static_block_iifes else null,
        .static_block_field_counts = if (lowers_static_blocks) &static_block_field_counts else null,
        .static_field_assignments = if (lowers_static_fields) &static_field_assignments else null,
        .static_fields_as_blocks = lowers_static_fields and !lowers_static_blocks and
            !self.options.use_define_for_class_fields and staticFieldsNeedClassBody(self, body_idx),
        .ctor_param_decos = &ctor_param_decos,
        .has_super = has_super,
        .ctor_params = &ctor_params,
    };

    // Static captures are declared while their initializer is visited. A
    // named class expression must already own its emitted wrapper scope.
    if (self.semantic_edit_enabled and as_expression and !legacy_decorator_statement_class and
        !new_name.isNone() and prepared_wrapper_scope.isNone() and
        classBodyNeedsNameForStatics(self, body_idx, ctx.static_field_assignments != null and !ctx.static_fields_as_blocks))
        prepared_wrapper_scope = try class_visit_mod.prepareClassExprWrapperScope(self, source_idx, new_name);

    // 익명 클래스 식인데 static field / static block 을 **클래스 밖 문장**으로 낮춰야 하면
    // 그 문장들이 클래스를 가리킬 이름이 필요하다. 이름 없이 진행하면 static field 할당이
    // `.none` 이름을 역참조해 **컴파일러가 죽는다**(#4723 — #4629 가 es2015~es2021 에서
    // field 를 낮추기 시작하며 드러남). 분류(static block 의 this 치환) **전에** 붙인다.
    if (as_expression and new_name.isNone() and
        classBodyNeedsNameForStatics(self, body_idx, ctx.static_field_assignments != null and !ctx.static_fields_as_blocks))
    {
        const tmp_span = try es_helpers.makeTempVarSpan(self);
        new_name = try es_helpers.makeSyntheticBinding(self, tmp_span);
        es_helpers.consumeTempVarSpan(self, tmp_span);
        if (self.semantic_edit_enabled) {
            const class_name_scope = if (legacy_decorator_statement_class) blk: {
                const class_scope = self.outputOwnedScope(source_idx) orelse
                    return giveUp(self, "anonymous decorated class has no source scope", .{});
                break :blk if (legacy_decorator_class_expression)
                    class_scope
                else
                    self.outputScopeParent(class_scope);
            } else blk: {
                // Private member lowering can already have reserved the wrapper.
                if (prepared_wrapper_scope.isNone())
                    prepared_wrapper_scope = try class_visit_mod.prepareClassExprWrapperScope(self, source_idx, new_name);
                break :blk prepared_wrapper_scope;
            };
            const id = try self.declareSyntheticInScope(new_name, node.span, .class_decl, class_name_scope) orelse
                return giveUp(self, "anonymous class wrapper name has no direct SymbolId", .{});
            es_helpers.markStandaloneLateSyntheticTemp(self, id, class_name_scope);
            self.current_class_name_node = new_name;
            self.current_class_self_symbol_id = @backingInt(id);
            try self.class_self_symbol_map.put(self.allocator, @backingInt(source_idx), @backingInt(id));
            if (!legacy_decorator_statement_class) {
                (Transformer.WrapperClassSelf{
                    .source_class = source_idx,
                    .declaration = .none,
                    .binding = new_name,
                    .symbol = @backingInt(id),
                    .wrapper_scope = prepared_wrapper_scope,
                    .wrapper = .none,
                }).insert(self.allocator, &self.wrapper_class_self_bindings) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.DuplicateSourceClass => return giveUp(self, "fresh class wrapper self source recorded twice", .{}),
                };
            }
        }
    }

    // static block·클래스 밖으로 옮기는 static field 의 this 치환을 위한 클래스 이름 (#4801).
    if (self.options.unsupported.class_static_block or ctx.static_field_assignments != null) {
        ctx.class_name_span = self.getClassNameSpan(new_name);
    }

    // classifyClassMember가 AST를 변형하므로 인덱스 루프 사용
    {
        var i_bm: u32 = 0;
        while (i_bm < body_members_len) : (i_bm += 1) {
            const raw_idx = self.ast.extra_data.items[body_members_start + i_bm];
            try self.classifyClassMember(raw_idx, &ctx);
        }
    }

    // computed key 호이스트: class 전에 var _a; _a = foo; 삽입 (esbuild 호환)
    // computed key 는 **클래스 정의 시점에 한 번만** 평가돼야 한다 — 의미론(assign/define)과
    // 무관한 스펙 규칙이다. 예전엔 assign 의미론에서만 켰는데, #4629 가 define 의미론(기본값)
    // 으로 field 를 낮추기 시작하면서 키가 생성자 안으로 들어가 **인스턴스마다 재평가**됐다.
    // (위의 hoistAllComputedKeys 가 이미 했으면 건너뛴다 — 두 번 빼면 `_c = _a` 가 생긴다.)
    if (!pre_hoisted_keys) {
        for (field_assignments.items) |*field| {
            if (field.is_computed) {
                const key_node = self.ast.getNode(field.key);
                const actual_key = if (key_node.tag == .computed_property_key)
                    key_node.data.unary.operand
                else
                    field.key;

                // computed key 의 write와 class 내부 read는 같은 producer handle을 공유한다.
                const moved_key = try captureMovedFieldComputedKey(self, actual_key, field.span);
                const assign = moved_key.capture.paren_assign;
                if (as_expression) {
                    try key_assigns.append(self.allocator, assign);
                } else {
                    try self.pending_nodes.append(self.allocator, try es_helpers.makeExprStmt(self, assign, field.span));
                }

                // field의 key를 임시 변수로 교체
                const new_computed = try self.ast.addNode(.{
                    .tag = .computed_property_key,
                    .span = field.span,
                    .data = .{ .unary = .{ .operand = moved_key.read, .flags = 0 } },
                });
                field.key = new_computed;
            }
        }
    }

    // instance field를 constructor에 삽입 (useDefineForClassFields=false)
    if (field_assignments.items.len > 0) {
        try self.applyFieldAssignments(
            &class_members,
            field_assignments.items,
            existing_constructor,
            existing_constructor_pos,
            has_super,
            if (self.semantic_edit_enabled)
                self.outputOwnedScope(source_idx) orelse return giveUp(self, "class field lowering has no source scope", .{})
            else
                self.current_scope,
            ctx.field_initializer_plan,
        );
    }

    // A static block kept in the body runs during class definition, before
    // the name restored after a generated declaration (#5519).
    if (raw_name_idx.isNone() and !new_name.isNone())
        try @import("../parameter_environment.zig").nameInFirstStaticBlock(self, source_idx, class_members.items);

    // class body 노드 생성
    const body_list = try self.ast.addNodeList(class_members.items);
    const new_body = try self.ast.addNode(.{
        .tag = .class_body,
        .span = body_node.span,
        .data = .{ .list = body_list },
    });

    const old_deco_len = self.readU32(e, ast_mod.ClassExtra.deco_len);
    const has_any_decorator = old_deco_len > 0 or
        member_decorators.items.len > 0 or
        ctor_param_decos.items.len > 0;

    // #1596: fast path (#1587) 와 동일 최적화를 non-fast-path 에도 적용.
    // class name 이 runtime 에 참조되는 경우 — static field (`Foo.x=...`),
    // static block 다운레벨 (`this` 치환), decorator 중 하나라도 있으면 보존.
    if (!scoped_keys and shouldDropClassExprName(self, source_idx, node.tag, raw_name_idx)) {
        const has_static_extras = static_field_assignments.items.len > 0 or
            static_block_iifes.items.len > 0;
        if (!has_any_decorator and !has_static_extras) {
            new_name = NodeIndex.none;
        }
    }

    // TypeScript's legacy-decorator lowering applies to class declarations.
    // A decorated class expression remains an expression; its member decorators
    // are stripped with the type/decorator syntax instead of queuing statements
    // into its parent expression list.
    if (self.options.experimental_decorators and node.tag == .class_declaration) {
        const old_deco_start = self.readU32(e, ast_mod.ClassExtra.deco_start);

        if (has_any_decorator) {
            const static_field_ref_scope = if (self.semantic_edit_enabled) blk: {
                const class_scope = self.outputOwnedScope(source_idx) orelse
                    return giveUp(self, "static class field has no source class scope", .{});
                break :blk self.outputScopeParent(class_scope);
            } else self.current_scope;
            const is_anonymous_default_export = source_idx == self.default_export_operand and raw_name_idx.isNone();
            const generated_export_scope = if (self.semantic_edit_enabled and is_anonymous_default_export)
                self.programScope()
            else
                static_field_ref_scope;
            var anonymous_default_export_binding: NodeIndex = .none;
            if (is_anonymous_default_export) {
                // Member-only decorators also need a real outer export slot.
                // Keep an anonymous class's inner name absent unless another
                // lowering already owns an explicit generated class-self slot.
                const name_span = if (!new_name.isNone())
                    self.ast.getNode(new_name).data.string_ref
                else blk: {
                    const output_name = try es_helpers.resolveScopedSyntheticOutputName(self, "_Class", generated_export_scope);
                    break :blk try self.ast.addString(output_name.name);
                };
                const binding = try es_helpers.makeExactSyntheticBindingFromSpan(self, name_span);
                if (self.semantic_edit_enabled) {
                    const symbol_id = try self.declareSyntheticInScope(
                        binding,
                        node.span,
                        .variable_let,
                        generated_export_scope,
                    ) orelse return giveUp(self, "anonymous default decorator wrapper has no direct SymbolId", .{});
                    if (es_helpers.canUseLateStandaloneOutputName(self, generated_export_scope))
                        es_helpers.markStandaloneLateSyntheticSymbol(self, symbol_id, .anonymous_class_export_binding);
                }
                try self.lowered_anonymous_class_export_bindings.put(
                    self.allocator,
                    @backingInt(source_idx),
                    @backingInt(binding),
                );
                anonymous_default_export_binding = binding;
            }
            var post: std.ArrayListUnmanaged(NodeIndex) = .empty;
            defer post.deinit(self.allocator);
            {
                const saved_static_reference_class_name = self.current_class_name_node;
                const saved_static_reference_class_symbol = self.current_class_self_symbol_id;
                defer self.current_class_name_node = saved_static_reference_class_name;
                defer self.current_class_self_symbol_id = saved_static_reference_class_symbol;
                if (!anonymous_default_export_binding.isNone()) {
                    _ = @import("../static_class_capture.zig").handoffAnonymousExportValue(
                        self,
                        source_idx,
                        saved_static_reference_class_name,
                        anonymous_default_export_binding,
                        generated_export_scope,
                    ) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return giveUp(self, "anonymous default class lost its exact static capture value handoff", .{}),
                    };
                    self.current_class_name_node = anonymous_default_export_binding;
                    self.current_class_self_symbol_id = self.getSymbolIdAt(anonymous_default_export_binding) orelse
                        return giveUp(self, "anonymous default decorator wrapper has no exact class reference SymbolId", .{});
                    if (self.options.unsupported.class_static_block) {
                        if (legacy_default_class_inferred_name) |name| {
                            const value = try self.makeUserRefNamedAtScope(
                                self.ast.getText(self.ast.getNode(anonymous_default_export_binding).data.string_ref),
                                anonymous_default_export_binding,
                                generated_export_scope,
                            );
                            try post.append(self.allocator, try @import("../parameter_environment.zig").classNameStatement(
                                self,
                                value,
                                name,
                                generated_export_scope,
                                node.span,
                            ));
                        }
                    }
                }
                if (alias) |known| if (self.options.unsupported.class_static_block) {
                    const value = try self.makeUserRefNamedAtScope(self.ast.getText(self.ast.getNode(new_name).data.string_ref), new_name, generated_export_scope);
                    const assignment = try @import("../decorated_class_alias.zig").assign(self, known, value, generated_export_scope);
                    try post.append(self.allocator, try es_helpers.makeExprStmt(self, assignment, node.span));
                };
                try appendStaticStatements(
                    self,
                    &post,
                    if (!anonymous_default_export_binding.isNone()) anonymous_default_export_binding else new_name,
                    generated_export_scope,
                    .{
                        .descriptors = assign_static_descriptors.items,
                        .descriptor_orders = static_descriptor_orders.items,
                        .fields = static_field_assignments.items,
                        .block_field_counts = static_block_field_counts.items,
                        .blocks = static_block_iifes.items,
                    },
                );
            }
            // #3/#4: private weakset 선언은 `let Foo = class {...}` 분해 앞에 와야 한다.
            const pending_start = self.pending_nodes.items.len;
            for (priv_pre_stmts.items) |stmt| try self.pending_nodes.append(self.allocator, stmt);
            class_member_helpers.orderMembersForDecoration(member_decorators.items);
            const result = try self.transformExperimentalDecorators(
                source_idx,
                node,
                new_name,
                self.readNodeIdx(e, 0),
                anonymous_default_export_binding,
                new_super,
                new_body,
                old_deco_start,
                old_deco_len,
                member_decorators.items,
                post.items,
                ctor_param_decos.items,
                ctor_params,
            );
            // The private helpers the class body and its static statements
            // reference resolve against everything just emitted (#5711).
            const scratch_top_t = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top_t);
            try self.scratch.appendSlice(self.allocator, self.pending_nodes.items[pending_start..]);
            if (!result.isNone()) try self.scratch.append(self.allocator, result);
            try trackPrivateHelperStatements(self, source_idx, self.scratch.items[scratch_top_t..], node.span, pm_mappings.items, pf_mappings.items);
            return result;
        }
    }

    // decorator 리스트 복사 (experimental이 아닌 경우)
    const new_decos = if (!self.options.experimental_decorators)
        try self.visitExtraList(.{ .start = self.readU32(e, ast_mod.ClassExtra.deco_start), .len = old_deco_len })
    else
        NodeList{ .start = 0, .len = 0 };

    const none = @backingInt(NodeIndex.none);

    // static field / static block이 있으면 class 뒤에 할당문 추가
    const has_static_fields = static_field_assignments.items.len > 0;
    const has_static_blocks = static_block_iifes.items.len > 0;

    if (has_static_fields or has_static_blocks) {
        if (as_expression and has_static_fields and prepared_wrapper_scope.isNone()) {
            prepared_wrapper_scope = try class_visit_mod.prepareClassExprWrapperScope(self, source_idx, new_name);
        }
        const static_field_ref_scope = if (!prepared_wrapper_scope.isNone()) prepared_wrapper_scope else if (self.semantic_edit_enabled) blk: {
            const class_scope = self.outputOwnedScope(source_idx) orelse
                return giveUp(self, "static class field has no source class scope", .{});
            break :blk self.outputScopeParent(class_scope);
        } else self.current_scope;
        const class_result = try self.addExtraNode(node.tag, node.span, &.{
            @backingInt(new_name), @backingInt(new_super), @backingInt(new_body),
            none,                  0,                      0,
            new_decos.start,       new_decos.len,
        });
        if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(source_idx, class_result);
        try @import("../native_private_field_certificate.zig").record(self, .class_copy, source_idx, class_result);
        var post: std.ArrayListUnmanaged(NodeIndex) = .empty;
        defer post.deinit(self.allocator);
        try appendStaticStatements(self, &post, new_name, static_field_ref_scope, .{
            .descriptors = assign_static_descriptors.items,
            .descriptor_orders = static_descriptor_orders.items,
            .fields = static_field_assignments.items,
            .block_field_counts = static_block_field_counts.items,
            .blocks = static_block_iifes.items,
        });

        // 클래스 **식**은 값 자리라 문장을 앞뒤에 끼울 수 없다 — IIFE 로 감싸 클래스를
        // 돌려준다. 예전엔 여기서도 pending 에 넣고 `.none` 을 돌려줘 식이 통째로 사라질
        // 경로였다(이름이 없어 그 전에 크래시했을 뿐). (#4723)
        if (as_expression) {
            return wrapClassExprInIIFE(self, source_idx, &.{}, priv_pre_stmts.items, class_result, post.items, new_name, prepared_wrapper_scope, pm_mappings.items, pf_mappings.items, node.span);
        }
        // Private reads in moved public static fields are live in `post`,
        // not in class_result. Finalize their exact descriptor identities from
        // the same complete pre/class/post tree that is about to be emitted.
        if (self.semantic_edit_enabled and (pm_mappings.items.len != 0 or pf_mappings.items.len != 0)) {
            var private_statements: std.ArrayList(NodeIndex) = .empty;
            defer private_statements.deinit(self.allocator);
            try private_statements.appendSlice(self.allocator, priv_pre_stmts.items);
            try private_statements.append(self.allocator, class_result);
            try private_statements.appendSlice(self.allocator, post.items);
            try trackPrivateHelperStatements(self, source_idx, private_statements.items, node.span, pm_mappings.items, pf_mappings.items);
        }
        // #3/#4: private weakset 선언은 class 정의/static 할당 앞에.
        for (priv_pre_stmts.items) |stmt| try self.pending_nodes.append(self.allocator, stmt);
        try self.pending_nodes.append(self.allocator, class_result);
        if (try @import("../static_class_capture.zig").takeDeclaration(self, self.current_class_name_node, node.span)) |capture|
            try self.pending_nodes.append(self.allocator, capture);
        for (post.items) |stmt| try self.pending_nodes.append(self.allocator, stmt);
        return .none;
    }

    // #3/#4: private member 다운레벨이 있었으면 weakset 선언(priv_pre_stmts)을 class 앞에 emit.
    // class_expression 은 statement 위치가 아니므로 IIFE 로 래핑(fast path 와 동일), class_declaration
    // 은 pending 에 prelude + class 를 순서대로 넣는다.
    // V_ASSIGN fix: descriptor 만 있고 priv_pre_stmts 가 비어도 emit 경로 활성화.
    if (priv_pre_stmts.items.len > 0 or assign_static_descriptors.items.len > 0) {
        const class_result = try self.addExtraNode(node.tag, node.span, &.{
            @backingInt(new_name), @backingInt(new_super), @backingInt(new_body),
            none,                  0,                      0,
            new_decos.start,       new_decos.len,
        });
        if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(source_idx, class_result);
        if (as_expression) {
            return wrapClassExprInIIFE(
                self,
                source_idx,
                &.{},
                priv_pre_stmts.items,
                class_result,
                assign_static_descriptors.items,
                new_name,
                prepared_wrapper_scope,
                pm_mappings.items,
                pf_mappings.items,
                node.span,
            );
        }
        try trackPrivateHelperPrelude(self, source_idx, priv_pre_stmts.items, assign_static_descriptors.items, static_block_iifes.items, class_result, pm_mappings.items, pf_mappings.items);
        for (priv_pre_stmts.items) |stmt| try self.pending_nodes.append(self.allocator, stmt);
        try self.pending_nodes.append(self.allocator, class_result);
        if (try @import("../static_class_capture.zig").takeDeclaration(self, self.current_class_name_node, node.span)) |capture|
            try self.pending_nodes.append(self.allocator, capture);
        // V_ASSIGN fix: descriptor 를 class 뒤에 emit.
        for (assign_static_descriptors.items) |desc| try self.pending_nodes.append(self.allocator, desc);
        return .none;
    }

    const class_result = try self.addExtraNode(node.tag, node.span, &.{
        @backingInt(new_name), @backingInt(new_super), @backingInt(new_body),
        none,                  0,                      0,
        new_decos.start,       new_decos.len,
    });
    if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(source_idx, class_result);
    return class_result;
}

// ================================================================
// Class member / field assignment helpers — transformer/class_member_helpers.zig로 위임
// ================================================================
const class_member_helpers = @import("class_member_helpers.zig");

pub const ClassMemberContext = class_member_helpers.ClassMemberContext;
pub const FieldAssignment = class_member_helpers.FieldAssignment;
pub const MemberDecoratorInfo = class_member_helpers.MemberDecoratorInfo;
pub const buildStaticFieldAssignment = class_member_helpers.buildStaticFieldAssignment;
pub const classifyClassMember = class_member_helpers.classifyClassMember;
pub const classifyPropertyDefinition = class_member_helpers.classifyPropertyDefinition;
pub const classifyMethodDefinition = class_member_helpers.classifyMethodDefinition;
pub const applyFieldAssignments = class_member_helpers.applyFieldAssignments;
pub const bindSuperSpreadArgs = class_member_helpers.bindSuperSpreadArgs;
pub const insertFieldAssignmentsIntoConstructor = class_member_helpers.insertFieldAssignmentsIntoConstructor;
pub const isSuperCallStatement = class_member_helpers.isSuperCallStatement;
pub const buildConstructorWithFieldAssignments = class_member_helpers.buildConstructorWithFieldAssignments;
pub const buildThisAssignment = class_member_helpers.buildThisAssignment;
pub const visitDecoratorExpression = class_member_helpers.visitDecoratorExpression;
pub const collectMemberDecorators = class_member_helpers.collectMemberDecorators;
pub const collectParamDecorators = class_member_helpers.collectParamDecorators;
pub const appendParamDecorators = class_member_helpers.appendParamDecorators;
pub const buildDecorateParamCall = class_member_helpers.buildDecorateParamCall;

// ================================================================
// Legacy experimental decorators — transformer/legacy_decorator_helpers.zig로 위임
// ================================================================
const legacy_decorator_helpers = @import("legacy_decorator_helpers.zig");

pub const transformExperimentalDecorators = legacy_decorator_helpers.transformExperimentalDecorators;
pub const buildDecorateClassMemberCall = legacy_decorator_helpers.buildDecorateClassMemberCall;
pub const buildDecorateClassCall = legacy_decorator_helpers.buildDecorateClassCall;

// ================================================================
// emitDecoratorMetadata — transformer/decorator_metadata.zig로 위임
// ================================================================
const decorator_metadata = @import("decorator_metadata.zig");

pub const serializeTypeAnnotation = decorator_metadata.serializeTypeAnnotation;
pub const extractTypeFromSource = decorator_metadata.extractTypeFromSource;
pub const buildMetadataCall = decorator_metadata.buildMetadataCall;
pub const buildParamTypesArray = decorator_metadata.buildParamTypesArray;
pub const appendMemberMetadata = decorator_metadata.appendMemberMetadata;
pub const appendClassMetadata = decorator_metadata.appendClassMetadata;

// ============================================================
// TC39 Stage 3 Decorator Transform (TypeScript 5.0+ 호환)
// ============================================================
//
// TypeScript/Babel/SWC 공통 출력: __esDecorate + __runInitializers + IIFE 래핑.
// experimental_decorators=false일 때, class/member에 decorator가 있으면 이 경로를 탄다.

/// Stage 3 decorator가 있는 멤버(method/property/accessor)가 하나라도 있는지 확인.
/// class_body를 순회하여 decorator가 달린 멤버 존재 여부만 빠르게 판단한다.
pub fn hasAnyMemberDecorators(self: *Transformer, class_extra: u32) bool {
    const body_idx = self.readNodeIdx(class_extra, 2);
    if (body_idx.isNone()) return false;
    const body_node = self.ast.getNode(body_idx);
    const start = body_node.data.list.start;
    const len = body_node.data.list.len;

    var i: u32 = 0;
    while (i < len) : (i += 1) {
        const member_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[start + i]));
        if (member_idx.isNone()) continue;
        const member = self.ast.getNode(member_idx);
        const me = member.data.extra;

        if (member.tag == .property_definition or member.tag == .accessor_property) {
            const deco_len = self.readU32(me, ast_mod.PropertyExtra.deco_len);
            if (deco_len > 0) return true;
        } else if (member.tag == .method_definition) {
            const deco_len = self.readU32(me, ast_mod.MethodExtra.deco_len);
            if (deco_len > 0) return true;
        }
    }
    return false;
}

/// Stage 3 decorator 생성 헬퍼 위임.
const stage3_helpers = @import("stage3_decorator_helpers.zig");

pub const Stage3MemberInfo = stage3_helpers.Stage3MemberInfo;
pub const FieldInitNames = stage3_helpers.FieldInitNames;
pub const memberKeyToStringLiteral = stage3_helpers.memberKeyToStringLiteral;
pub const wrapInStringLiteral = stage3_helpers.wrapInStringLiteral;
pub const collectStage3Decorators = stage3_helpers.collectStage3Decorators;
pub const buildEsDecorateCall = stage3_helpers.buildEsDecorateCall;
pub const buildClassEsDecorateCall = stage3_helpers.buildClassEsDecorateCall;
pub const buildContextObject = stage3_helpers.buildContextObject;
pub const buildAccessObject = stage3_helpers.buildAccessObject;
pub const buildMetadataDecl = stage3_helpers.buildMetadataDecl;
pub const buildClassReassign = stage3_helpers.buildClassReassign;
pub const buildRunInitializersCall = stage3_helpers.buildRunInitializersCall;
pub const buildRunInitializersCall2 = stage3_helpers.buildRunInitializersCall2;
pub const buildStage3LetDeclarations = stage3_helpers.buildStage3LetDeclarations;
pub const makeObjProp = stage3_helpers.makeObjProp;
pub const makeLet = stage3_helpers.makeLet;
pub const buildFieldInitNames = stage3_helpers.buildFieldInitNames;
pub const buildMetadataDefineProperty = stage3_helpers.buildMetadataDefineProperty;
pub const buildGetterMethod = stage3_helpers.buildGetterMethod;
pub const buildSetterMethod = stage3_helpers.buildSetterMethod;
pub const buildSetterMethodWithHandles = stage3_helpers.buildSetterMethodWithHandles;
pub const extractCleanVarName = stage3_helpers.extractCleanVarName;
pub const appendEsDecorateStmt = stage3_helpers.appendEsDecorateStmt;

const stage3_transform = @import("stage3_decorator_transform.zig");
pub const transformStage3Decorators = stage3_transform.transformStage3Decorators;

/// Whether this anonymous class declaration will be lowered to surrounding
/// statements by the legacy decorator transform. Such output has no generated
/// class-expression IIFE, so its class body must stay under the source parent.
fn classHasLegacyDecorators(self: *Transformer, node: Node) bool {
    const class_extra = node.data.extra;
    if (self.readU32(class_extra, ast_mod.ClassExtra.deco_len) > 0) return true;
    const body_idx = self.readNodeIdx(class_extra, ast_mod.ClassExtra.body);
    if (body_idx.isNone()) return false;
    const body = self.ast.getNode(body_idx);
    if (body.tag != .class_body) return false;
    var members = self.ast.iterateExtraList(body.data.list);
    while (members.next()) |member_idx| {
        const member = self.ast.getNode(member_idx);
        switch (member.tag) {
            .property_definition, .accessor_property => {
                if (self.readU32(member.data.extra, ast_mod.PropertyExtra.deco_len) > 0) return true;
            },
            .method_definition => {
                const extra = member.data.extra;
                if (self.readU32(extra, ast_mod.MethodExtra.deco_len) > 0) return true;
                const params = self.ast.functionParamsList(member);
                var i: u32 = 0;
                while (i < params.len) : (i += 1) {
                    const param_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[params.start + i]));
                    if (param_idx.isNone()) continue;
                    const param = self.ast.getNode(param_idx);
                    if (param.tag == .formal_parameter and
                        self.readU32(param.data.extra, ast_mod.FormalParameterExtra.deco_len) > 0)
                        return true;
                }
            },
            else => {},
        }
    }
    return false;
}

/// 클래스 본문에 **클래스 밖 문장으로 낮춰질** static 멤버가 있는지.
/// `lowers_static_fields` = static field 를 할당문으로 빼는 중인지(ctx 기준).
fn classBodyNeedsNameForStatics(self: *Transformer, body_idx: NodeIndex, lowers_static_fields: bool) bool {
    if (body_idx.isNone()) return false;
    const body = self.ast.getNode(body_idx);
    var i: u32 = 0;
    while (i < body.data.list.len) : (i += 1) {
        const member = self.ast.getNode(@fromBackingInt(@intCast(self.ast.extra_data.items[body.data.list.start + i])));
        switch (member.tag) {
            .static_block => if (self.options.unsupported.class_static_block) return true,
            .property_definition => {
                const extra = member.data.extra;
                if (!lowers_static_fields or (self.readU32(extra, ast_mod.PropertyExtra.flags) & ast_mod.PropertyFlags.is_static) == 0) continue;
                // 대입으로 낮출 때 초기값 없는 `static x: T` 는 아무 문장도 만들지 않는다.
                const assigns_nothing = !self.options.use_define_for_class_fields and
                    self.readNodeIdx(extra, ast_mod.PropertyExtra.init).isNone() and self.readU32(extra, ast_mod.PropertyExtra.deco_len) == 0;
                if (!assigns_nothing) return true;
            },
            else => {},
        }
    }
    return false;
}

/// 필드(property_definition / accessor_property)가 하나라도 있고, 어떤 멤버든 computed 키가 있는지.
fn classBodyHasFieldAndComputedKey(self: *Transformer, body_idx: NodeIndex) bool {
    if (body_idx.isNone()) return false;
    const body = self.ast.getNode(body_idx);
    var has_field = false;
    var has_computed = false;
    var i: u32 = 0;
    while (i < body.data.list.len) : (i += 1) {
        const member = self.ast.getNode(@fromBackingInt(@intCast(self.ast.extra_data.items[body.data.list.start + i])));
        switch (member.tag) {
            .property_definition, .accessor_property => has_field = true,
            .method_definition => {},
            else => continue,
        }
        const key: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[member.data.extra]));
        if (!key.isNone() and self.ast.getNode(key).tag == .computed_property_key) has_computed = true;
    }
    return has_field and has_computed;
}

/// 계산된 키가 바깥 `this`/`super`/`arguments` 를 읽는지 (#4735). es5 는 클래스를 IIFE 로
/// 감싸는데 키를 그 안에서 평가하면 이 셋이 IIFE 의 것(또는 같은 이름의 `_super` 매개변수)이
/// 된다. 그런 키는 IIFE 밖에서 먼저 평가하도록 temp 로 올린다. 일반 함수는 경계다.
fn classKeysUseOuterContext(self: *Transformer, body_idx: NodeIndex) bool {
    if (body_idx.isNone()) return false;
    const body = self.ast.getNode(body_idx);
    if (body.tag != .class_body) return false;
    var class_members = self.ast.iterateExtraList(body.data.list);
    while (class_members.next()) |member_idx| {
        const member = self.ast.getNode(member_idx);
        switch (member.tag) {
            .method_definition, .property_definition, .accessor_property => {},
            else => continue,
        }
        const key = self.readNodeIdx(member.data.extra, 0);
        if (key.isNone() or self.ast.getNode(key).tag != .computed_property_key) continue;
        var scan: OuterContextScan = .{ .ast = self.ast };
        // OOM 이면 보수적으로 "읽는다" — 키를 올려도 결과는 맞다.
        ast_walk.walkPreorderIterative(self.allocator, self.ast, key, &scan, outerContextVisit) catch return true;
        if (scan.found) return true;
    }
    return false;
}

const OuterContextScan = struct {
    ast: *const ast_mod.Ast,
    found: bool = false,
};

fn outerContextVisit(scan: *OuterContextScan, _: NodeIndex, node: Node) ast_walk.WalkAction {
    switch (node.tag) {
        .this_expression, .super_expression => {},
        .identifier_reference => if (!std.mem.eql(u8, scan.ast.getText(node.data.string_ref), "arguments")) return .descend,
        .function_declaration, .function_expression, .function, .method_definition => return .skip_children,
        else => return .descend,
    }
    scan.found = true;
    return .stop;
}

/// A legacy member decorator is emitted after the class. Preserve the key
/// value for that call by assigning a temp at the method's computed-key site.
/// The temp declaration itself is hoisted without side effects, so heritage
/// evaluation still happens before the key expression.
pub fn hoistLegacyDecoratorComputedMethodKeys(
    self: *Transformer,
    source_idx: NodeIndex,
    input_idx: NodeIndex,
    node: Node,
) Error!NodeIndex {
    if (!self.options.experimental_decorators or node.tag != .class_declaration)
        return input_idx;

    const body_idx = self.readNodeIdx(node.data.extra, ast_mod.ClassExtra.body);
    // The existing class-field path already captures every computed key for
    // use from moved initializers. Let it own those keys; this helper handles
    // method-only classes whose computed key otherwise gets evaluated again
    // by the post-class decorator call.
    if (classBodyHasFieldAndComputedKey(self, body_idx)) return input_idx;
    if (body_idx.isNone()) return input_idx;

    const body = self.ast.getNode(body_idx);
    var members: std.ArrayList(NodeIndex) = .empty;
    defer members.deinit(self.allocator);
    var changed = false;
    var i: u32 = 0;
    while (i < body.data.list.len) : (i += 1) {
        const member_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[body.data.list.start + i]));
        const member = self.ast.getNode(member_idx);
        if (member.tag != .method_definition) {
            try members.append(self.allocator, member_idx);
            continue;
        }

        const me = member.data.extra;
        const deco_len = self.readU32(me, ast_mod.MethodExtra.deco_len);
        var has_parameter_decorator = false;
        const params = self.ast.functionParamsList(member);
        var param_i: u32 = 0;
        while (param_i < params.len) : (param_i += 1) {
            const param_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[params.start + param_i]));
            if (param_idx.isNone() or self.ast.getNode(param_idx).tag != .formal_parameter) continue;
            const param_extra = self.ast.getNode(param_idx).data.extra;
            if (self.readU32(param_extra, 5) > 0) {
                has_parameter_decorator = true;
                break;
            }
        }
        if (deco_len == 0 and !has_parameter_decorator) {
            try members.append(self.allocator, member_idx);
            continue;
        }

        const key_idx = self.readNodeIdx(me, ast_mod.MethodExtra.key);
        if (key_idx.isNone()) {
            try members.append(self.allocator, member_idx);
            continue;
        }
        const key = self.ast.getNode(key_idx);
        if (key.tag != .computed_property_key) {
            try members.append(self.allocator, member_idx);
            continue;
        }

        const captured = try captureClassComputedKey(self, key.data.unary.operand, key.span);
        const assignment = captured.paren_assign;
        const computed_key = try self.ast.addNode(.{
            .tag = .computed_property_key,
            .span = key.span,
            .data = .{ .unary = .{ .operand = assignment, .flags = key.data.unary.flags } },
        });
        var slots: [6]u32 = undefined;
        for (0..slots.len) |slot| slots[slot] = self.ast.extra_data.items[me + slot];
        slots[ast_mod.MethodExtra.key] = @backingInt(computed_key);
        const copied_extra = try self.ast.addExtras(&slots);
        const copied_member = try self.ast.addNode(.{
            .tag = .method_definition,
            .span = member.span,
            .data = .{ .extra = copied_extra },
        });
        if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(member_idx, copied_member);
        try members.append(self.allocator, copied_member);
        changed = true;
    }
    if (!changed) return input_idx;

    const new_body = try self.ast.addNode(.{
        .tag = .class_body,
        .span = body.span,
        .data = .{ .list = try self.ast.addNodeList(members.items) },
    });
    var slots: [8]u32 = undefined;
    for (0..slots.len) |slot| slots[slot] = self.ast.extra_data.items[node.data.extra + slot];
    slots[ast_mod.ClassExtra.body] = @backingInt(new_body);
    const copied_extra = try self.ast.addExtras(&slots);
    const copied_class = try self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = .{ .extra = copied_extra } });
    if (self.semantic_edit_enabled) {
        try self.remapCopiedScopeOwner(input_idx, copied_class);
        if (self.outputOwnedScope(copied_class) == null and input_idx != source_idx)
            try self.remapCopiedScopeOwner(source_idx, copied_class);
    }
    return copied_class;
}

/// `class A extends f() { [g()] = 1 }` calls `f` first. Keys that move before
/// the class take a heritage expression with them. Reading a name has no effect
/// a key could observe, and a heritage that reads its own class always throws.
fn heritageMovesWithKeys(self: *Transformer, source_idx: NodeIndex, heritage: NodeIndex) bool {
    if (heritage.isNone()) return false;
    switch (self.ast.getNode(heritage).tag) {
        .identifier_reference, .null_literal => return false,
        else => {},
    }
    const own_name = self.class_self_symbol_map.get(@backingInt(source_idx));
    const nodes = ast_walk.collectReachableNodeIndicesFrom(self.allocator, self.ast, heritage) catch return false;
    defer self.allocator.free(nodes);
    for (nodes) |raw| {
        if (self.ast.nodes.items[raw].tag != .identifier_reference) continue;
        // A direct `eval` can name the class.
        if (std.mem.eql(u8, self.ast.getText(self.ast.nodes.items[raw].data.string_ref), "eval")) return false;
        if (own_name != null and self.getSymbolIdAt(@fromBackingInt(raw)) == own_name) return false;
    }
    return true;
}

fn hoistHeritageBeforeKeys(self: *Transformer, source_idx: NodeIndex, tag: Node.Tag, heritage: NodeIndex, key_assigns: *std.ArrayListUnmanaged(NodeIndex)) Error!NodeIndex {
    const span = self.ast.getNode(heritage).span;
    const evaluated = try @import("../es2015_class.zig").ES2015Class(Transformer).evaluateHeritageOutside(self, source_idx, heritage);
    // The temp must not name an anonymous parent class.
    const value = if (self.ast.isAnonymousFunctionDefinition(evaluated))
        try self.ast.addListNode(.sequence_expression, span, try self.ast.addNodeList(&.{ try es_helpers.makeNumericLiteral(self, 0), evaluated }))
    else
        evaluated;
    const captured = try captureHoistedClassComputedKey(self, value, span);
    if (tag == .class_expression)
        try key_assigns.append(self.allocator, captured.paren_assign)
    else
        try self.pending_nodes.append(self.allocator, try es_helpers.makeExprStmt(self, captured.paren_assign, span));
    return makeClassComputedKeyRead(self, captured, span);
}

/// 모든 멤버의 computed 키를 소스 순서대로 temp 에 평가하고, 키를 `[_t]` 로 바꾼 새
/// class_body 를 돌려준다. 대입은 클래스 **식**이면 `key_assigns`(쉼표 식)로, **선언**이면
/// 앞 문장(pending_nodes)으로 낸다.
// Hoisting executes a key outside its class environment. Eliminate only an
// actually unevaluated RHS selected by a literal boolean before visiting it;
// its source references then leave the live tree and normal dead-read cleanup
// consumes them. A live class-self read keeps the existing TDZ path.
fn selectLiteralClassKeyBranch(self: *Transformer, original: NodeIndex) NodeIndex {
    var current = original;
    while (true) {
        var inspected = current;
        while (self.ast.getNode(inspected).tag == .parenthesized_expression)
            inspected = self.ast.getNode(inspected).data.unary.operand;
        const node = self.ast.getNode(inspected);
        if (node.tag != .logical_expression) return current;
        const left = self.ast.getNode(node.data.binary.left);
        if (left.tag != .boolean_literal) return current;
        const text = self.ast.getText(left.span);
        const value = if (std.mem.eql(u8, text, "true")) true else if (std.mem.eql(u8, text, "false")) false else return current;
        const op: @import("../../lexer/token.zig").Kind = @fromBackingInt(@intCast(node.data.binary.flags));
        current = switch (op) {
            .amp2 => if (value) node.data.binary.right else node.data.binary.left,
            .pipe2 => if (value) node.data.binary.left else node.data.binary.right,
            else => return current,
        };
    }
}

/// A class cannot be read by its name while its keys are evaluated. In a key that leaves the class,
/// the name would mean something else or nothing, so reading it becomes a call that throws.
fn guardClassName(self: *Transformer, class: Node, key: NodeIndex) Error!void {
    const name = self.readNodeIdx(class.data.extra, ast_mod.ClassExtra.name);
    if (!name.isNone()) try es_helpers.rewriteTDZReferences(self, key, &.{self.ast.getNode(name).data.string_ref});
}

/// A closure in a computed key can use a private name declared later in
/// the class. Its storage exists only in the class prelude. Reserve the
/// reads now, then visit all the keys in order once those bindings exist.
pub const PrivateKeys = struct {
    source: NodeIndex,
    lexical_this: bool = false,
    items: std.ArrayList(Key) = .empty,

    const Key = struct {
        expr: NodeIndex,
        field: bool,
        span: Span,
        name: Span,
        producer: u64,
    };

    fn reserve(plan: *PrivateKeys, self: *Transformer, expr: NodeIndex, field: bool, span: Span) Error!NodeIndex {
        // Each evaluation of a class needs a new binding. An assignment to a
        // hoisted var would leave all earlier constructors reading the last key.
        const name = try es_helpers.makeTempVarSpan(self);
        const producer = self.temp_producer_id_by_counter.get(self.temp_var_counter - 1) orelse
            return giveUp(self, "private computed key has no allocator producer ID", .{});
        const read = try es_helpers.makeTempVarRef(self, name, span);
        if (self.semantic_edit_enabled)
            try self.trackDeferredTempProducerReference(producer, name, read, self.current_scope, .{ .read = true });
        es_helpers.consumeTempVarProducer(self, producer, name);
        try plan.items.append(self.allocator, .{ .expr = expr, .field = field, .span = span, .name = name, .producer = producer });
        return read;
    }

    pub fn emit(plan: *const PrivateKeys, self: *Transformer, out: *std.ArrayList(NodeIndex), scope: ScopeId, es5: bool) Error!void {
        // A class IIFE is a generated function, so a key keeps the enclosing
        // arguments and (when arrows are lowered) the enclosing receiver.
        const depth = self.arrow_this_depth;
        const extracted = self.in_extracted_fn_body;
        defer self.arrow_this_depth = depth;
        defer self.in_extracted_fn_body = extracted;
        if (es5) {
            self.arrow_this_depth += 1;
            self.in_extracted_fn_body = true;
        }
        for (plan.items.items) |key| {
            const binding = try es_helpers.makeSyntheticBinding(self, key.name);
            if (self.semantic_edit_enabled) {
                const id = (try self.declareSyntheticInScope(binding, key.span, if (es5) .variable_var else .variable_let, scope)) orelse
                    return giveUp(self, "private computed key lost its binding", .{});
                try self.recordTempProducerSymbolId(key.producer, id);
                try self.registerHoistedTempProducerBinding(binding, key.producer);
                try self.bindPendingTempProducerReferencesInScope(key.producer, id, key.name, scope);
            }
            const visited = try self.visitNode(key.expr);
            const value = if (key.field) try es_helpers.makeToPropertyKey(self, visited, key.span) else visited;
            const item = try es_helpers.makeDeclarator(self, binding, value, key.span);
            const decl = try es_helpers.makeVarDeclaration(self, &.{item}, if (es5) .@"var" else .let, key.span);
            if (self.semantic_edit_enabled and !es5) {
                const class_scope = self.outputOwnedScope(plan.source) orelse return giveUp(self, "private computed key lost its class", .{});
                try @import("../class_strict_context.zig").moveGeneratedKeyScopes(self, decl, class_scope, scope);
                try @import("../../semantic/class_key_evaluation.zig").apply(self, plan.source, decl, scope);
            }
            try out.append(self.allocator, decl);
        }
    }
};

const KeyScan = struct {
    transformer: *Transformer,
    own: ?u32,
    private: bool,
    found: bool = false,

    fn visit(scan: *KeyScan, idx: NodeIndex, node: Node) ast_walk.WalkAction {
        if ((scan.private and node.tag == .private_identifier) or
            (scan.own != null and node.tag == .identifier_reference and scan.transformer.getSymbolIdAt(idx) == scan.own))
        {
            scan.found = true;
            return .stop;
        }
        return .descend;
    }
};

/// Private storage and a class expression's inner name only exist inside
/// its wrapper. A source await or yield, in turn, must stay in its function.
pub fn keysNeedClassScope(self: *Transformer, class: NodeIndex, body_idx: NodeIndex, wrapper: bool) Error!bool {
    const lower = self.options.unsupported.privateLoweringPlan();
    if (!lower.methods and !lower.fields) return false;
    const own = if (wrapper and classBodyHasFieldAndComputedKey(self, body_idx)) self.class_self_symbol_map.get(@backingInt(class)) else null;
    const private = classBodyHasLowerableMember(self, body_idx, lower.methods, lower.fields, false);
    const origin = self.scope_owner_origins.get(@backingInt(class)) orelse @backingInt(class);
    const in_loop = self.lowered_loop_key_classes.contains(origin);
    if (own == null and !private and !in_loop) return false;
    var scan: KeyScan = .{ .transformer = self, .own = own, .private = private };
    var members = self.ast.iterateExtraList(self.ast.getNode(body_idx).data.list);
    while (members.next()) |idx| {
        const member = self.ast.getNode(idx);
        switch (member.tag) {
            .method_definition, .property_definition, .accessor_property => {},
            else => continue,
        }
        const key = self.readNodeIdx(member.data.extra, 0);
        if (key.isNone() or self.ast.getNode(key).tag != .computed_property_key) continue;
        // A constructor can outlive the iteration that created the class.
        // Its field key needs the same lifetime as the private helpers.
        if (in_loop and member.tag == .property_definition and
            self.readU32(member.data.extra, ast_mod.PropertyExtra.flags) & ast_mod.PropertyFlags.is_static == 0)
        {
            scan.found = true;
            break;
        }
        if (own == null and !private) continue;
        try ast_walk.walkPreorderIterative(self.allocator, self.ast, key, &scan, KeyScan.visit);
        if (scan.found) break;
    }
    if (!scan.found) return false;
    if (wrapper) {
        const suspends = @import("../loop_await_driver.zig").hasSuspension;
        if (try suspends(self, body_idx, .await_expression) or try suspends(self, body_idx, .yield_expression)) return false;
    }
    return true;
}

fn hoistAllComputedKeys(self: *Transformer, source_idx: NodeIndex, tag: Node.Tag, body_idx: NodeIndex, key_assigns: *std.ArrayListUnmanaged(NodeIndex), deferred: ?*PrivateKeys) Error!NodeIndex {
    const body = self.ast.getNode(body_idx);
    var members: std.ArrayListUnmanaged(NodeIndex) = .empty;
    defer members.deinit(self.allocator);
    var i: u32 = 0;
    while (i < body.data.list.len) : (i += 1) {
        const member_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[body.data.list.start + i]));
        const member = self.ast.getNode(member_idx);
        const slot_count: usize = switch (member.tag) {
            .method_definition => 6, // MethodExtra: key, params, body, flags, deco_start, deco_len
            .property_definition, .accessor_property => 5, // PropertyExtra: key, init, flags, deco_start, deco_len
            else => {
                try members.append(self.allocator, member_idx);
                continue;
            },
        };
        const me = member.data.extra;
        const key_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[me]));
        if (key_idx.isNone() or self.ast.getNode(key_idx).tag != .computed_property_key) {
            try members.append(self.allocator, member_idx);
            continue;
        }
        const key_node = self.ast.getNode(key_idx);
        const evaluated_key = selectLiteralClassKeyBranch(self, key_node.data.unary.operand);
        try guardClassName(self, self.ast.getNode(source_idx), evaluated_key);
        const field = member.tag == .property_definition;
        const read = if (deferred) |plan| try plan.reserve(self, evaluated_key, field, key_node.span) else blk: {
            const visited = try self.visitNode(evaluated_key);
            // Field keys move into the constructor or after the class (#5553).
            const value = if (field) try es_helpers.makeToPropertyKey(self, visited, key_node.span) else visited;
            const captured = try captureHoistedClassComputedKey(self, value, key_node.span);
            const assign = captured.paren_assign;
            if (self.semantic_edit_enabled) {
                const class_scope = self.outputOwnedScope(source_idx) orelse return giveUp(self, "prehoisted class key has no source environment", .{});
                try @import("../class_strict_context.zig").moveGeneratedKeyScopes(self, assign, class_scope, self.outputScopeParent(class_scope));
                try @import("../../semantic/class_key_evaluation.zig").apply(self, source_idx, assign, self.outputScopeParent(class_scope));
            }
            if (tag == .class_expression) {
                try key_assigns.append(self.allocator, assign);
            } else {
                try self.pending_nodes.append(self.allocator, try es_helpers.makeExprStmt(self, assign, key_node.span));
            }
            break :blk try makeClassComputedKeyRead(self, captured, key_node.span);
        };
        const new_key = try self.ast.addNode(.{
            .tag = .computed_property_key,
            .span = key_node.span,
            .data = .{ .unary = .{ .operand = read, .flags = key_node.data.unary.flags } },
        });
        var slots: [6]u32 = undefined;
        for (0..slot_count) |k| slots[k] = self.ast.extra_data.items[me + k];
        slots[0] = @backingInt(new_key);
        const new_extra = try self.ast.addExtras(slots[0..slot_count]);
        const copied = try self.ast.addNode(.{ .tag = member.tag, .span = member.span, .data = .{ .extra = new_extra } });
        if (member.tag == .method_definition) try self.remapCopiedScopeOwner(member_idx, copied);
        try members.append(self.allocator, copied);
    }
    const list = try self.ast.addNodeList(members.items);
    return self.ast.addNode(.{ .tag = .class_body, .span = body.span, .data = .{ .list = list } });
}

/// es5 클래스 경로(`es2015_class` 의 IIFE/함수 lowering)용 진입점 (#4723).
///
/// es5 는 필드를 생성자 안(`__publicField(this, <키>, …)`)으로 옮기므로, computed 키를
/// 그대로 두면 **인스턴스마다 재평가**된다. 필드 + computed 키가 있으면 모든 멤버 키를
/// 소스 순서대로 먼저 temp 로 평가하고, 키가 바뀐 클래스 노드로 `lower` 를 부른다.
/// 클래스 식이면 결과를 `(_a = k1, …, <lowered>)` 쉼표 식으로 감싼다.
pub fn lowerClassWithPrehoistedKeys(
    self: *Transformer,
    source_idx: NodeIndex,
    node: Node,
    comptime lower: fn (*Transformer, NodeIndex, Node) Error!NodeIndex,
) Error!NodeIndex {
    const body_idx = self.readNodeIdx(node.data.extra, ast_mod.ClassExtra.body);
    const previous = self.class_private_keys;
    self.class_private_keys = null;
    defer self.class_private_keys = previous;
    const scoped_keys = try keysNeedClassScope(self, source_idx, body_idx, true);
    if (!scoped_keys and !classBodyHasFieldAndComputedKey(self, body_idx) and !classKeysUseOuterContext(self, body_idx)) {
        if (!body_idx.isNone()) {
            var members = self.ast.iterateExtraList(self.ast.getNode(body_idx).data.list);
            while (members.next()) |member_idx| {
                const member = self.ast.getNode(member_idx);
                if (member.tag != .method_definition) continue;
                const key = self.readNodeIdx(member.data.extra, 0);
                if (!key.isNone() and self.ast.getNode(key).tag == .computed_property_key) try guardClassName(self, node, key);
            }
        }
        return lower(self, source_idx, node);
    }

    var key_assigns: std.ArrayListUnmanaged(NodeIndex) = .empty;
    defer key_assigns.deinit(self.allocator);
    const super_idx = self.readNodeIdx(node.data.extra, ast_mod.ClassExtra.super);
    const new_super = if (heritageMovesWithKeys(self, source_idx, super_idx))
        try hoistHeritageBeforeKeys(self, source_idx, node.tag, super_idx, &key_assigns)
    else
        super_idx;
    var deferred: PrivateKeys = .{ .source = source_idx };
    defer deferred.items.deinit(self.allocator);
    const new_body = try hoistAllComputedKeys(self, source_idx, node.tag, body_idx, &key_assigns, if (scoped_keys) &deferred else null);
    if (scoped_keys) {
        deferred.lexical_this = !self.options.unsupported.arrow and classKeysUseOuterContext(self, body_idx);
        self.class_private_keys = &deferred;
    }
    // These expression fragments are emitted before the reconstructed class.
    // Their exact cloned reads now execute in the known enclosing scope.
    if (self.semantic_edit_enabled) {
        const class_scope = self.outputOwnedScope(source_idx) orelse return giveUp(self, "prehoisted class key has no source environment", .{});
        const output_scope = self.outputScopeParent(class_scope);
        for (key_assigns.items) |fragment| try @import("../worklet_class_clone.zig").moveHoistedKeyReferences(self, source_idx, fragment, output_scope);
    }

    var slots: [8]u32 = undefined;
    for (0..8) |k| slots[k] = self.ast.extra_data.items[node.data.extra + k];
    slots[ast_mod.ClassExtra.super] = @backingInt(new_super);
    slots[ast_mod.ClassExtra.body] = @backingInt(new_body);
    const new_extra = try self.ast.addExtras(&slots);
    const result = try lower(self, source_idx, .{ .tag = node.tag, .span = node.span, .data = .{ .extra = new_extra } });

    if (key_assigns.items.len == 0 or result.isNone()) return result;
    return classBehindKeys(self, source_idx, node.span, &key_assigns, result);
}

test "#4819 class computed-key read retains its producer handle after lookup loss" {
    const Scanner = @import("../../lexer/scanner.zig").Scanner;
    const Parser = @import("../../parser/parser.zig").Parser;
    const SemanticAnalyzer = @import("../../semantic/analyzer.zig").SemanticAnalyzer;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "const value = 1; function inner() {}");
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".mjs");
    const root = try parser.parse();
    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();
    const program_scope = analyzer.scope_owner_map.get(@backingInt(root)) orelse
        return error.MissingProgramScope;
    var function_scope: @import("../../semantic/scope.zig").ScopeId = .none;
    var owner_iterator = analyzer.scope_owner_map.iterator();
    while (owner_iterator.next()) |entry| {
        if (parser.ast.nodes.items[entry.key_ptr.*].tag != .function_declaration) continue;
        function_scope = @fromBackingInt(@intCast(entry.value_ptr.*));
        break;
    }
    if (function_scope.isNone()) return error.MissingFunctionScope;

    var value: NodeIndex = .none;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .numeric_literal) continue;
        value = @fromBackingInt(@intCast(raw));
        break;
    }
    if (value.isNone()) return error.MissingCapturedValue;
    const value_span = parser.ast.getNode(value).span;

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.semantic_edit_enabled = true;
    transformer.current_scope = @fromBackingInt(@intCast(program_scope));

    const captured = try captureClassComputedKey(&transformer, value, value_span);
    const id = captured.symbol_id orelse return error.MissingProducerSymbolId;
    try std.testing.expectEqual(@as(usize, 1), transformer.temp_symbol_ids_by_counter.count());

    const relocated_read = try makeClassComputedKeyRead(&transformer, captured, value_span);
    try std.testing.expect(try transformer.trackKnownSyntheticTempReferenceInScope(
        captured.span,
        relocated_read,
        function_scope,
        .{ .read = true },
    ));
    const editor = if (transformer.semantic_editor) |*value_editor| value_editor else return error.MissingSemanticEditor;
    const relocated_reference = (try editor.referenceForNode(relocated_read)) orelse return error.MissingRelocatedReference;
    try std.testing.expectEqual(function_scope, relocated_reference.scope_id);

    // A consumer must use the handle itself; name/span lookup is unavailable
    // after the producer and would try to reserve the same binding again.
    transformer.synthetic_temp_symbol_ids.clearRetainingCapacity();
    const read = try makeClassComputedKeyRead(&transformer, captured, value_span);
    try std.testing.expectEqual(@backingInt(id), transformer.getSymbolIdAt(read) orelse return error.MissingReadSymbolId);
    try std.testing.expectEqual(@as(usize, 0), transformer.pending_temp_refs.items.len);

    var found_read = false;
    for (editor.references.items) |reference| {
        if (reference.node_index != read) continue;
        try std.testing.expectEqual(id, reference.symbol_id);
        try std.testing.expect(reference.flags.read);
        found_read = true;
    }
    try std.testing.expect(found_read);
}
