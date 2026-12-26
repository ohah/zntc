//! Stage 3 decorator transform for Transformer.

const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const lost = @import("../failure.zig").lost;
const ast_mod = @import("../../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Span = @import("../../lexer/token.zig").Span;
const ScopeId = @import("../../semantic/scope.zig").ScopeId;
const symbol_mod = @import("../../semantic/symbol.zig");
const SymbolId = symbol_mod.SymbolId;
const SyntheticKind = symbol_mod.SyntheticKind;
const transformer_mod = @import("../transformer.zig");
const Transformer = transformer_mod.Transformer;
const Error = Transformer.Error;
const es_helpers = @import("../es_helpers.zig");
const class_member_helpers = @import("class_member_helpers.zig");
const makeThisPrivateField = class_member_helpers.makeThisPrivateField;
const insertAfterSuperCall = class_member_helpers.insertAfterSuperCall;
const buildSuperSpreadArgsShell = class_member_helpers.buildSuperSpreadArgsShell;
const stage3_helpers = @import("stage3_decorator_helpers.zig");
const Stage3MemberInfo = stage3_helpers.Stage3MemberInfo;
const extractCleanVarName = stage3_helpers.extractCleanVarName;
const memberLocalName = stage3_helpers.memberLocalName;

const ANON_CLASS_NAME = "_Class";

fn prepareStage3OutputName(
    self: *Transformer,
    late_output_name: bool,
    scope_id: ScopeId,
    name: []const u8,
) Error!void {
    if (late_output_name) {
        _ = try es_helpers.deferSyntheticOutputName(self, name);
    } else {
        _ = try es_helpers.resolveSyntheticNameAvoidingDynamicEvalAndRemember(self, name, scope_id);
    }
}

fn markStandaloneLateStage3Symbol(
    self: *Transformer,
    enabled: bool,
    symbol_id: SymbolId,
    kind: SyntheticKind,
) void {
    if (!enabled) return;
    const editor = if (self.semantic_editor) |*semantic_editor|
        semantic_editor
    else
        return lost(self, {}, "late-named Stage 3 binding has no semantic editor", .{});
    editor.symbols.items[@backingInt(symbol_id)].synthetic_kind = kind;
}

fn markLateStage3OutputSymbol(
    self: *Transformer,
    enabled: bool,
    graph_output_name: bool,
    symbol_id: SymbolId,
    kind: SyntheticKind,
    output_name_hint: []const u8,
) Error!void {
    if (!enabled) return;
    const editor = if (self.semantic_editor) |*semantic_editor|
        semantic_editor
    else
        return giveUp(self, "late-named Stage 3 output binding has no semantic editor", .{});
    const raw = @backingInt(symbol_id);
    if (raw >= editor.symbols.items.len) return giveUp(self, "late-named Stage 3 output binding has an invalid SymbolId", .{});
    const symbol = &editor.symbols.items[raw];
    symbol.synthetic_kind = kind;
    if (graph_output_name) symbol.output_name_hint = try editor.allocator.dupe(u8, output_name_hint);
}

// These exact writes receive their existing class-self identity when the
// wrapper/static-block owners are assembled, before a containing generator
// visits or moves them. No output walk is needed to create their rows.
fn attachClassNameWrite(self: *Transformer, node: NodeIndex, raw_id: u32, scope: ScopeId) Error!void {
    if (self.getSymbolIdAt(node)) |existing| {
        if (existing != raw_id) return giveUp(self, "Stage 3 class write changed its source identity", .{});
    } else try self.setGeneratedSymbolId(node, raw_id);
    self.ast.nodes.items[@backingInt(node)].tag = .assignment_target_identifier;
    const no_stmt = @import("../../semantic/symbol.zig").Reference.NO_STMT;
    self.semantic_editor.?.addCopiedReference(node, @fromBackingInt(raw_id), scope, .{ .write = true }, no_stmt, no_stmt) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return giveUp(self, "invalid Stage 3 class write: {s}", .{@errorName(err)});
    };
}

/// `@d(() => C) class C {}` moves the decorator next to the wrapper's own `var C`,
/// so what named the declared class names that variable now.
fn rebindReferences(self: *Transformer, root: NodeIndex, from: u32, to: u32) Error!void {
    if (from == to) return;
    const nodes = try @import("../../parser/ast_walk.zig").collectReachableNodeIndicesFrom(self.allocator, self.ast, root);
    defer self.allocator.free(nodes);
    for (nodes) |raw| {
        const idx: NodeIndex = @fromBackingInt(raw);
        const found = self.semantic_editor.?.referenceForNode(idx) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return giveUp(self, "class decorator lost its source Reference: {s}", .{@errorName(err)}),
        };
        const reference = found orelse continue;
        if (reference.flags.declare or @backingInt(reference.symbol_id) != from) continue;
        try self.rebindOutputReference(idx, to);
        try self.trackExactOutputReference(idx, to);
    }
}

fn generatedLetBinding(self: *Transformer, declaration_idx: NodeIndex) NodeIndex {
    const declaration = self.ast.getNode(declaration_idx);
    if (declaration.tag != .variable_declaration) return lost(self, @as(NodeIndex, .none), "Stage 3 generated local is not a variable declaration", .{});
    const declaration_extra = declaration.data.extra;
    const list_start = self.ast.extra_data.items[declaration_extra + 1];
    const list_len = self.ast.extra_data.items[declaration_extra + 2];
    if (list_len != 1) return lost(self, @as(NodeIndex, .none), "Stage 3 generated local declaration must have one declarator", .{});
    const declarator_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[list_start]));
    const declarator = self.ast.getNode(declarator_idx);
    if (declarator.tag != .variable_declarator) return lost(self, @as(NodeIndex, .none), "Stage 3 generated local has no declarator", .{});
    return @fromBackingInt(@intCast(self.ast.extra_data.items[declarator.data.extra]));
}

fn uniqueMemberGeneratedName(self: *Transformer, member_infos: []const Stage3MemberInfo, base_name: []const u8) Error![]const u8 {
    var ordinal: usize = 0;
    while (true) : (ordinal += 1) {
        const candidate = if (ordinal == 0)
            try self.allocator.dupe(u8, base_name)
        else blk: {
            break :blk try std.fmt.allocPrint(self.allocator, "{s}_{d}", .{ base_name, ordinal });
        };

        var already_used = false;
        for (member_infos) |info| {
            inline for (.{ info.deco_var_name, info.initializers_name, info.extra_initializers_name, info.descriptor_name }) |maybe_name| {
                if (maybe_name) |name| {
                    if (std.mem.eql(u8, name, candidate)) already_used = true;
                }
            }
            if (already_used) break;
        }
        if (!already_used) return candidate;
        self.allocator.free(candidate);
    }
}

fn visitMethodBodyInSourceScope(self: *Transformer, method_idx: NodeIndex, body_idx: NodeIndex) Error!NodeIndex {
    const saved_scope = self.current_scope;
    defer self.current_scope = saved_scope;
    const saved_temp_counter = self.temp_var_counter;
    defer self.temp_var_counter = saved_temp_counter;
    if (self.semantic_edit_enabled) {
        const key = @backingInt(method_idx);
        if (self.transformed_scope_owner_map.get(key) orelse self.scope_owner_map.get(key)) |scope| {
            self.current_scope = @fromBackingInt(@intCast(scope));
        }
    }
    // This path visits a preserved method body directly, bypassing the usual
    // method visitor. Give nested arrows the method's own lexical capture
    // frame and emit its captures in that same source function scope.
    const arrow_env = es_helpers.pushArrowEnv(self);
    defer es_helpers.popArrowEnv(self, arrow_env);
    var visited = try self.visitNode(body_idx);
    if (self.temp_var_counter > saved_temp_counter and !visited.isNone()) {
        visited = try self.hoistTempVarsInOriginalFunction(visited, saved_temp_counter, self.ast.getNode(method_idx).span);
    }
    if (!visited.isNone() and
        ((self.options.unsupported.arrow and (self.needs_this_var or self.needs_arguments_var)) or
            self.hasLexicalCapture(self.capture_frame, .new_target_value)))
    {
        var captures: [3]NodeIndex = undefined;
        const count = try es_helpers.fillThisArgumentsCaptures(self, &captures, self.ast.getNode(method_idx).span);
        visited = try self.prependStatementsToBody(visited, captures[0..count]);
    }
    return visited;
}

/// TC39 Stage 3 decorator 변환 메인 함수.
pub fn transformStage3Decorators(self: *Transformer, source_idx: NodeIndex, node: Node) Error!NodeIndex {
    const e = node.data.extra;
    const zero_span = Span{ .start = 0, .end = 0 };
    const none = @backingInt(NodeIndex.none);

    // 런타임 헬퍼 사용 표시
    self.runtime_helpers.es_decorator = true;

    // accessor backing storage 이름 충돌 회피용 — 같은 base name 의 public/
    // private accessor 가 한 class 에 동거하거나, 사용자 코드가 동일 이름의
    // identifier 를 이미 사용 중이면 PrivateNameAllocator 가 suffix 로 회피.
    var private_name_allocator = try es_helpers.PrivateNameAllocator.init(self.allocator, self.ast);
    defer private_name_allocator.deinit();

    // 클래스 이름, super, body, decorator 추출
    const name_idx = self.readNodeIdx(e, ast_mod.ClassExtra.name);
    const super_idx = self.readNodeIdx(e, ast_mod.ClassExtra.super);
    const body_idx = self.readNodeIdx(e, ast_mod.ClassExtra.body);
    const class_parent_scope = if (self.semantic_edit_enabled)
        self.outputOwnedScope(source_idx) orelse return giveUp(self, "Stage 3 class has no source scope owner", .{})
    else
        self.current_scope;
    const late_standalone_output_names = es_helpers.canUseLateStandaloneOutputName(self, class_parent_scope);
    const late_graph_output_names = es_helpers.canUseLateGraphOutputName(self, class_parent_scope);
    const late_stage3_output_names = late_standalone_output_names or late_graph_output_names;
    const class_deco_start = self.readU32(e, ast_mod.ClassExtra.deco_start);
    const class_deco_len = self.readU32(e, ast_mod.ClassExtra.deco_len);

    // 클래스 이름 텍스트 (Foo). 익명/default class는 "_Class"를 사용.
    // "default"는 JS 예약어이므로 변수명으로 사용 불가.
    // 주의: getText 반환값은 string table 내부 포인터이므로 addString 후 무효화될 수 있음.
    // allocator로 복사하여 안전하게 보관한다.
    // makeTempVarSpan을 사용하지 않음 — hoistTempVars가 불필요한 var 선언을 추가하므로.
    const class_name_origin: NodeIndex = if (name_idx.isNone() or std.mem.eql(u8, self.ast.getText(self.ast.getNode(name_idx).data.string_ref), "default")) .none else name_idx;
    // An anonymous class's wrapper `var _Class` takes the late output-name
    // path like the other Stage 3 bindings: the ES5 lowering of the inner class
    // defers the same `_Class` spelling, and a non-late symbol with a deferred
    // spelling is rejected by the final-name pass.
    const anonymous_late_name = class_name_origin.isNone() and late_standalone_output_names;
    const class_name_base = if (anonymous_late_name)
        try es_helpers.deferSyntheticOutputName(self, ANON_CLASS_NAME)
    else if (class_name_origin.isNone())
        try es_helpers.resolveSyntheticNameAvoidingDynamicEval(self, ANON_CLASS_NAME, class_parent_scope)
    else
        self.ast.getText(self.ast.getNode(name_idx).data.string_ref);
    const class_name_text = try self.allocator.dupe(u8, class_name_base);
    defer self.allocator.free(class_name_text);
    const inner_name_span = try self.ast.addString(class_name_text);
    const inner_binding = try self.makeUserBinding(inner_name_span, class_name_origin);
    if (!class_name_origin.isNone()) {
        if (self.class_self_symbol_map.get(@backingInt(source_idx))) |class_self_id| {
            try self.rebindOutputBinding(inner_binding, class_self_id);
        }
    }

    // body 멤버 순회: member decorator 수집
    var member_infos: std.ArrayList(Stage3MemberInfo) = .empty;
    defer {
        for (member_infos.items) |info| {
            self.allocator.free(info.decorators);
            if (info.initializers_name) |name| self.allocator.free(name);
            if (info.extra_initializers_name) |name| self.allocator.free(name);
            if (info.descriptor_name) |name| self.allocator.free(name);
            if (info.deco_var_name) |name| self.allocator.free(name);
        }
        member_infos.deinit(self.allocator);
    }

    var has_instance_decorators = false;
    var has_static_decorators = false;

    const body_node = self.ast.getNode(body_idx);
    const body_start = body_node.data.list.start;
    const body_len = body_node.data.list.len;

    // 새 class body 멤버 (decorator 제거 + 필요 시 constructor 삽입)
    var new_members: std.ArrayList(NodeIndex) = .empty;
    defer new_members.deinit(self.allocator);

    var has_constructor = false;

    // instance field/accessor initializer 체이닝용: 마지막 field의 extra_initializers_name만 추적.
    // TypeScript 패턴: 첫 field에 _instanceExtraInitializers를 piggyback,
    // 이후 field에 이전 field의 _extraInitializers를 piggyback,
    // constructor에 마지막 field의 _extraInitializers를 삽입
    var last_instance_field_extra: ?[]const u8 = null;
    var last_instance_field_info_index: ?usize = null;
    var instance_extra_initializer_field_refs: std.ArrayList(NodeIndex) = .empty;
    defer instance_extra_initializer_field_refs.deinit(self.allocator);

    // Static elements chain extra initializers the same way (tsc): a static
    // field first runs the pending ones (static method decorators', then the
    // previous decorated field's), and a static block or the class end runs
    // them in a generated `static { __runInitializers(this, …) }` (#5712).
    var pending_static_extra: ?StaticExtra = if (hasStaticMethodDecorator(self, body_idx))
        .{ .name = "_staticExtraInitializers" }
    else
        null;
    var static_extra_refs: std.ArrayList(StaticExtraRef) = .empty;
    defer static_extra_refs.deinit(self.allocator);

    {
        var i: u32 = 0;
        while (i < body_len) : (i += 1) {
            const raw = self.ast.extra_data.items[body_start + i];
            const member_idx: NodeIndex = @fromBackingInt(@intCast(raw));
            if (member_idx.isNone()) continue;
            const member = self.ast.getNode(member_idx);
            const me = member.data.extra;

            if (member.tag == .method_definition) {
                const flags = self.readU32(me, ast_mod.MethodExtra.flags);
                const deco_start = self.readU32(me, ast_mod.MethodExtra.deco_start);
                const deco_len = self.readU32(me, ast_mod.MethodExtra.deco_len);
                const is_static = (flags & ast_mod.MethodFlags.is_static) != 0;
                const is_getter = (flags & ast_mod.MethodFlags.is_getter) != 0;
                const is_setter = (flags & ast_mod.MethodFlags.is_setter) != 0;
                var is_constructor = false;

                // constructor 감지
                if (!is_getter and !is_setter and !is_static) {
                    const key_idx = self.readNodeIdx(me, ast_mod.MethodExtra.key);
                    if (!key_idx.isNone()) {
                        const key_node = self.ast.getNode(key_idx);
                        if (key_node.tag == .identifier_reference or key_node.tag == .binding_identifier) {
                            const key_text = self.ast.getText(key_node.data.string_ref);
                            if (std.mem.eql(u8, key_text, "constructor")) {
                                has_constructor = true;
                                is_constructor = true;
                            }
                        }
                    }
                }

                // key를 한 번만 방문 (decorator info + stripped method 공용)
                const key_idx = self.readNodeIdx(me, ast_mod.MethodExtra.key);
                const decorated_key = try memoizeDecoratedKey(self, try self.visitNode(key_idx), deco_len > 0);
                const new_key = decorated_key.key;
                // private identifier 감지
                const is_private = blk: {
                    const orig_key = self.ast.getNode(key_idx);
                    break :blk orig_key.tag == .private_identifier;
                };

                const is_private_method = is_private and deco_len > 0 and !is_getter and !is_setter;

                if (deco_len > 0) {
                    const kind = if (is_getter) "getter" else if (is_setter) "setter" else "method";
                    const name_node_idx = if (decorated_key.temp != null) .none else try self.memberKeyToStringLiteral(new_key);
                    const decos = try self.collectStage3Decorators(deco_start, deco_len);
                    const var_n = if (decorated_key.temp) |temp| self.ast.getText(temp) else extractCleanVarName(self, name_node_idx);
                    // getter/setter는 같은 이름에 다른 kind → kind prefix로 충돌 방지
                    const kind_prefix = if (is_getter) "get_" else if (is_setter) "set_" else "";
                    const deco_base_name = try memberLocalName(self, "_{s}{s}_decorators", .{ kind_prefix, var_n });
                    defer self.allocator.free(deco_base_name);
                    const deco_vname = try uniqueMemberGeneratedName(self, member_infos.items, deco_base_name);
                    try prepareStage3OutputName(self, late_stage3_output_names, class_parent_scope, deco_vname);

                    if (is_static) has_static_decorators = true else has_instance_decorators = true;
                    try prepareStage3OutputName(
                        self,
                        late_stage3_output_names,
                        class_parent_scope,
                        if (is_static) "_staticExtraInitializers" else "_instanceExtraInitializers",
                    );

                    // private method: descriptor 변수명 + body 저장
                    var desc_name: ?[]const u8 = null;
                    var m_body: NodeIndex = .none;
                    var m_params: ast_mod.NodeList = .{ .start = 0, .len = 0 };
                    if (is_private_method) {
                        const descriptor_base_name = try memberLocalName(self, "_private_{s}_descriptor", .{var_n});
                        defer self.allocator.free(descriptor_base_name);
                        desc_name = try uniqueMemberGeneratedName(self, member_infos.items, descriptor_base_name);
                        try prepareStage3OutputName(self, late_stage3_output_names, class_parent_scope, desc_name.?);
                        m_body = try visitMethodBodyInSourceScope(self, member_idx, self.readNodeIdx(me, ast_mod.MethodExtra.body));
                        m_params = self.ast.functionParamsList(member);
                    }

                    try member_infos.append(self.allocator, .{
                        .kind = kind,
                        .name = name_node_idx,
                        .name_temp = decorated_key.temp,
                        .name_temp_identity = decorated_key.identity,
                        .is_static = is_static,
                        .is_private = is_private,
                        .decorators = decos,
                        .descriptor_name = desc_name,
                        .method_body = m_body,
                        .method_params = m_params,
                        .deco_var_name = deco_vname,
                    });
                }

                if (is_private_method) {
                    // private decorated method → getter로 교체: get #method() { return _descriptor.value; }
                    const info_index = member_infos.items.len - 1;
                    const desc_ref = try es_helpers.makeSyntheticRef(self, member_infos.items[info_index].descriptor_name.?);
                    member_infos.items[info_index].descriptor_getter_ref = desc_ref;
                    const val_key = try es_helpers.makePropertyName(self, "value");
                    const return_expr = try es_helpers.makeStaticMember(self, desc_ref, val_key, zero_span);
                    const getter = try self.buildGetterMethod(new_key, return_expr, is_static, member.span);
                    member_infos.items[info_index].descriptor_getter_scope = try self.addGeneratedFunctionScope(class_parent_scope, getter);
                    try new_members.append(self.allocator, getter);
                } else {
                    // public method 또는 non-decorated → 그대로 추가
                    // ES5 class lowering visits an existing constructor again
                    // under its source function scope. Leave that body intact
                    // here so its derived `super()` alias and arrow captures
                    // are declared together by the final constructor visitor.
                    const new_body = if (is_constructor and self.options.unsupported.class)
                        self.readNodeIdx(me, ast_mod.MethodExtra.body)
                    else
                        try visitMethodBodyInSourceScope(self, member_idx, self.readNodeIdx(me, ast_mod.MethodExtra.body));
                    const empty_list = try self.ast.addNodeList(&.{});
                    const new_method = try self.addExtraNode(.method_definition, member.span, &.{
                        @backingInt(new_key),
                        self.readU32(me, ast_mod.MethodExtra.params),
                        @backingInt(new_body),
                        flags,
                        empty_list.start,
                        empty_list.len,
                    });
                    try self.remapCopiedScopeOwner(member_idx, new_method);
                    try new_members.append(self.allocator, new_method);
                }
            } else if (member.tag == .property_definition) {
                const flags = self.readU32(me, ast_mod.PropertyExtra.flags);
                const deco_start = self.readU32(me, ast_mod.PropertyExtra.deco_start);
                const deco_len = self.readU32(me, ast_mod.PropertyExtra.deco_len);
                const is_static = (flags & ast_mod.PropertyFlags.is_static) != 0;

                // key를 한 번만 방문
                const key_idx_prop = self.readNodeIdx(me, ast_mod.PropertyExtra.key);
                const decorated_key = try memoizeDecoratedKey(self, try self.visitNode(key_idx_prop), deco_len > 0);
                const new_key = decorated_key.key;
                const is_private_field = self.ast.getNode(key_idx_prop).tag == .private_identifier;

                var field_init_name: ?[]const u8 = null;
                var field_member_info_index: ?usize = null;
                if (deco_len > 0) {
                    const name_node_idx = if (decorated_key.temp != null) .none else try self.memberKeyToStringLiteral(new_key);
                    const decos = try self.collectStage3Decorators(deco_start, deco_len);
                    const var_n = if (decorated_key.temp) |temp| self.ast.getText(temp) else extractCleanVarName(self, name_node_idx);
                    const deco_base_name = try memberLocalName(self, "_{s}_decorators", .{var_n});
                    defer self.allocator.free(deco_base_name);
                    const deco_vname = try uniqueMemberGeneratedName(self, member_infos.items, deco_base_name);
                    try prepareStage3OutputName(self, late_stage3_output_names, class_parent_scope, deco_vname);

                    if (is_static) has_static_decorators = true else has_instance_decorators = true;
                    try prepareStage3OutputName(
                        self,
                        late_stage3_output_names,
                        class_parent_scope,
                        if (is_static) "_staticExtraInitializers" else "_instanceExtraInitializers",
                    );

                    var names = try self.buildFieldInitNames(name_node_idx, decorated_key.temp);
                    const unique_initializers_name = try uniqueMemberGeneratedName(self, member_infos.items, names.init_name);
                    const unique_extra_initializers_name = try uniqueMemberGeneratedName(self, member_infos.items, names.extra_name);
                    self.allocator.free(names.init_name);
                    self.allocator.free(names.extra_name);
                    names.init_name = unique_initializers_name;
                    names.extra_name = unique_extra_initializers_name;
                    try prepareStage3OutputName(self, late_stage3_output_names, class_parent_scope, names.init_name);
                    try prepareStage3OutputName(self, late_stage3_output_names, class_parent_scope, names.extra_name);
                    field_init_name = names.init_name;

                    field_member_info_index = member_infos.items.len;
                    try member_infos.append(self.allocator, .{
                        .kind = "field",
                        .name_temp = decorated_key.temp,
                        .name_temp_identity = decorated_key.identity,
                        .name = name_node_idx,
                        .is_static = is_static,
                        .is_private = is_private_field,
                        .decorators = decos,
                        .initializers_name = names.init_name,
                        .extra_initializers_name = names.extra_name,
                        .deco_var_name = deco_vname,
                    });
                }

                // property를 decorator 없이 추가 (decorated면 초기값을 __runInitializers로 래핑)
                const raw_init = try self.visitNode(self.readNodeIdx(me, ast_mod.PropertyExtra.init));
                const new_init = if (field_init_name) |init_name| blk: {
                    // TypeScript 패턴: (runInit(this, _prevExtra), runInit(this, _x_initializers, val))
                    // 첫 field: _prevExtra = _instanceExtraInitializers
                    // 이후 field: _prevExtra = 이전 field의 _extraInitializers
                    const this_node = try self.ast.addNode(.{
                        .tag = .this_expression,
                        .span = zero_span,
                        .data = .{ .none = 0 },
                    });
                    const callee = try es_helpers.makeRuntimeHelperRef(self, "__runInitializers");
                    const init_arr = try es_helpers.makeSyntheticRef(self, init_name);
                    if (field_member_info_index) |member_info_index|
                        member_infos.items[member_info_index].initializers_field_ref = init_arr;
                    const init_call = if (!raw_init.isNone()) init_blk: {
                        const args = try self.ast.addNodeList(&.{ this_node, init_arr, raw_init });
                        break :init_blk try self.addExtraNode(.call_expression, zero_span, &.{
                            @backingInt(callee), args.start, args.len, 0,
                        });
                    } else init_blk: {
                        // 초기값 없어도 void 0을 명시적으로 전달 — __runInitializers가 arguments.length > 2를 체크
                        const void0 = try es_helpers.makeVoidZero(self, .{ .start = 0, .end = 0 });
                        const args = try self.ast.addNodeList(&.{ this_node, init_arr, void0 });
                        break :init_blk try self.addExtraNode(.call_expression, zero_span, &.{
                            @backingInt(callee), args.start, args.len, 0,
                        });
                    };

                    // instance field만 initializer 체이닝 적용 (static은 static block에서 처리)
                    if (!is_static) {
                        const prev_extra = last_instance_field_extra orelse "_instanceExtraInitializers";
                        var previous_extra_reference: NodeIndex = .none;
                        const result = try buildPiggybackedInitCall(
                            self,
                            prev_extra,
                            init_call,
                            &instance_extra_initializer_field_refs,
                            &previous_extra_reference,
                        );
                        if (last_instance_field_info_index) |previous_info_index| {
                            member_infos.items[previous_info_index].extra_initializers_chain_field_ref = previous_extra_reference;
                        }
                        if (field_member_info_index) |member_info_index| {
                            const info = member_infos.items[member_info_index];
                            if (info.extra_initializers_name) |extra_name| {
                                last_instance_field_extra = extra_name;
                                last_instance_field_info_index = member_info_index;
                            }
                        }
                        break :blk result;
                    } else {
                        const result = try runPendingStaticExtra(self, &pending_static_extra, init_call, class_parent_scope, &static_extra_refs);
                        if (field_member_info_index) |member_info_index| {
                            pending_static_extra = .{
                                .name = member_infos.items[member_info_index].extra_initializers_name.?,
                                .info_index = member_info_index,
                            };
                        }
                        break :blk result;
                    }
                } else if (is_static and (flags & type_only_property_flags) == 0)
                    try runPendingStaticExtra(self, &pending_static_extra, raw_init, class_parent_scope, &static_extra_refs)
                else
                    raw_init;
                const empty_list = try self.ast.addNodeList(&.{});
                const new_prop = try self.addExtraNode(.property_definition, member.span, &.{
                    @backingInt(new_key),
                    @backingInt(new_init),
                    flags,
                    empty_list.start,
                    empty_list.len,
                });
                try new_members.append(self.allocator, new_prop);
            } else if (member.tag == .accessor_property) {
                const flags = self.readU32(me, ast_mod.PropertyExtra.flags);
                const deco_start = self.readU32(me, ast_mod.PropertyExtra.deco_start);
                const deco_len = self.readU32(me, ast_mod.PropertyExtra.deco_len);
                const is_static = (flags & ast_mod.PropertyFlags.is_static) != 0;

                const key_idx = self.readNodeIdx(me, ast_mod.PropertyExtra.key);
                const decorated_key = try memoizeDecoratedKey(self, try self.visitNode(key_idx), deco_len > 0);
                const new_key = decorated_key.key;
                const new_init = try self.visitNode(self.readNodeIdx(me, ast_mod.PropertyExtra.init));
                const is_private_accessor = self.ast.getNode(key_idx).tag == .private_identifier;

                if (deco_len > 0) {
                    const name_node_idx = if (decorated_key.temp != null) .none else try self.memberKeyToStringLiteral(new_key);
                    const decos = try self.collectStage3Decorators(deco_start, deco_len);
                    const var_n = if (decorated_key.temp) |temp| self.ast.getText(temp) else extractCleanVarName(self, name_node_idx);
                    // `var_n` points into `string_table`, which later `addString` calls move.
                    const private_descriptor_name: ?[]const u8 = if (is_private_accessor)
                        try memberLocalName(self, "_private_{s}_descriptor", .{var_n})
                    else
                        null;
                    const deco_base_name = try memberLocalName(self, "_{s}_decorators", .{var_n});
                    defer self.allocator.free(deco_base_name);
                    const deco_vname = try uniqueMemberGeneratedName(self, member_infos.items, deco_base_name);
                    try prepareStage3OutputName(self, late_stage3_output_names, class_parent_scope, deco_vname);

                    if (is_static) has_static_decorators = true else has_instance_decorators = true;
                    try prepareStage3OutputName(
                        self,
                        late_stage3_output_names,
                        class_parent_scope,
                        if (is_static) "_staticExtraInitializers" else "_instanceExtraInitializers",
                    );

                    var names = try self.buildFieldInitNames(name_node_idx, decorated_key.temp);
                    const unique_initializers_name = try uniqueMemberGeneratedName(self, member_infos.items, names.init_name);
                    const unique_extra_initializers_name = try uniqueMemberGeneratedName(self, member_infos.items, names.extra_name);
                    self.allocator.free(names.init_name);
                    self.allocator.free(names.extra_name);
                    names.init_name = unique_initializers_name;
                    names.extra_name = unique_extra_initializers_name;
                    try prepareStage3OutputName(self, late_stage3_output_names, class_parent_scope, names.init_name);
                    try prepareStage3OutputName(self, late_stage3_output_names, class_parent_scope, names.extra_name);

                    const accessor_member_info_index = member_infos.items.len;
                    try member_infos.append(self.allocator, .{
                        .kind = "accessor",
                        .name = name_node_idx,
                        .name_temp = decorated_key.temp,
                        .name_temp_identity = decorated_key.identity,
                        .is_static = is_static,
                        .is_private = is_private_accessor,
                        .decorators = decos,
                        .initializers_name = names.init_name,
                        .extra_initializers_name = names.extra_name,
                        .deco_var_name = deco_vname,
                    });

                    // accessor → private backing field + getter + setter.
                    // PrivateNameAllocator 가 `_x_accessor_storage` → 이미 사용
                    // 중이면 `_x_accessor_storage2` 처럼 회피.
                    const storage_base = try memberLocalName(self, "_{s}_accessor_storage", .{var_n});
                    defer self.allocator.free(storage_base);
                    const storage_local = try private_name_allocator.makeUniqueName(storage_base);
                    defer self.allocator.free(storage_local);
                    const storage_name = try std.fmt.allocPrint(self.allocator, "#{s}", .{storage_local});
                    defer self.allocator.free(storage_name);
                    const storage_span = try self.ast.addString(storage_name);
                    const storage_key = try self.ast.addNode(.{
                        .tag = .private_identifier,
                        .span = storage_span,
                        .data = .{ .string_ref = storage_span },
                    });
                    // 초기값: TypeScript 패턴 — (runInit(this, _prevExtra), runInit(this, _x_initializers, val))
                    const init_val = blk: {
                        // Without an initializer the decorators' `init` still runs on
                        // `void 0` (`__runInitializers` checks `arguments.length > 2`).
                        const init_call = init_blk: {
                            const this_node = try self.ast.addNode(.{
                                .tag = .this_expression,
                                .span = zero_span,
                                .data = .{ .none = 0 },
                            });
                            const callee = try es_helpers.makeRuntimeHelperRef(self, "__runInitializers");
                            const init_arr_ref = try es_helpers.makeSyntheticRef(self, names.init_name);
                            member_infos.items[accessor_member_info_index].initializers_field_ref = init_arr_ref;
                            const value = if (new_init.isNone()) try es_helpers.makeVoidZero(self, zero_span) else new_init;
                            const args = try self.ast.addNodeList(&.{ this_node, init_arr_ref, value });
                            break :init_blk try self.addExtraNode(.call_expression, zero_span, &.{
                                @backingInt(callee), args.start, args.len, 0,
                            });
                        };

                        // instance accessor만 initializer 체이닝 적용
                        if (!is_static) {
                            const prev_extra = last_instance_field_extra orelse "_instanceExtraInitializers";
                            var previous_extra_reference: NodeIndex = .none;
                            const result = try buildPiggybackedInitCall(
                                self,
                                prev_extra,
                                init_call,
                                &instance_extra_initializer_field_refs,
                                &previous_extra_reference,
                            );
                            if (last_instance_field_info_index) |previous_info_index| {
                                member_infos.items[previous_info_index].extra_initializers_chain_field_ref = previous_extra_reference;
                            }
                            last_instance_field_extra = names.extra_name;
                            last_instance_field_info_index = accessor_member_info_index;
                            break :blk result;
                        } else {
                            const result = try runPendingStaticExtra(self, &pending_static_extra, init_call, class_parent_scope, &static_extra_refs);
                            pending_static_extra = .{ .name = names.extra_name, .info_index = accessor_member_info_index };
                            break :blk result;
                        }
                    };

                    const empty_decos = try self.ast.addNodeList(&.{});
                    const backing_field = try self.addExtraNode(.property_definition, member.span, &.{
                        @backingInt(storage_key),
                        @backingInt(init_val),
                        flags, // static 플래그 보존
                        empty_decos.start,
                        empty_decos.len,
                    });
                    try new_members.append(self.allocator, backing_field);

                    // get x() { return this.#_x_accessor_storage; }
                    // .private_field_expression 태그 필수 — .static_member_expression 으로 만들면
                    // transformer.zig:899 private field WeakMap dispatch 를 못 탐 (Stage 3 출력 재방문 경로에서만
                    // 우연히 동작하던 것을 안정화).
                    //
                    // 이전: public accessor 일 때 `data.string_ref` 를 가정하고 새
                    // identifier_reference 노드를 합성. computed key (`accessor ["x"]`)
                    // 처럼 다른 union variant (`unary.operand`) 를 가진 key 면
                    // garbage span 으로 합성돼 codegen 단계에서 slice panic 발화.
                    // 같은 NodeIndex 를 getter/setter 양쪽에서 공유 — codegen 은
                    // index 만 보고 emit 하므로 안전 — method-level decorator
                    // computed key path 와 동일 방향.
                    // These methods are synthesized after source semantic scopes
                    // exist, so register exact function and parameter bindings
                    // before later class lowering rewrites their references.
                    if (is_private_accessor) {
                        try buildPrivateAccessorDescriptor(
                            self,
                            &member_infos.items[accessor_member_info_index],
                            new_key,
                            storage_span,
                            is_static,
                            class_parent_scope,
                            late_stage3_output_names,
                            private_descriptor_name.?,
                            &new_members,
                        );
                    } else {
                        const return_expr = try makeThisPrivateField(self, storage_span);
                        const getter = try self.buildGetterMethod(new_key, return_expr, is_static, zero_span);
                        if (self.semantic_edit_enabled)
                            _ = try self.addGeneratedFunctionScope(class_parent_scope, getter);
                        try new_members.append(self.allocator, getter);
                    }

                    // set x(value) { this.#_x_accessor_storage = value; }
                    if (!is_private_accessor) {
                        const assign_target = try makeThisPrivateField(self, storage_span);
                        const setter_key = if (decorated_key.identity) |identity|
                            try decoratedKeyRead(self, identity)
                        else
                            new_key;
                        const setter = try self.buildSetterMethodWithHandles(setter_key, assign_target, is_static, zero_span);
                        if (self.semantic_edit_enabled) {
                            const setter_scope = try self.addGeneratedFunctionScope(class_parent_scope, setter.method);
                            const parameter_span = self.ast.getNode(setter.parameter).span;
                            const parameter_symbol = (try self.declareSyntheticInScope(
                                setter.parameter,
                                parameter_span,
                                .parameter,
                                setter_scope,
                            )) orelse return giveUp(self, "Stage 3 accessor setter has no exact parameter SymbolId", .{});
                            try self.addSyntheticRefInScope(setter.value_reference, parameter_symbol, setter_scope, .{ .read = true });
                        }
                        try new_members.append(self.allocator, setter.method);
                    }
                } else {
                    // decorator 없는 accessor → 그대로 유지
                    const empty_list = try self.ast.addNodeList(&.{});
                    const new_acc = try self.addExtraNode(.accessor_property, member.span, &.{
                        @backingInt(new_key),
                        @backingInt(new_init),
                        flags,
                        empty_list.start,
                        empty_list.len,
                    });
                    try new_members.append(self.allocator, new_acc);
                }
            } else {
                if (member.tag == .static_block)
                    try flushStaticExtra(self, &pending_static_extra, &new_members, class_parent_scope, &static_extra_refs);
                // static_block 등 그대로 방문하여 추가
                const visited = try self.visitNode(member_idx);
                if (!visited.isNone()) {
                    try new_members.append(self.allocator, visited);
                }
            }
        }
        try flushStaticExtra(self, &pending_static_extra, &new_members, class_parent_scope, &static_extra_refs);
    }

    // ---- IIFE 구조 생성 ----
    // 전체 출력:
    //   let Foo = (() => {
    //     let _classDecorators = [...]; ...
    //     var Foo = class [extends Super] { ... };
    //     return Foo = _classThis;
    //   })();

    // __esDecorate 호출 목록 (static {} 블록에 넣을 것)
    var static_block_stmts: std.ArrayList(NodeIndex) = .empty;
    defer static_block_stmts.deinit(self.allocator);
    var metadata_block_scope: ScopeId = .none;
    var metadata_refs: std.ArrayList(NodeIndex) = .empty;
    defer metadata_refs.deinit(self.allocator);
    var static_extra_initializer_refs: std.ArrayList(NodeIndex) = .empty;
    defer static_extra_initializer_refs.deinit(self.allocator);
    var instance_extra_initializer_block_refs: std.ArrayList(NodeIndex) = .empty;
    defer instance_extra_initializer_block_refs.deinit(self.allocator);
    var instance_extra_initializer_constructor_ref: NodeIndex = .none;
    var instance_extra_initializer_constructor_scope: ScopeId = .none;
    var class_decorator_refs: std.ArrayList(NodeIndex) = .empty;
    defer class_decorator_refs.deinit(self.allocator);
    var class_descriptor_write_refs: std.ArrayList(NodeIndex) = .empty;
    defer class_descriptor_write_refs.deinit(self.allocator);
    var class_descriptor_read_refs: std.ArrayList(NodeIndex) = .empty;
    defer class_descriptor_read_refs.deinit(self.allocator);
    var class_extra_initializers_refs: std.ArrayList(NodeIndex) = .empty;
    defer class_extra_initializers_refs.deinit(self.allocator);
    var class_this_initialization_refs: std.ArrayList(NodeIndex) = .empty;
    defer class_this_initialization_refs.deinit(self.allocator);
    var class_this_initialization_read_refs: std.ArrayList(NodeIndex) = .empty;
    defer class_this_initialization_read_refs.deinit(self.allocator);
    var class_this_static_write_refs: std.ArrayList(NodeIndex) = .empty;
    defer class_this_static_write_refs.deinit(self.allocator);
    var class_this_static_read_refs: std.ArrayList(NodeIndex) = .empty;
    defer class_this_static_read_refs.deinit(self.allocator);
    var class_this_return_refs: std.ArrayList(NodeIndex) = .empty;
    defer class_this_return_refs.deinit(self.allocator);
    var class_name_write_refs: std.ArrayList(NodeIndex) = .empty;
    defer class_name_write_refs.deinit(self.allocator);
    var class_this_initialization_scope: ScopeId = .none;

    // IIFE 내부 let 선언 목록
    var iife_stmts: std.ArrayList(NodeIndex) = .empty;
    defer iife_stmts.deinit(self.allocator);

    // _classThis 변수
    const class_this_late_output_name = late_standalone_output_names or late_graph_output_names;
    const class_this_name = if (class_this_late_output_name)
        try es_helpers.deferSyntheticOutputName(self, "_classThis")
    else
        try es_helpers.resolveSyntheticNameAvoidingDynamicEval(self, "_classThis", class_parent_scope);
    const classThis_span = try self.ast.addString(class_this_name);
    if (class_deco_len > 0) {
        inline for (.{ "_classDecorators", "_classDescriptor", "_classExtraInitializers" }) |name| {
            try prepareStage3OutputName(self, late_stage3_output_names, class_parent_scope, name);
        }
    }

    // static { _classThis = this; }
    {
        const classThis_ref = try es_helpers.makeExactSyntheticRefFromSpan(self, classThis_span);
        try class_this_initialization_refs.append(self.allocator, classThis_ref);
        const this_node = try self.ast.addNode(.{
            .tag = .this_expression,
            .span = zero_span,
            .data = .{ .none = 0 },
        });
        const assign = try self.ast.addNode(.{
            .tag = .assignment_expression,
            .span = zero_span,
            .data = .{ .binary = .{ .left = classThis_ref, .right = this_node, .flags = 0 } },
        });
        const assign_stmt = try self.ast.addNode(.{
            .tag = .expression_statement,
            .span = zero_span,
            .data = .{ .unary = .{ .operand = assign, .flags = 0 } },
        });
        // `export default @d class {}` is named "default" before its
        // decorators run (`ctx.name`), as tsc does; the wrapper `var _Class`
        // would name it `_Class` (#5669). Lowered ES5/ES2015 classes are named
        // by the class lowering already, which this call agrees with.
        // An anonymous class expression takes its NamedEvaluation name the
        // same way (`const Anon = @d class {}` is "Anon", tsc alike, #4811).
        // A class lowering names a lowered class from the same record itself.
        const anonymous_name: ?Span = if (!class_name_origin.isNone())
            null
        else if (source_idx == self.default_export_operand)
            try self.ast.addString("default")
        else if (self.options.unsupported.class or stage3OutputNeedsClassLowering(self))
            null
        else if (self.class_inferred_names.get(@backingInt(source_idx))) |inferred|
            (if (inferred.end > inferred.start) inferred else null)
        else
            null;
        const name_stmt = if (anonymous_name) |name_span| blk: {
            const class_this_read = try es_helpers.makeExactSyntheticRefFromSpan(self, classThis_span);
            try class_this_initialization_read_refs.append(self.allocator, class_this_read);
            const callee = try es_helpers.makeRuntimeHelperRef(self, "__setFunctionName");
            const name_literal = try es_helpers.buildQuotedKeyLiteral(self, name_span);
            const call = try es_helpers.makeCallExpr(self, callee, &.{ class_this_read, name_literal }, zero_span);
            break :blk try es_helpers.makeExprStmt(self, call, zero_span);
        } else NodeIndex.none;
        const static_body_list = if (name_stmt.isNone())
            try self.ast.addNodeList(&.{assign_stmt})
        else
            try self.ast.addNodeList(&.{ assign_stmt, name_stmt });
        const static_body = try self.ast.addNode(.{
            .tag = .block_statement,
            .span = zero_span,
            .data = .{ .list = static_body_list },
        });
        const static_block = try @import("../generated_static_block.zig").create(self, class_parent_scope, static_body, zero_span);
        class_this_initialization_scope = static_block.scope;
        try new_members.insert(self.allocator, 0, static_block.node);
    }

    // _metadata 선언 + member __esDecorate 호출 + class __esDecorate 호출
    // → 2번째 static { } 블록에 모두 넣기

    // const _metadata = typeof Symbol === "function" && Symbol.metadata ? Object.create(null) : void 0;
    const metadata_late_output_name = late_standalone_output_names or late_graph_output_names;
    const metadata_name = if (metadata_late_output_name)
        try es_helpers.deferSyntheticOutputName(self, "_metadata")
    else
        try es_helpers.resolveSyntheticNameAvoidingDynamicEval(self, "_metadata", class_parent_scope);
    const metadata_decl = try self.buildMetadataDecl(metadata_name);
    const metadata_binding = generatedLetBinding(self, metadata_decl);
    try static_block_stmts.append(self.allocator, metadata_decl);

    // TC39 스펙 decorator 순서:
    // 1단계: 모든 member decorator 식을 **소스 순서**로 평가하여 변수에 저장
    // 2단계: __esDecorate를 **스펙 순서**로 호출
    //   (static non-field → instance non-field → static field → instance field)

    // 1단계: 소스 순서로 식 평가 → _name_decorators = [dec1, dec2];
    for (member_infos.items) |*info| {
        if (info.deco_var_name) |vname| {
            const deco_list = try self.ast.addNodeList(info.decorators);
            const deco_arr = try self.ast.addNode(.{
                .tag = .array_expression,
                .span = zero_span,
                .data = .{ .list = deco_list },
            });
            const var_ref = try es_helpers.makeSyntheticRef(self, vname);
            info.deco_assignment_ref = var_ref;
            const assign = try self.ast.addNode(.{
                .tag = .assignment_expression,
                .span = zero_span,
                .data = .{ .binary = .{ .left = var_ref, .right = deco_arr, .flags = 0 } },
            });
            try static_block_stmts.append(self.allocator, try es_helpers.makeExprStmt(self, assign, zero_span));
        }
    }

    // 2단계: 스펙 순서로 __esDecorate 호출
    const is_non_field = struct {
        fn check(kind: []const u8) bool {
            return !std.mem.eql(u8, kind, "field");
        }
    }.check;
    // [is_static, is_non_field] — 4 pass: static non-field → instance non-field → static field → instance field
    const passes = [_][2]bool{ .{ true, true }, .{ false, true }, .{ true, false }, .{ false, false } };
    for (passes) |pass| {
        const want_static = pass[0];
        const want_non_field = pass[1];
        for (member_infos.items) |*info| {
            if (info.is_static == want_static and is_non_field(info.kind) == want_non_field) {
                try self.appendEsDecorateStmt(
                    &static_block_stmts,
                    info,
                    &metadata_refs,
                    &static_extra_initializer_refs,
                    &instance_extra_initializer_block_refs,
                    &info.deco_apply_ref,
                );
            }
        }
    }

    // class decorator __esDecorate 호출 (식 평가는 이미 IIFE 최상단 let 선언에서 완료)
    if (class_deco_len > 0) {
        const class_call = try self.buildClassEsDecorateCall(
            classThis_span,
            &metadata_refs,
            &class_decorator_refs,
            &class_descriptor_write_refs,
            &class_extra_initializers_refs,
            &class_this_static_read_refs,
        );
        const class_call_stmt = try self.ast.addNode(.{
            .tag = .expression_statement,
            .span = zero_span,
            .data = .{ .unary = .{ .operand = class_call, .flags = 0 } },
        });
        try static_block_stmts.append(self.allocator, class_call_stmt);

        // Foo = _classThis = _classDescriptor.value;
        const reassign = try self.buildClassReassign(
            class_name_text,
            inner_binding,
            classThis_span,
            &class_descriptor_read_refs,
            &class_this_static_write_refs,
            &class_name_write_refs,
        );
        try static_block_stmts.append(self.allocator, reassign);
    }

    // if (_metadata) Object.defineProperty(_classThis, Symbol.metadata, { enumerable: true, configurable: true, writable: true, value: _metadata });
    {
        const metadata_define = try self.buildMetadataDefineProperty(classThis_span, &metadata_refs, &class_this_static_read_refs);
        try static_block_stmts.append(self.allocator, metadata_define);
    }

    // static { __runInitializers(_classThis, _classExtraInitializers); } — class
    // extra initializers run once the class is fully defined: after every
    // static element (tsc, #5712).
    var class_extra_run_refs: std.ArrayList(NodeIndex) = .empty;
    defer class_extra_run_refs.deinit(self.allocator);
    var class_this_run_refs: std.ArrayList(NodeIndex) = .empty;
    defer class_this_run_refs.deinit(self.allocator);
    var class_extra_run_scope: ScopeId = .none;
    if (class_deco_len > 0) {
        const run_init = try self.buildRunInitializersCall(
            classThis_span,
            "_classExtraInitializers",
            &class_extra_run_refs,
            &class_this_run_refs,
        );
        const run_init_stmt = try self.ast.addNode(.{
            .tag = .expression_statement,
            .span = zero_span,
            .data = .{ .unary = .{ .operand = run_init, .flags = 0 } },
        });
        const run_body = try self.ast.addNode(.{
            .tag = .block_statement,
            .span = zero_span,
            .data = .{ .list = try self.ast.addNodeList(&.{run_init_stmt}) },
        });
        const static_block = try @import("../generated_static_block.zig").create(self, class_parent_scope, run_body, zero_span);
        class_extra_run_scope = static_block.scope;
        try new_members.append(self.allocator, static_block.node);
    }

    // 2번째 static { } 블록 생성
    if (static_block_stmts.items.len > 0) {
        const sb_body_list = try self.ast.addNodeList(static_block_stmts.items);
        const sb_body = try self.ast.addNode(.{
            .tag = .block_statement,
            .span = zero_span,
            .data = .{ .list = sb_body_list },
        });
        const static_block = try @import("../generated_static_block.zig").create(self, class_parent_scope, sb_body, zero_span);
        metadata_block_scope = static_block.scope;
        // 첫 static block 뒤에 삽입 (index 1)
        try new_members.insert(self.allocator, 1, static_block.node);
    }

    // Computed member key reads in the context object live in this generated
    // static block. The access callbacks are its nested functions; their
    // parameter and key references were attached to their exact function
    // scopes when each callback was created.
    if (self.semantic_edit_enabled) {
        if (metadata_block_scope.isNone()) return giveUp(self, "Stage 3 member decorators have no metadata block scope", .{});
        for (member_infos.items) |*info| {
            if (!info.name_temp_context_ref.isNone()) {
                try stage3_helpers.attachNameTempReference(
                    self,
                    info.name_temp_identity,
                    info.name_temp,
                    info.name_temp_context_ref,
                    metadata_block_scope,
                );
            }
            for (info.access_function_scopes) |scope| {
                if (!scope.isNone()) try self.reparentGeneratedScope(scope, metadata_block_scope);
            }
            // The decorator expressions run inside the same block. ES5 output
            // flattens that block, so there the class lowering moves them.
            if (!self.options.unsupported.class) for (info.decorators) |expression| {
                const strict_context = @import("../class_strict_context.zig");
                try strict_context.moveInitializerScopes(self, expression, class_parent_scope, class_parent_scope, metadata_block_scope);
                try strict_context.moveSourceReferences(self, expression, class_parent_scope, class_parent_scope, metadata_block_scope);
            };
        }
    }

    // The declaration may avoid a name that a direct eval spells. Every read
    // uses that same spelling.
    const metadata_spelling = self.ast.getNode(metadata_binding).data.string_ref;
    for (metadata_refs.items) |reference|
        self.ast.nodes.items[@backingInt(reference)].data.string_ref = metadata_spelling;

    // Metadata references are recorded as exact nodes by their builders. Once
    // the generated static-block scope is known, bind those handles directly.
    if (self.semantic_edit_enabled) {
        if (metadata_block_scope.isNone()) return giveUp(self, "Stage 3 metadata has no output block scope", .{});
        const metadata_symbol = (try self.declareSyntheticInScope(
            metadata_binding,
            self.ast.getNode(metadata_binding).span,
            .variable_const,
            metadata_block_scope,
        )) orelse return giveUp(self, "Stage 3 metadata binding has no SymbolId", .{});
        try self.stage3_metadata_binding_ids.put(self.allocator, @backingInt(metadata_binding), metadata_symbol);
        try markLateStage3OutputSymbol(
            self,
            metadata_late_output_name,
            late_graph_output_names,
            metadata_symbol,
            .stage3_metadata_binding,
            "_metadata",
        );
        for (metadata_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, metadata_symbol, metadata_block_scope, .{ .read = true });
        }
    }

    // constructor에 __runInitializers 삽입
    // TypeScript 패턴:
    //   - field/accessor decorator 있을 때: constructor 앞에 마지막 field의 _extraInitializers 삽입
    //     (_instanceExtraInitializers는 첫 field 초기화에 piggyback됨)
    //   - field/accessor decorator 없을 때: constructor 앞에 _instanceExtraInitializers 삽입
    if (has_instance_decorators) {
        // constructor에 삽입할 initializer 이름 결정
        const ctor_init_name = last_instance_field_extra orelse "_instanceExtraInitializers";

        const this_node = try self.ast.addNode(.{
            .tag = .this_expression,
            .span = zero_span,
            .data = .{ .none = 0 },
        });
        var run_init_reference: NodeIndex = .none;
        const run_init = try self.buildRunInitializersCall2(this_node, ctor_init_name, &run_init_reference);
        const run_init_stmt = try self.ast.addNode(.{
            .tag = .expression_statement,
            .span = zero_span,
            .data = .{ .unary = .{ .operand = run_init, .flags = 0 } },
        });

        const has_super = !super_idx.isNone();

        if (has_constructor) {
            // new_members에서 constructor를 key 기반으로 탐색 (static block 삽입에 무관)
            for (new_members.items, 0..) |member_node_idx, mi| {
                const m = self.ast.getNode(member_node_idx);
                if (m.tag != .method_definition) continue;
                const m_flags = self.readU32(m.data.extra, ast_mod.MethodExtra.flags);
                // static/getter/setter 중 하나라도 있으면 skip (plain instance constructor 아님)
                const non_ctor_mask = ast_mod.MethodFlags.is_static | ast_mod.MethodFlags.is_getter | ast_mod.MethodFlags.is_setter;
                if ((m_flags & non_ctor_mask) != 0) continue;
                const m_key_idx = self.readNodeIdx(m.data.extra, 0);
                if (m_key_idx.isNone()) continue;
                const m_key = self.ast.getNode(m_key_idx);
                if (m_key.tag != .identifier_reference and m_key.tag != .binding_identifier) continue;
                if (!std.mem.eql(u8, self.ast.getText(m_key.data.string_ref), "constructor")) continue;

                const old_body_idx = self.readNodeIdx(m.data.extra, 2);
                const new_body_ctor = if (has_super)
                    try insertAfterSuperCall(self, old_body_idx, run_init_stmt)
                else
                    try self.prependStatementsToBody(old_body_idx, &.{run_init_stmt});
                const empty_decos = try self.ast.addNodeList(&.{});
                // method_definition: [key(0), params(1), body(2), flags(3), deco_start(4), deco_len(5)]
                const new_ctor_method = try self.addExtraNode(.method_definition, m.span, &.{
                    self.readU32(m.data.extra, 0), // key
                    self.readU32(m.data.extra, 1), // params (formal_parameters idx)
                    @backingInt(new_body_ctor),
                    self.readU32(m.data.extra, 3), // flags
                    empty_decos.start,
                    empty_decos.len,
                });
                try self.remapCopiedScopeOwner(member_node_idx, new_ctor_method);
                new_members.items[mi] = new_ctor_method;
                if (self.semantic_edit_enabled and std.mem.eql(u8, ctor_init_name, "_instanceExtraInitializers")) {
                    instance_extra_initializer_constructor_ref = run_init_reference;
                    instance_extra_initializer_constructor_scope = self.outputOwnedScope(new_ctor_method) orelse
                        return giveUp(self, "Stage 3 instance extra initializer constructor has no output scope", .{});
                } else if (self.semantic_edit_enabled) {
                    if (last_instance_field_info_index) |member_info_index| {
                        member_infos.items[member_info_index].extra_initializers_chain_constructor_ref = run_init_reference;
                        member_infos.items[member_info_index].extra_initializers_constructor_scope = self.outputOwnedScope(new_ctor_method) orelse
                            return giveUp(self, "Stage 3 member extra initializer constructor has no output scope", .{});
                    }
                }
                break;
            }
        } else {
            // 합성 constructor: derived면 `constructor(...args) { super(...args); __runInitializers(...); }`,
            // 아니면 `constructor() { __runInitializers(...); }`. super stmt는 scratch에 push, params는 반환.
            const stmts_scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(stmts_scratch_top);

            var super_shell: ?class_member_helpers.SuperSpreadArgsShell = null;
            const ctor_params_node: NodeIndex = if (has_super) blk: {
                const shell = try buildSuperSpreadArgsShell(self, class_parent_scope);
                super_shell = shell;
                try self.scratch.append(self.allocator, shell.super_stmt);
                break :blk shell.params_node;
            } else blk: {
                const empty_params = try self.ast.addNodeList(&.{});
                break :blk try self.ast.addFormalParameters(empty_params, zero_span);
            };
            try self.scratch.append(self.allocator, run_init_stmt);

            const ctor_body_list = try self.ast.addNodeList(self.scratch.items[stmts_scratch_top..]);
            const ctor_body = try self.ast.addNode(.{
                .tag = .block_statement,
                .span = zero_span,
                .data = .{ .list = ctor_body_list },
            });
            const ctor_key = try es_helpers.makePropertyName(self, "constructor");
            const empty_decos = try self.ast.addNodeList(&.{});
            const ctor_method = try self.addExtraNode(.method_definition, zero_span, &.{
                @backingInt(ctor_key),
                @backingInt(ctor_params_node),
                @backingInt(ctor_body),
                0, // flags (no static/getter/setter)
                empty_decos.start,
                empty_decos.len,
            });
            if (super_shell) |shell|
                try class_member_helpers.bindSuperSpreadArgs(self, ctor_method, class_parent_scope, shell.args_binding, shell.args_ref);
            if (self.semantic_edit_enabled) {
                if (self.outputOwnedScope(ctor_method) == null)
                    _ = try self.addGeneratedFunctionScope(class_parent_scope, ctor_method);
                if (std.mem.eql(u8, ctor_init_name, "_instanceExtraInitializers")) {
                    instance_extra_initializer_constructor_ref = run_init_reference;
                    instance_extra_initializer_constructor_scope = self.outputOwnedScope(ctor_method) orelse
                        return giveUp(self, "Stage 3 instance extra initializer constructor has no output scope", .{});
                } else if (last_instance_field_info_index) |member_info_index| {
                    member_infos.items[member_info_index].extra_initializers_chain_constructor_ref = run_init_reference;
                    member_infos.items[member_info_index].extra_initializers_constructor_scope = self.outputOwnedScope(ctor_method) orelse
                        return giveUp(self, "Stage 3 member extra initializer constructor has no output scope", .{});
                }
            }
            try new_members.append(self.allocator, ctor_method);
        }
    }

    // 새 class body 생성
    const new_body_list = try self.ast.addNodeList(new_members.items);
    const new_body = try self.ast.addNode(.{
        .tag = .class_body,
        .span = zero_span,
        .data = .{ .list = new_body_list },
    });

    // var Foo = class [extends Super] { ... } (decorator 없이, 이름 제거)
    // class body 내의 이름 바인딩은 const이므로, static { } 블록에서 Foo = ... 재대입이 불가.
    // TypeScript와 동일하게 class expression에 이름을 제거하여 외부 var Foo를 참조하게 한다.
    const new_super = try self.visitNode(super_idx);
    const empty_decos = try self.ast.addNodeList(&.{});
    const inner_class = try self.addExtraNode(.class_expression, node.span, &.{
        none,              @backingInt(new_super), @backingInt(new_body),
        none,              0,                      0,
        empty_decos.start, empty_decos.len,
    });
    try self.remapCopiedScopeOwner(source_idx, inner_class);
    // `var Foo = class {…}` names the class "Foo"; a later class lowering binds
    // it to a generated name, so it restores this one (#4811).
    if (!class_name_origin.isNone())
        try self.class_inferred_names.put(self.allocator, @backingInt(inner_class), self.ast.getNode(name_idx).data.string_ref);
    // The rewritten class is intentionally anonymous: the source class-self
    // symbol belongs to the wrapper's `var Foo`, not the ES5 `_Class` helper.
    if (self.semantic_edit_enabled and !class_name_origin.isNone())
        try self.generated_class_self_relocated_to_wrapper.put(self.allocator, @backingInt(inner_class), {});

    // IIFE 내부: var Foo = class { ... }; 선언과 재대입은 위에서 만든 exact binding을 공유한다.
    const inner_declarator = try self.addExtraNode(.variable_declarator, zero_span, &.{
        @backingInt(inner_binding), none, @backingInt(inner_class),
    });
    const inner_decl_list = try self.ast.addNodeList(&.{inner_declarator});
    const inner_var_decl = try self.addExtraNode(.variable_declaration, zero_span, &.{
        0, inner_decl_list.start, inner_decl_list.len, // 0 = var
    });
    try iife_stmts.append(self.allocator, inner_var_decl);

    // return Foo = _classThis;
    const return_name = try self.makeIdentifierRefWithSymbol(inner_name_span, inner_binding);
    const classThis_ref2 = try es_helpers.makeExactSyntheticRefFromSpan(self, classThis_span);
    try class_this_return_refs.append(self.allocator, classThis_ref2);
    const return_assign = try self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = zero_span,
        .data = .{ .binary = .{ .left = return_name, .right = classThis_ref2, .flags = 0 } },
    });
    const return_stmt = try self.ast.addNode(.{
        .tag = .return_statement,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = return_assign, .flags = 0 } },
    });
    try iife_stmts.append(self.allocator, return_stmt);

    // IIFE body: { let _classDecorators = ...; ... var Foo = class { ... }; return ...; }
    // let 선언들을 iife_stmts 앞에 삽입
    var all_iife_stmts: std.ArrayList(NodeIndex) = .empty;
    defer all_iife_stmts.deinit(self.allocator);

    // let 선언 생성
    var class_decorators_binding: NodeIndex = .none;
    var class_descriptor_binding: NodeIndex = .none;
    var class_extra_initializers_binding: NodeIndex = .none;
    var class_this_binding: NodeIndex = .none;
    var static_extra_initializers_binding: NodeIndex = .none;
    var instance_extra_initializers_binding: NodeIndex = .none;
    const let_decls = try self.buildStage3LetDeclarations(
        class_deco_start,
        class_deco_len,
        member_infos.items,
        has_instance_decorators,
        has_static_decorators,
        class_this_name,
        &class_decorators_binding,
        &class_descriptor_binding,
        &class_extra_initializers_binding,
        &class_this_binding,
        &static_extra_initializers_binding,
        &instance_extra_initializers_binding,
    );
    var directly_bound_member_set: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer directly_bound_member_set.deinit(self.allocator);
    for (member_infos.items) |info| {
        if (!info.deco_binding.isNone()) try directly_bound_member_set.put(self.allocator, @backingInt(info.deco_binding), {});
        if (!info.descriptor_binding.isNone()) try directly_bound_member_set.put(self.allocator, @backingInt(info.descriptor_binding), {});
        if (!info.initializers_binding.isNone()) try directly_bound_member_set.put(self.allocator, @backingInt(info.initializers_binding), {});
        if (!info.extra_initializers_binding.isNone()) try directly_bound_member_set.put(self.allocator, @backingInt(info.extra_initializers_binding), {});
    }
    if (!instance_extra_initializers_binding.isNone())
        try directly_bound_member_set.put(self.allocator, @backingInt(instance_extra_initializers_binding), {});
    var unregistered_stage3_let_bindings: std.ArrayList(NodeIndex) = .empty;
    defer unregistered_stage3_let_bindings.deinit(self.allocator);
    var class_decorators_declaration: NodeIndex = .none;
    for (let_decls) |declaration| {
        const binding = generatedLetBinding(self, declaration);
        if (binding == class_decorators_binding) class_decorators_declaration = declaration;
        if (binding != class_decorators_binding and binding != class_descriptor_binding and
            binding != class_extra_initializers_binding and binding != class_this_binding and
            binding != static_extra_initializers_binding and !directly_bound_member_set.contains(@backingInt(binding)))
        {
            try unregistered_stage3_let_bindings.append(self.allocator, binding);
        }
    }
    try all_iife_stmts.appendSlice(self.allocator, let_decls);
    self.allocator.free(let_decls);
    if (self.semantic_edit_enabled and unregistered_stage3_let_bindings.items.len != 0) {
        const binding = unregistered_stage3_let_bindings.items[0];
        return giveUp(
            self,
            "Stage 3 generated local {s} has no direct SymbolId registration",
            .{self.ast.getText(self.ast.getNode(binding).data.string_ref)},
        );
    }

    // var Foo = class { ... }; + return ...;
    try all_iife_stmts.appendSlice(self.allocator, iife_stmts.items);

    const iife_body_list = try self.ast.addNodeList(all_iife_stmts.items);
    const iife_body = try self.ast.addNode(.{
        .tag = .block_statement,
        .span = zero_span,
        .data = .{ .list = iife_body_list },
    });

    // () => { ... }
    // arrow_function_expression: extra = [params(0), body(1), flags]
    // params = .none → codegen이 "()" 출력
    const arrow = try self.addExtraNode(.arrow_function_expression, zero_span, &.{
        none, // params = .none (빈 파라미터)
        @backingInt(iife_body),
        0, // flags (not async)
    });
    const source_class_scope = class_parent_scope;
    const outer_scope = self.outputScopeParent(source_class_scope);
    const arrow_scope = try self.addGeneratedFunctionScope(outer_scope, arrow);
    if (self.semantic_edit_enabled and !class_decorators_declaration.isNone()) {
        // The class decorator expressions now run inside the wrapper function.
        const strict_context = @import("../class_strict_context.zig");
        try strict_context.moveInitializerScopes(self, class_decorators_declaration, outer_scope, outer_scope, arrow_scope);
        try strict_context.moveSourceReferences(self, class_decorators_declaration, outer_scope, outer_scope, arrow_scope);
    }
    try self.reparentGeneratedScope(source_class_scope, arrow_scope);
    try self.moveBindingToOutputScope(inner_binding, arrow_scope);
    if (self.semantic_edit_enabled) {
        // Anonymous/default decorated classes have a wrapper-local `var` in
        // addition to the distinct ES5 constructor self binding. Register the
        // wrapper storage at its actual output scope before attaching writes.
        if (class_name_origin.isNone()) {
            const wrapper_id = try self.declareSyntheticInScope(inner_binding, node.span, .variable_var, arrow_scope) orelse
                return giveUp(self, "Stage 3 anonymous class wrapper binding has no SymbolId", .{});
            markStandaloneLateStage3Symbol(self, anonymous_late_name, wrapper_id, .anonymous_class_export_binding);
        }
        const inner_symbol_id = self.getSymbolIdAt(inner_binding) orelse
            return giveUp(self, "Stage 3 class wrapper binding has no exact SymbolId", .{});
        try attachClassNameWrite(self, return_name, inner_symbol_id, arrow_scope);
        if (!class_name_origin.isNone() and !class_decorators_declaration.isNone()) {
            if (self.getSymbolIdAt(class_name_origin)) |outer_symbol_id|
                try rebindReferences(self, class_decorators_declaration, outer_symbol_id, inner_symbol_id);
        }
        if (class_name_write_refs.items.len > 0) {
            if (metadata_block_scope.isNone()) return giveUp(self, "Stage 3 class reassign has no output scope", .{});
            for (class_name_write_refs.items) |reference| {
                try attachClassNameWrite(self, reference, inner_symbol_id, metadata_block_scope);
            }
        }
    }

    // `_classDecorators` is bound in the class decorator wrapper IIFE and read
    // by its generated static-block call. Keep its exact handles.
    if (self.semantic_edit_enabled and !class_decorators_binding.isNone()) {
        const class_decorators_symbol = (try self.declareSyntheticInScope(
            class_decorators_binding,
            self.ast.getNode(class_decorators_binding).span,
            .variable_let,
            arrow_scope,
        )) orelse return giveUp(self, "Stage 3 class decorators binding has no SymbolId", .{});
        try markLateStage3OutputSymbol(
            self,
            late_standalone_output_names or late_graph_output_names,
            late_graph_output_names,
            class_decorators_symbol,
            .stage3_class_decorator_binding,
            "_classDecorators",
        );
        if (metadata_block_scope.isNone()) return giveUp(self, "Stage 3 class decorator has no output static block scope", .{});
        for (class_decorator_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, class_decorators_symbol, metadata_block_scope, .{ .read = true });
        }
    }
    if (self.semantic_edit_enabled and !class_descriptor_binding.isNone()) {
        const class_descriptor_symbol = (try self.declareSyntheticInScope(
            class_descriptor_binding,
            self.ast.getNode(class_descriptor_binding).span,
            .variable_let,
            arrow_scope,
        )) orelse return giveUp(self, "Stage 3 class descriptor binding has no SymbolId", .{});
        try markLateStage3OutputSymbol(
            self,
            late_standalone_output_names or late_graph_output_names,
            late_graph_output_names,
            class_descriptor_symbol,
            .stage3_class_decorator_binding,
            "_classDescriptor",
        );
        if (metadata_block_scope.isNone()) return giveUp(self, "Stage 3 class descriptor has no output static block scope", .{});
        for (class_descriptor_write_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, class_descriptor_symbol, metadata_block_scope, .{ .write = true });
        }
        for (class_descriptor_read_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, class_descriptor_symbol, metadata_block_scope, .{ .read = true });
        }
    }
    if (self.semantic_edit_enabled and !class_extra_initializers_binding.isNone()) {
        const class_extra_initializers_symbol = (try self.declareSyntheticInScope(
            class_extra_initializers_binding,
            self.ast.getNode(class_extra_initializers_binding).span,
            .variable_let,
            arrow_scope,
        )) orelse return giveUp(self, "Stage 3 class extra initializers binding has no SymbolId", .{});
        try markLateStage3OutputSymbol(
            self,
            late_standalone_output_names or late_graph_output_names,
            late_graph_output_names,
            class_extra_initializers_symbol,
            .stage3_class_decorator_binding,
            "_classExtraInitializers",
        );
        if (metadata_block_scope.isNone()) return giveUp(self, "Stage 3 class extra initializers has no output static block scope", .{});
        for (class_extra_initializers_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, class_extra_initializers_symbol, metadata_block_scope, .{ .read = true });
        }
        for (class_extra_run_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, class_extra_initializers_symbol, class_extra_run_scope, .{ .read = true });
        }
    }
    if (self.semantic_edit_enabled and !class_this_binding.isNone()) {
        const class_this_symbol = (try self.declareSyntheticInScope(
            class_this_binding,
            self.ast.getNode(class_this_binding).span,
            .variable_let,
            arrow_scope,
        )) orelse return giveUp(self, "Stage 3 class this binding has no SymbolId", .{});
        try markLateStage3OutputSymbol(
            self,
            class_this_late_output_name,
            late_graph_output_names,
            class_this_symbol,
            .stage3_class_this_binding,
            "_classThis",
        );
        if (class_this_initialization_scope.isNone()) return giveUp(self, "Stage 3 class this has no initialization block scope", .{});
        for (class_this_initialization_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, class_this_symbol, class_this_initialization_scope, .{ .write = true });
        }
        for (class_this_initialization_read_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, class_this_symbol, class_this_initialization_scope, .{ .read = true });
        }
        for (class_this_static_write_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, class_this_symbol, metadata_block_scope, .{ .write = true });
        }
        for (class_this_static_read_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, class_this_symbol, metadata_block_scope, .{ .read = true });
        }
        for (class_this_run_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, class_this_symbol, class_extra_run_scope, .{ .read = true });
        }
        for (class_this_return_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, class_this_symbol, arrow_scope, .{ .read = true });
        }
    }
    if (self.semantic_edit_enabled and !static_extra_initializers_binding.isNone()) {
        const static_extra_initializers_symbol = (try self.declareSyntheticInScope(
            static_extra_initializers_binding,
            self.ast.getNode(static_extra_initializers_binding).span,
            .variable_let,
            arrow_scope,
        )) orelse return giveUp(self, "Stage 3 static extra initializers binding has no SymbolId", .{});
        try markLateStage3OutputSymbol(
            self,
            late_standalone_output_names or late_graph_output_names,
            late_graph_output_names,
            static_extra_initializers_symbol,
            .stage3_member_decorator_binding,
            "_staticExtraInitializers",
        );
        if (metadata_block_scope.isNone()) return giveUp(self, "Stage 3 static extra initializers has no output static block scope", .{});
        for (static_extra_initializer_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, static_extra_initializers_symbol, metadata_block_scope, .{ .read = true });
        }
        for (static_extra_refs.items) |reference| {
            if (reference.info_index != null) continue;
            try self.addSyntheticRefInScope(reference.node, static_extra_initializers_symbol, reference.scope, .{ .read = true });
        }
    }
    if (self.semantic_edit_enabled and !instance_extra_initializers_binding.isNone()) {
        const instance_extra_initializers_symbol = (try self.declareSyntheticInScope(
            instance_extra_initializers_binding,
            self.ast.getNode(instance_extra_initializers_binding).span,
            .variable_let,
            arrow_scope,
        )) orelse return giveUp(self, "Stage 3 instance extra initializers binding has no SymbolId", .{});
        try markLateStage3OutputSymbol(
            self,
            late_standalone_output_names or late_graph_output_names,
            late_graph_output_names,
            instance_extra_initializers_symbol,
            .stage3_member_decorator_binding,
            "_instanceExtraInitializers",
        );
        if (metadata_block_scope.isNone()) return giveUp(self, "Stage 3 instance extra initializers has no output metadata block scope", .{});
        for (instance_extra_initializer_block_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, instance_extra_initializers_symbol, metadata_block_scope, .{ .read = true });
        }
        for (instance_extra_initializer_field_refs.items) |reference| {
            try self.addSyntheticRefInScope(reference, instance_extra_initializers_symbol, class_parent_scope, .{ .read = true });
        }
        if (!instance_extra_initializer_constructor_ref.isNone()) {
            if (instance_extra_initializer_constructor_scope.isNone())
                return giveUp(self, "Stage 3 instance extra initializer constructor has no exact scope", .{});
            try self.addSyntheticRefInScope(
                instance_extra_initializer_constructor_ref,
                instance_extra_initializers_symbol,
                instance_extra_initializer_constructor_scope,
                .{ .read = true },
            );
        }
    }
    if (self.semantic_edit_enabled) {
        for (member_infos.items) |info| {
            if (info.initializers_binding.isNone()) continue;
            const initializers_symbol = (try self.declareSyntheticInScope(
                info.initializers_binding,
                self.ast.getNode(info.initializers_binding).span,
                .variable_let,
                arrow_scope,
            )) orelse return giveUp(self, "Stage 3 member initializers binding has no SymbolId", .{});
            try markLateStage3OutputSymbol(
                self,
                late_standalone_output_names or late_graph_output_names,
                late_graph_output_names,
                initializers_symbol,
                .stage3_member_decorator_binding,
                info.initializers_name orelse return giveUp(self, "Stage 3 member initializers have no output name", .{}),
            );
            if (info.initializers_decorate_ref.isNone() or metadata_block_scope.isNone())
                return giveUp(self, "Stage 3 member initializers has no exact decorator reference or output block scope", .{});
            try self.addSyntheticRefInScope(info.initializers_decorate_ref, initializers_symbol, metadata_block_scope, .{ .read = true });
            if (!info.initializers_field_ref.isNone()) {
                try self.addSyntheticRefInScope(info.initializers_field_ref, initializers_symbol, class_parent_scope, .{ .read = true });
            }
        }
    }
    if (self.semantic_edit_enabled) {
        for (member_infos.items, 0..) |info, info_index| {
            if (info.extra_initializers_binding.isNone()) continue;
            const extra_initializers_symbol = (try self.declareSyntheticInScope(
                info.extra_initializers_binding,
                self.ast.getNode(info.extra_initializers_binding).span,
                .variable_let,
                arrow_scope,
            )) orelse return giveUp(self, "Stage 3 member extra initializers binding has no SymbolId", .{});
            try markLateStage3OutputSymbol(
                self,
                late_standalone_output_names or late_graph_output_names,
                late_graph_output_names,
                extra_initializers_symbol,
                .stage3_member_decorator_binding,
                info.extra_initializers_name orelse return giveUp(self, "Stage 3 member extra initializers have no output name", .{}),
            );
            if (info.extra_initializers_decorate_ref.isNone() or metadata_block_scope.isNone())
                return giveUp(self, "Stage 3 member extra initializers has no exact decorator reference or output block scope", .{});
            try self.addSyntheticRefInScope(info.extra_initializers_decorate_ref, extra_initializers_symbol, metadata_block_scope, .{ .read = true });
            for (static_extra_refs.items) |reference| {
                if (reference.info_index != info_index) continue;
                try self.addSyntheticRefInScope(reference.node, extra_initializers_symbol, reference.scope, .{ .read = true });
            }
            if (!info.extra_initializers_chain_field_ref.isNone()) {
                try self.addSyntheticRefInScope(info.extra_initializers_chain_field_ref, extra_initializers_symbol, class_parent_scope, .{ .read = true });
            }
            if (!info.extra_initializers_chain_constructor_ref.isNone()) {
                if (info.extra_initializers_constructor_scope.isNone())
                    return giveUp(self, "Stage 3 member extra initializer constructor has no exact scope", .{});
                try self.addSyntheticRefInScope(
                    info.extra_initializers_chain_constructor_ref,
                    extra_initializers_symbol,
                    info.extra_initializers_constructor_scope,
                    .{ .read = true },
                );
            }
        }
    }
    if (self.semantic_edit_enabled) {
        for (member_infos.items) |info| {
            if (info.deco_binding.isNone()) continue;
            const decorator_symbol = (try self.declareSyntheticInScope(
                info.deco_binding,
                self.ast.getNode(info.deco_binding).span,
                .variable_let,
                arrow_scope,
            )) orelse return giveUp(self, "Stage 3 member decorator binding has no SymbolId", .{});
            try markLateStage3OutputSymbol(
                self,
                late_standalone_output_names or late_graph_output_names,
                late_graph_output_names,
                decorator_symbol,
                .stage3_member_decorator_binding,
                info.deco_var_name orelse return giveUp(self, "Stage 3 member decorators have no output name", .{}),
            );
            if (metadata_block_scope.isNone()) return giveUp(self, "Stage 3 member decorator has no output static block scope", .{});
            if (info.deco_assignment_ref.isNone() or info.deco_apply_ref.isNone())
                return giveUp(self, "Stage 3 member decorator has missing exact reference handle", .{});
            try self.addSyntheticRefInScope(info.deco_assignment_ref, decorator_symbol, metadata_block_scope, .{ .write = true });
            try self.addSyntheticRefInScope(info.deco_apply_ref, decorator_symbol, metadata_block_scope, .{ .read = true });
        }
    }
    if (self.semantic_edit_enabled) {
        for (member_infos.items) |info| {
            if (info.descriptor_binding.isNone()) continue;
            const descriptor_symbol = (try self.declareSyntheticInScope(
                info.descriptor_binding,
                self.ast.getNode(info.descriptor_binding).span,
                .variable_let,
                arrow_scope,
            )) orelse return giveUp(self, "Stage 3 private descriptor binding has no SymbolId", .{});
            try markLateStage3OutputSymbol(
                self,
                late_standalone_output_names or late_graph_output_names,
                late_graph_output_names,
                descriptor_symbol,
                .stage3_member_decorator_binding,
                info.descriptor_name orelse return giveUp(self, "Stage 3 private descriptor has no output name", .{}),
            );
            if (metadata_block_scope.isNone()) return giveUp(self, "Stage 3 private descriptor has no output static block scope", .{});
            if (info.descriptor_assignment_ref.isNone() or info.descriptor_getter_ref.isNone() or info.descriptor_getter_scope.isNone())
                return giveUp(self, "Stage 3 private descriptor has missing exact reference or getter scope handle", .{});
            try self.addSyntheticRefInScope(info.descriptor_assignment_ref, descriptor_symbol, metadata_block_scope, .{ .write = true });
            try self.addSyntheticRefInScope(info.descriptor_getter_ref, descriptor_symbol, info.descriptor_getter_scope, .{ .read = true });
            if (!info.descriptor_setter_ref.isNone())
                try self.addSyntheticRefInScope(info.descriptor_setter_ref, descriptor_symbol, info.descriptor_setter_scope, .{ .read = true });
            // The accessor's original get/set functions run in the decorate block.
            for (info.accessor_fn_scopes) |scope| {
                if (!scope.isNone()) try self.reparentGeneratedScope(scope, metadata_block_scope);
            }
        }
    }
    // (() => { ... })()
    const paren_arrow = try self.ast.addNode(.{
        .tag = .parenthesized_expression,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = arrow, .flags = 0 } },
    });
    const empty_args = try self.ast.addNodeList(&.{});
    const iife_call = try self.addExtraNode(.call_expression, zero_span, &.{
        @backingInt(paren_arrow), empty_args.start, empty_args.len, 0,
    });

    // class expression / 익명 class / export default class → IIFE call 직접 반환
    // 이름 있는 class declaration만 `let Foo = (...)` 선언을 사용.
    // - class_expression: 표현식 위치에서 사용
    // - name_idx.isNone(): 익명 class (export default class {} 등)
    // - name == "default": export default class (JS 예약어)
    const has_named_binding = if (!name_idx.isNone()) blk: {
        break :blk !std.mem.eql(u8, self.ast.getText(self.ast.getNode(name_idx).data.string_ref), "default");
    } else false;

    if (node.tag == .class_expression or !has_named_binding) {
        return iife_call;
    }

    // class declaration → let Foo = (() => { ... })();
    // "default" 이름은 IIFE 내부 var에서 사용한 temp var name을 재사용
    const outer_name_span = try self.ast.addString(class_name_text);

    const outer_binding = try self.makeUserBinding(outer_name_span, name_idx);
    const outer_declarator = try self.addExtraNode(.variable_declarator, zero_span, &.{
        @backingInt(outer_binding), none, @backingInt(iife_call),
    });
    const outer_decl_list = try self.ast.addNodeList(&.{outer_declarator});
    const outer_var_decl = try self.addExtraNode(.variable_declaration, zero_span, &.{
        1, outer_decl_list.start, outer_decl_list.len, // 1 = let
    });

    // pending_nodes로 hoist한 뒤 `.none` 반환 — export 컨텍스트에서
    // `export default Named;` / `export { Named };`로 분리되는 pattern을 유지한다.
    // ES5 target은 outer_var_decl 내부의 arrow/let/class/static block을 추가 다운레벨링하기
    // 위해 pending에 push하기 전에 visitNode로 재방문한다.
    const to_hoist = if (self.options.unsupported.class or stage3OutputNeedsClassLowering(self))
        try self.visitNode(outer_var_decl)
    else
        outer_var_decl;
    if (!to_hoist.isNone()) {
        try self.pending_nodes.append(self.allocator, to_hoist);
    }
    return .none;
}

/// field/accessor 초기화에 이전 extra initializers를 piggyback하는 sequence expression 생성.
/// TypeScript 패턴: `(__runInitializers(this, _prevExtra), __runInitializers(this, _x_initializers, val))`
/// init_call이 .none이면 prevCall만 반환 (초기값 없는 accessor).
/// A decorated private accessor reaches its storage through a descriptor
/// (tsc): `__esDecorate(this, _desc = { get: function () { return this.#s; },
/// set: function (value) { this.#s = value; } }, …)` hands the decorators the
/// original pair, and `get #a() { return _desc.get.call(this); }` /
/// `set #a(value) { _desc.set.call(this, value); }` run what they return (#5669).
fn buildPrivateAccessorDescriptor(
    self: *Transformer,
    info: *Stage3MemberInfo,
    key: NodeIndex,
    storage_span: Span,
    is_static: bool,
    class_parent_scope: ScopeId,
    late_output_names: bool,
    desc_name: []const u8,
    new_members: *std.ArrayList(NodeIndex),
) Error!void {
    const zero_span = Span{ .start = 0, .end = 0 };
    try prepareStage3OutputName(self, late_output_names, class_parent_scope, desc_name);
    info.descriptor_name = desc_name;

    // function () { return this.#s; }
    {
        const body = try blockOf(self, &.{try self.ast.addNode(.{
            .tag = .return_statement,
            .span = zero_span,
            .data = .{ .unary = .{ .operand = try makeThisPrivateField(self, storage_span), .flags = 0 } },
        })});
        const params = try self.ast.addFormalParameters(try self.ast.addNodeList(&.{}), zero_span);
        info.accessor_fns[0] = try functionExpression(self, params, body);
        if (self.semantic_edit_enabled)
            info.accessor_fn_scopes[0] = try self.addGeneratedFunctionScope(class_parent_scope, info.accessor_fns[0]);
    }
    // function (value) { this.#s = value; }
    {
        const param = try valueParam(self);
        const assign = try self.ast.addNode(.{
            .tag = .assignment_expression,
            .span = zero_span,
            .data = .{ .binary = .{ .left = try makeThisPrivateField(self, storage_span), .right = param.reference, .flags = 0 } },
        });
        const body = try blockOf(self, &.{try es_helpers.makeExprStmt(self, assign, zero_span)});
        info.accessor_fns[1] = try functionExpression(self, param.params, body);
        if (self.semantic_edit_enabled) {
            info.accessor_fn_scopes[1] = try self.addGeneratedFunctionScope(class_parent_scope, info.accessor_fns[1]);
            try bindValueParam(self, param, info.accessor_fn_scopes[1]);
        }
    }
    info.accessor_fn_names = .{ try self.memberKeyToStringLiteral(key), try self.memberKeyToStringLiteral(key) };

    // get #a() { return _desc.get.call(this); }
    {
        const desc_ref = try es_helpers.makeSyntheticRef(self, desc_name);
        info.descriptor_getter_ref = desc_ref;
        const call = try descriptorCall(self, desc_ref, "get", &.{});
        const getter = try self.buildGetterMethod(key, call, is_static, zero_span);
        if (self.semantic_edit_enabled)
            info.descriptor_getter_scope = try self.addGeneratedFunctionScope(class_parent_scope, getter);
        try new_members.append(self.allocator, getter);
    }
    // set #a(value) { _desc.set.call(this, value); }
    {
        const param = try valueParam(self);
        const desc_ref = try es_helpers.makeSyntheticRef(self, desc_name);
        info.descriptor_setter_ref = desc_ref;
        const call = try descriptorCall(self, desc_ref, "set", &.{param.reference});
        const body = try blockOf(self, &.{try es_helpers.makeExprStmt(self, call, zero_span)});
        const empty_decos = try self.ast.addNodeList(&.{});
        const setter = try self.addExtraNode(.method_definition, zero_span, &.{
            @backingInt(key),
            @backingInt(param.params),
            @backingInt(body),
            0x04 | (if (is_static) @as(u32, 0x01) else 0),
            empty_decos.start,
            empty_decos.len,
        });
        if (self.semantic_edit_enabled) {
            info.descriptor_setter_scope = try self.addGeneratedFunctionScope(class_parent_scope, setter);
            try bindValueParam(self, param, info.descriptor_setter_scope);
        }
        try new_members.append(self.allocator, setter);
    }
}

const ValueParam = struct { params: NodeIndex, binding: NodeIndex, reference: NodeIndex };

/// `(value)` and one read of it.
fn valueParam(self: *Transformer) Error!ValueParam {
    const value_span = try self.ast.addString("value");
    const binding = try es_helpers.makeSyntheticBinding(self, value_span);
    return .{
        .params = try self.ast.addFormalParameters(try self.ast.addNodeList(&.{binding}), .{ .start = 0, .end = 0 }),
        .binding = binding,
        .reference = try es_helpers.makeSyntheticRefFromSpan(self, value_span),
    };
}

fn bindValueParam(self: *Transformer, param: ValueParam, scope: ScopeId) Error!void {
    const symbol = (try self.declareSyntheticInScope(param.binding, self.ast.getNode(param.binding).span, .parameter, scope)) orelse
        return giveUp(self, "Stage 3 private accessor has no exact parameter SymbolId", .{});
    try self.addSyntheticRefInScope(param.reference, symbol, scope, .{ .read = true });
}

fn blockOf(self: *Transformer, statements: []const NodeIndex) Error!NodeIndex {
    return self.ast.addNode(.{ .tag = .block_statement, .span = .{ .start = 0, .end = 0 }, .data = .{ .list = try self.ast.addNodeList(statements) } });
}

fn functionExpression(self: *Transformer, params: NodeIndex, body: NodeIndex) Error!NodeIndex {
    return self.addExtraNode(.function_expression, .{ .start = 0, .end = 0 }, &.{
        @backingInt(NodeIndex.none), @backingInt(params), @backingInt(body), 0, @backingInt(NodeIndex.none),
    });
}

/// `_desc.get.call(this, …args)`
fn descriptorCall(self: *Transformer, desc_ref: NodeIndex, slot: []const u8, args: []const NodeIndex) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    const slot_member = try es_helpers.makeStaticMember(self, desc_ref, try es_helpers.makePropertyName(self, slot), zero_span);
    const callee = try es_helpers.makeStaticMember(self, slot_member, try es_helpers.makePropertyName(self, "call"), zero_span);
    var call_args: [2]NodeIndex = undefined;
    call_args[0] = try es_helpers.makeThisExpr(self, zero_span);
    for (args, 1..) |arg, i| call_args[i] = arg;
    return es_helpers.makeCallExpr(self, callee, call_args[0 .. args.len + 1], zero_span);
}

/// Extra initializers waiting to run at the next static element.
const StaticExtra = struct {
    name: []const u8,
    /// `member_infos` index of the decorated member; null for the static
    /// method decorators' `_staticExtraInitializers`.
    info_index: ?usize = null,
};

const StaticExtraRef = struct {
    node: NodeIndex,
    info_index: ?usize,
    scope: ScopeId,
};

const type_only_property_flags = ast_mod.PropertyFlags.type_only;

fn hasStaticMethodDecorator(self: *Transformer, body_idx: NodeIndex) bool {
    const body = self.ast.getNode(body_idx);
    for (self.ast.extra_data.items[body.data.list.start .. body.data.list.start + body.data.list.len]) |raw| {
        const member = self.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (member.tag != .method_definition) continue;
        const flags = self.readU32(member.data.extra, ast_mod.MethodExtra.flags);
        if ((flags & ast_mod.MethodFlags.is_static) != 0 and
            self.readU32(member.data.extra, ast_mod.MethodExtra.deco_len) > 0) return true;
    }
    return false;
}

fn takeStaticExtraCall(
    self: *Transformer,
    pending_out: *?StaticExtra,
    reference_scope: ScopeId,
    refs: *std.ArrayList(StaticExtraRef),
) Error!?NodeIndex {
    const pending = pending_out.* orelse return null;
    pending_out.* = null;
    const zero_span = Span{ .start = 0, .end = 0 };
    const this_node = try self.ast.addNode(.{ .tag = .this_expression, .span = zero_span, .data = .{ .none = 0 } });
    const callee = try es_helpers.makeRuntimeHelperRef(self, "__runInitializers");
    const extra_ref = try es_helpers.makeSyntheticRef(self, pending.name);
    try refs.append(self.allocator, .{ .node = extra_ref, .info_index = pending.info_index, .scope = reference_scope });
    const args = try self.ast.addNodeList(&.{ this_node, extra_ref });
    return try self.addExtraNode(.call_expression, zero_span, &.{ @backingInt(callee), args.start, args.len, 0 });
}

/// `(__runInitializers(this, _pending), init)` — a static field runs the
/// pending extra initializers before its own initializer.
fn runPendingStaticExtra(
    self: *Transformer,
    pending_out: *?StaticExtra,
    init: NodeIndex,
    reference_scope: ScopeId,
    refs: *std.ArrayList(StaticExtraRef),
) Error!NodeIndex {
    const run_call = (try takeStaticExtraCall(self, pending_out, reference_scope, refs)) orelse return init;
    if (init.isNone()) return run_call;
    return self.ast.addNode(.{
        .tag = .sequence_expression,
        .span = .{ .start = 0, .end = 0 },
        .data = .{ .list = try self.ast.addNodeList(&.{ run_call, init }) },
    });
}

/// `static { __runInitializers(this, _pending); }` before a static block or
/// at the class end.
fn flushStaticExtra(
    self: *Transformer,
    pending_out: *?StaticExtra,
    new_members: *std.ArrayList(NodeIndex),
    class_parent_scope: ScopeId,
    refs: *std.ArrayList(StaticExtraRef),
) Error!void {
    if (pending_out.* == null) return;
    const zero_span = Span{ .start = 0, .end = 0 };
    const refs_start = refs.items.len;
    const run_call = (try takeStaticExtraCall(self, pending_out, .none, refs)).?;
    const stmt = try self.ast.addNode(.{ .tag = .expression_statement, .span = zero_span, .data = .{ .unary = .{ .operand = run_call, .flags = 0 } } });
    const body = try self.ast.addNode(.{
        .tag = .block_statement,
        .span = zero_span,
        .data = .{ .list = try self.ast.addNodeList(&.{stmt}) },
    });
    const static_block = try @import("../generated_static_block.zig").create(self, class_parent_scope, body, zero_span);
    if (self.semantic_edit_enabled)
        for (refs.items[refs_start..]) |*reference| {
            reference.scope = static_block.scope;
        };
    try new_members.append(self.allocator, static_block.node);
}

fn buildPiggybackedInitCall(
    self: *Transformer,
    prev_extra_name: []const u8,
    init_call: NodeIndex,
    instance_extra_initializer_refs: *std.ArrayList(NodeIndex),
    prev_extra_reference_out: *NodeIndex,
) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    const prev_this = try self.ast.addNode(.{
        .tag = .this_expression,
        .span = zero_span,
        .data = .{ .none = 0 },
    });
    const prev_callee = try es_helpers.makeRuntimeHelperRef(self, "__runInitializers");
    const prev_arr = try es_helpers.makeSyntheticRef(self, prev_extra_name);
    prev_extra_reference_out.* = prev_arr;
    if (std.mem.eql(u8, prev_extra_name, "_instanceExtraInitializers"))
        try instance_extra_initializer_refs.append(self.allocator, prev_arr);
    const prev_args = try self.ast.addNodeList(&.{ prev_this, prev_arr });
    const prev_call = try self.addExtraNode(.call_expression, zero_span, &.{
        @backingInt(prev_callee), prev_args.start, prev_args.len, 0,
    });
    if (!init_call.isNone()) {
        const seq_list = try self.ast.addNodeList(&.{ prev_call, init_call });
        const seq = try self.ast.addNode(.{
            .tag = .sequence_expression,
            .span = zero_span,
            .data = .{ .list = seq_list },
        });
        return seq;
    } else {
        return prev_call;
    }
}

const DecoratedKey = struct {
    key: NodeIndex,
    temp: ?Span = null,
    identity: ?es_helpers.TempIdentityCapture = null,
};

/// A decorated member's runtime computed key `[expr]` runs once, at its place
/// in the class: `[_a = __toPropertyKey(expr)]` (#5669). The decorator
/// context name and access functions, and an accessor's setter, read `_a`
/// instead of evaluating `expr` again. Literal keys need no temp.
fn memoizeDecoratedKey(self: *Transformer, key: NodeIndex, decorated: bool) Transformer.Error!DecoratedKey {
    return memoizeComputedMemberKey(self, key, decorated, true);
}

/// `to_property_key`: convert the key once (`__toPropertyKey`) — the decorator
/// context exposes it as `name`. A plain auto-accessor only shares the value
/// between its getter and setter, as esbuild does.
fn memoizeComputedMemberKey(self: *Transformer, key: NodeIndex, decorated: bool, to_property_key: bool) Transformer.Error!DecoratedKey {
    if (!decorated or key.isNone()) return .{ .key = key };
    const key_node = self.ast.getNode(key);
    if (key_node.tag != .computed_property_key) return .{ .key = key };
    const inner = key_node.data.unary.operand;
    switch (self.ast.getNode(inner).tag) {
        .string_literal, .numeric_literal, .bigint_literal => return .{ .key = key },
        else => {},
    }
    const identity = try es_helpers.reserveTrackedTempIdentity(self, key_node.span);
    const temp = identity.span;
    const write = try es_helpers.makeTempRefFromIdentity(self, identity, key_node.span, .{ .write = true });
    // All Stage 3 consumers carry `identity`; retaining this span index would
    // allow a missed consumer to silently reconstruct the producer by name.
    self.forgetSyntheticTempSymbolLookup(temp, identity.reference_scope);
    const converted = if (to_property_key) blk: {
        self.runtime_helpers.to_property_key = true;
        const callee = try es_helpers.makeRuntimeHelperRef(self, "__toPropertyKey");
        break :blk try es_helpers.makeCallExpr(self, callee, &.{inner}, key_node.span);
    } else inner;
    const assign = try es_helpers.makeAssignExpr(self, write, converted, key_node.span, 0);
    const new_key = try self.ast.addNode(.{
        .tag = .computed_property_key,
        .span = key_node.span,
        .data = .{ .unary = .{ .operand = assign, .flags = key_node.data.unary.flags } },
    });
    return .{ .key = new_key, .temp = temp, .identity = identity };
}

/// `[_a]` reading a memoized decorated key.
fn decoratedKeyRead(self: *Transformer, identity: es_helpers.TempIdentityCapture) Transformer.Error!NodeIndex {
    const temp = identity.span;
    const read = try es_helpers.makeTempRefFromIdentity(self, identity, temp, .{ .read = true });
    return self.ast.addNode(.{ .tag = .computed_property_key, .span = temp, .data = .{ .unary = .{ .operand = read, .flags = 0 } } });
}

/// The decorated class comes out with private storage (`#x`, accessors),
/// class fields and a static block; a target that lacks one of them lowers
/// the output again (#5669), as an ES5 target does for the whole class.
pub fn stage3OutputNeedsClassLowering(self: *Transformer) bool {
    const u = self.options.unsupported;
    return u.requiresPrivateDownlevel() or u.class_field or u.class_static_block;
}

fn isPlainAutoAccessor(self: *Transformer, member_idx: NodeIndex) bool {
    if (member_idx.isNone()) return false;
    const member = self.ast.getNode(member_idx);
    if (member.tag != .accessor_property) return false;
    const pe = member.data.extra;
    if ((self.readU32(pe, ast_mod.PropertyExtra.flags) & ast_mod.PropertyFlags.is_declare) != 0) return false;
    // A legacy decorator receives the property descriptor, as on a getter.
    return self.options.experimental_decorators or self.readU32(pe, ast_mod.PropertyExtra.deco_len) == 0;
}

/// A member with no runtime trace. A legacy decorator on a `declare` field still
/// runs, so that member stays until its decorators are collected.
fn isErasedMember(self: *Transformer, member: Node) bool {
    if (!self.ast.isTypeOnlyMember(member)) return false;
    if (member.tag == .method_definition) return true;
    if (!self.options.strip_types) return false;
    return !self.options.experimental_decorators or self.readU32(member.data.extra, ast_mod.PropertyExtra.deco_len) == 0;
}

/// Prepare the member list before decorator, computed-key, private-member
/// and constructor lowering. Type-only members keep their source AST, but own
/// no runtime keys, fields or function scopes. ES5 lowers auto-accessors itself (#5695).
pub fn prepareRuntimeClass(self: *Transformer, class_idx: NodeIndex, source_idx: NodeIndex) Error!?NodeIndex {
    const lower_accessors = self.options.unsupported.decorator_auto_accessor and !self.options.unsupported.class;
    const node = self.ast.getNode(class_idx);
    const body_idx = self.readNodeIdx(node.data.extra, ast_mod.ClassExtra.body);
    if (body_idx.isNone()) return null;
    const body_list = self.ast.getNode(body_idx).data.list;
    var has_type_only = false;
    var has_accessor = false;
    for (self.ast.extra_data.items[body_list.start .. body_list.start + body_list.len]) |raw| {
        if (isErasedMember(self, self.ast.nodes.items[raw])) {
            has_type_only = true;
            continue;
        }
        if (lower_accessors and isPlainAutoAccessor(self, @fromBackingInt(raw))) {
            has_accessor = true;
            break;
        }
    }
    if (!has_accessor and !has_type_only) return null;

    var private_name_allocator = if (has_accessor) try es_helpers.PrivateNameAllocator.init(self.allocator, self.ast) else null;
    defer if (private_name_allocator) |*names| names.deinit();
    const class_scope = if (has_accessor and self.semantic_edit_enabled)
        self.outputOwnedScope(source_idx) orelse return null
    else
        self.current_scope;

    var members: std.ArrayList(NodeIndex) = .empty;
    defer members.deinit(self.allocator);
    var i: u32 = 0;
    while (i < body_list.len) : (i += 1) {
        const member_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[body_list.start + i]));
        if (isErasedMember(self, self.ast.getNode(member_idx))) continue;
        if (!has_accessor or !isPlainAutoAccessor(self, member_idx)) {
            try members.append(self.allocator, member_idx);
            continue;
        }
        const member = self.ast.getNode(member_idx);
        const pe = member.data.extra;
        const key = self.readNodeIdx(pe, ast_mod.PropertyExtra.key);
        const init = self.readNodeIdx(pe, ast_mod.PropertyExtra.init);
        const flags = self.readU32(pe, ast_mod.PropertyExtra.flags);
        const is_static = (flags & ast_mod.PropertyFlags.is_static) != 0;

        const key_node = self.ast.getNode(key);
        const key_text = switch (key_node.tag) {
            .identifier_reference, .binding_identifier => self.ast.getText(key_node.data.string_ref),
            .private_identifier => self.ast.getText(key_node.data.string_ref)[1..],
            else => "",
        };
        const storage_base = try memberLocalName(self, "_{s}_accessor_storage", .{key_text});
        defer self.allocator.free(storage_base);
        const storage_local = try private_name_allocator.?.makeUniqueName(storage_base);
        defer self.allocator.free(storage_local);
        const storage_name = try std.fmt.allocPrint(self.allocator, "#{s}", .{storage_local});
        defer self.allocator.free(storage_name);
        const storage_span = try self.ast.addString(storage_name);
        const storage_key = try self.ast.addNode(.{ .tag = .private_identifier, .span = storage_span, .data = .{ .string_ref = storage_span } });
        const empty_decos = try self.ast.addNodeList(&.{});
        try members.append(self.allocator, try self.addExtraNode(.property_definition, member.span, &.{
            @backingInt(storage_key), @backingInt(init), flags, empty_decos.start, empty_decos.len,
        }));

        // A runtime computed key is visited here, as the decorated path does
        // before memoizing: its temp is bound once.
        const computed = key_node.tag == .computed_property_key;
        const decorated_key = try memoizeComputedMemberKey(self, if (computed) try self.visitNode(key) else key, true, false);
        const getter = try self.buildGetterMethod(decorated_key.key, try makeThisPrivateField(self, storage_span), is_static, member.span);
        if (self.semantic_edit_enabled) _ = try self.addGeneratedFunctionScope(class_scope, getter);
        const getter_extra = self.ast.getNode(getter).data.extra;
        self.ast.extra_data.items[getter_extra + ast_mod.MethodExtra.deco_start] = self.readU32(pe, ast_mod.PropertyExtra.deco_start);
        self.ast.extra_data.items[getter_extra + ast_mod.MethodExtra.deco_len] = self.readU32(pe, ast_mod.PropertyExtra.deco_len);
        try members.append(self.allocator, getter);

        // Carry the exact producer identity through the setter's computed key.
        const setter_key = if (decorated_key.identity) |identity|
            try decoratedKeyRead(self, identity)
        else
            key;
        const setter = try self.buildSetterMethodWithHandles(setter_key, try makeThisPrivateField(self, storage_span), is_static, member.span);
        if (self.semantic_edit_enabled) {
            const setter_scope = try self.addGeneratedFunctionScope(class_scope, setter.method);
            const parameter_symbol = (try self.declareSyntheticInScope(
                setter.parameter,
                self.ast.getNode(setter.parameter).span,
                .parameter,
                setter_scope,
            )) orelse return giveUp(self, "auto-accessor setter has no exact parameter SymbolId", .{});
            try self.addSyntheticRefInScope(setter.value_reference, parameter_symbol, setter_scope, .{ .read = true });
        }
        try members.append(self.allocator, setter.method);
    }

    const new_body = try self.ast.addNode(.{ .tag = .class_body, .span = self.ast.getNode(body_idx).span, .data = .{ .list = try self.ast.addNodeList(members.items) } });
    var slots: [8]u32 = undefined;
    const ce = self.ast.getNode(class_idx).data.extra;
    for (0..slots.len) |slot| slots[slot] = self.ast.extra_data.items[ce + slot];
    slots[ast_mod.ClassExtra.body] = @backingInt(new_body);
    const new_class = try self.addExtraNode(node.tag, node.span, &slots);
    if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(class_idx, new_class);
    return new_class;
}
