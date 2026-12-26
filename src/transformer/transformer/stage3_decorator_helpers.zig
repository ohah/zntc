const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const ast_mod = @import("../../parser/ast.zig");
const token_mod = @import("../../lexer/token.zig");
const es_helpers = @import("../es_helpers.zig");
const rt = @import("../../runtime_helper_names.zig");

const Tag = ast_mod.Node.Tag;
const NodeIndex = ast_mod.NodeIndex;
const Span = token_mod.Span;
const Kind = token_mod.Kind;
const Error = @import("../failure.zig").Error;
const TempIdentityCapture = es_helpers.TempIdentityCapture;

pub const Stage3MemberInfo = struct {
    /// "method", "getter", "setter", "field", "accessor"
    kind: []const u8,
    /// 멤버 이름 (문자열 리터럴 또는 computed)
    name: NodeIndex,
    /// A runtime computed key evaluated once into this temp (`[_a = …]`,
    /// #5669): the context name and access functions read the temp.
    name_temp: ?Span = null,
    /// Producer-owned identity for `name_temp`; consumers must not recover it
    /// from the generated spelling or source span.
    name_temp_identity: ?TempIdentityCapture = null,
    /// The context object's `name` read is inside the generated metadata block.
    name_temp_context_ref: NodeIndex = .none,
    /// Generated access callbacks are initially created before the metadata
    /// block scope exists; reparent them once that scope is registered.
    access_function_scopes: [3]@import("../../semantic/scope.zig").ScopeId = .{ .none, .none, .none },
    /// static 여부
    is_static: bool,
    /// private 여부
    is_private: bool,
    /// decorator 식 배열 (방문 완료)
    decorators: []const NodeIndex,
    /// field 초기값 (field/accessor만)
    init_value: NodeIndex = .none,
    /// field/accessor용 initializers 변수명 (예: "_x_initializers")
    initializers_name: ?[]const u8 = null,
    /// Exact binding and references for a per-member field initializer local.
    initializers_binding: NodeIndex = .none,
    initializers_decorate_ref: NodeIndex = .none,
    initializers_field_ref: NodeIndex = .none,
    /// field/accessor용 extraInitializers 변수명 (예: "_x_extraInitializers")
    extra_initializers_name: ?[]const u8 = null,
    /// Exact binding and references for a per-member extra initializer local.
    extra_initializers_binding: NodeIndex = .none,
    extra_initializers_decorate_ref: NodeIndex = .none,
    extra_initializers_chain_field_ref: NodeIndex = .none,
    extra_initializers_chain_constructor_ref: NodeIndex = .none,
    extra_initializers_constructor_scope: @import("../../semantic/scope.zig").ScopeId = .none,
    /// private method용: descriptor 변수명 (예: "_private_secret_descriptor")
    descriptor_name: ?[]const u8 = null,
    /// Exact binding and references for the private method descriptor local.
    descriptor_binding: NodeIndex = .none,
    descriptor_assignment_ref: NodeIndex = .none,
    descriptor_getter_ref: NodeIndex = .none,
    descriptor_getter_scope: @import("../../semantic/scope.zig").ScopeId = .none,
    /// private accessor용: `set #a(value) { _desc.set.call(this, value); }` 의 descriptor 읽기.
    descriptor_setter_ref: NodeIndex = .none,
    descriptor_setter_scope: @import("../../semantic/scope.zig").ScopeId = .none,
    /// private accessor용: descriptor 의 원래 get/set 함수, 그 함수 스코프(decorate
    /// static block 으로 옮길 대상), `__setFunctionName` 의 이름 리터럴.
    accessor_fns: [2]NodeIndex = .{ .none, .none },
    accessor_fn_scopes: [2]@import("../../semantic/scope.zig").ScopeId = .{ .none, .none },
    accessor_fn_names: [2]NodeIndex = .{ .none, .none },
    /// private method용: 원본 method body (function expression으로 변환에 사용)
    method_body: NodeIndex = .none,
    /// private method용: 원본 params NodeList
    method_params: ast_mod.NodeList = .{ .start = 0, .len = 0 },
    /// decorator 변수명 (예: "_greet_decorators") — 식 평가/적용 분리용
    deco_var_name: ?[]const u8 = null,
    /// Exact handles for a per-member decorator array and its two static-block uses.
    deco_binding: NodeIndex = .none,
    deco_assignment_ref: NodeIndex = .none,
    deco_apply_ref: NodeIndex = .none,
    /// 원본 AST 멤버 인덱스 (class body 내 위치)
    raw_idx: u32 = 0,
};

/// member key를 문자열 리터럴 노드로 변환.
/// identifier "foo" → string literal "\"foo\"", computed → 그대로.
pub fn memberKeyToStringLiteral(self: anytype, key: NodeIndex) Error!NodeIndex {
    if (key.isNone()) return key;
    const key_node = self.ast.getNode(key);

    // identifier/private → "name" 형태의 string literal로 변환
    if (key_node.tag == .identifier_reference or key_node.tag == .binding_identifier or key_node.tag == .private_identifier) {
        const name = self.ast.getText(key_node.data.string_ref);
        return wrapInStringLiteral(self, name);
    }

    // string_literal → 이미 따옴표 포함 (codegen이 그대로 출력)
    // 멤버 key 노드는 class body 가 계속 쓰므로 새 노드로 복사한다.
    if (key_node.tag == .string_literal) return copyNameLiteral(self, key);

    // numeric_literal → "0" 형태의 string literal로 변환
    if (key_node.tag == .numeric_literal) {
        const src = self.ast.getText(key_node.span);
        return wrapInStringLiteral(self, src);
    }

    // bigint_literal → "2" 형태로 변환 (끝의 n 제거)
    if (key_node.tag == .bigint_literal) {
        const src = self.ast.getText(key_node.span);
        const without_n = if (src.len > 0 and src[src.len - 1] == 'n') src[0 .. src.len - 1] else src;
        return wrapInStringLiteral(self, without_n);
    }

    // computed_property_key `[expr]` — inner expression 으로 재귀.
    // 내부가 string/numeric/bigint literal 이면 정적 이름으로 추출되어 wrap.
    // 그 외는 다시 떨어져 inner 그대로 반환되어, codegen 이 expression 으로 emit.
    if (key_node.tag == .computed_property_key) {
        const inner = key_node.data.unary.operand;
        if (!inner.isNone()) return memberKeyToStringLiteral(self, inner);
    }

    return key;
}

/// 이름 리터럴은 context 와 접근 함수마다 따로 나오므로 자리마다 새 노드가 필요하다.
fn copyNameLiteral(self: anytype, name: NodeIndex) Error!NodeIndex {
    const node = self.ast.getNode(name);
    return if (node.tag == .string_literal) self.ast.addNode(node) else name;
}

/// 텍스트를 따옴표로 감싸서 string_literal 노드 생성.
/// `addString` 이 string_table 로 복사하므로 임시 버퍼는 함수 종료시 free 된다.
/// 길이 제한 없음 — 이전의 `[256]u8` 스택 버퍼는 긴 키(base64 / 합성 식별자)를 silent
/// truncate 하던 latent bug 였다.
pub fn wrapInStringLiteral(self: anytype, text: []const u8) Error!NodeIndex {
    const quoted = try std.fmt.allocPrint(self.allocator, "\"{s}\"", .{text});
    defer self.allocator.free(quoted);
    const span = try self.ast.addString(quoted);
    return self.ast.addNode(.{ .tag = .string_literal, .span = span, .data = .{ .string_ref = span } });
}

/// decorator 식들을 방문하여 슬라이스로 반환. caller가 free.
pub fn collectStage3Decorators(self: anytype, deco_start: u32, deco_len: u32) Error![]const NodeIndex {
    var result: std.ArrayList(NodeIndex) = .empty;
    defer result.deinit(self.allocator);
    var i: u32 = 0;
    while (i < deco_len) : (i += 1) {
        const raw = self.ast.extra_data.items[deco_start + i];
        const deco_idx: NodeIndex = @fromBackingInt(@intCast(raw));
        if (deco_idx.isNone()) continue;
        const deco_node = self.ast.getNode(deco_idx);
        // decorator 노드의 operand가 실제 식
        if (deco_node.tag == .decorator) {
            const visited = try self.visitNode(deco_node.data.unary.operand);
            try result.append(self.allocator, visited);
        } else {
            const visited = try self.visitNode(deco_idx);
            try result.append(self.allocator, visited);
        }
    }
    return result.toOwnedSlice(self.allocator);
}

/// __esDecorate(this, null, _decorators, { kind: "method", name: "...", static: bool, private: bool, access: { ... }, metadata: _metadata }, null, _extraInitializers) 호출 생성.
pub fn buildEsDecorateCall(
    self: anytype,
    info: *Stage3MemberInfo,
    metadata_refs: *std.ArrayList(NodeIndex),
    static_extra_initializer_refs: *std.ArrayList(NodeIndex),
    instance_extra_initializer_refs: *std.ArrayList(NodeIndex),
    deco_apply_ref: *NodeIndex,
) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };

    const callee = try es_helpers.makeRuntimeHelperRef(self, "__esDecorate");

    // arg1: this (ctor — method/getter/setter) 또는 null (field)
    const arg1 = if (std.mem.eql(u8, info.kind, "field"))
        try es_helpers.makeNullLiteral(self)
    else
        try self.ast.addNode(.{ .tag = .this_expression, .span = zero_span, .data = .{ .none = 0 } });

    // arg2: null (public) 또는 _descriptor = { value: __setFunctionName(fn, "#name") } (private method)
    //       또는 _descriptor = { get: __setFunctionName(fn, "#a", "get"), set: … } (private accessor)
    const arg2 = if (info.descriptor_name != null and std.mem.eql(u8, info.kind, "accessor")) blk: {
        const desc_ref = try es_helpers.makeSyntheticRef(self, info.descriptor_name.?);
        info.descriptor_assignment_ref = desc_ref;
        var props: [2]NodeIndex = undefined;
        inline for (.{ "get", "set" }, 0..) |prefix, i| {
            const setfn_callee = try es_helpers.makeRuntimeHelperRef(self, "__setFunctionName");
            const setfn_args = try self.ast.addNodeList(&.{ info.accessor_fns[i], info.accessor_fn_names[i], try wrapInStringLiteral(self, prefix) });
            const setfn_call = try self.addExtraNode(.call_expression, zero_span, &.{
                @backingInt(setfn_callee), setfn_args.start, setfn_args.len, 0,
            });
            props[i] = try makeObjProp(self, try es_helpers.makePropertyName(self, prefix), setfn_call);
        }
        const desc_obj = try self.ast.addNode(.{ .tag = .object_expression, .span = zero_span, .data = .{ .list = try self.ast.addNodeList(&props) } });
        break :blk try self.ast.addNode(.{
            .tag = .assignment_expression,
            .span = zero_span,
            .data = .{ .binary = .{ .left = desc_ref, .right = desc_obj, .flags = 0 } },
        });
    } else if (info.descriptor_name) |dname| blk: {
        // _private_method_descriptor = { value: __setFunctionName(function() { ... }, "#name") }
        const desc_ref = try es_helpers.makeSyntheticRef(self, dname);
        info.descriptor_assignment_ref = desc_ref;

        // __setFunctionName(function() { ... }, "#name")
        const setfn_callee = try es_helpers.makeRuntimeHelperRef(self, "__setFunctionName");
        // function expression with original body
        const fn_params_node = try self.ast.addFormalParameters(info.method_params, zero_span);
        const fn_expr = try self.addExtraNode(.function_expression, zero_span, &.{
            @backingInt(NodeIndex.none), // name (anonymous)
            @backingInt(fn_params_node),
            @backingInt(info.method_body),
            0, // flags
            @backingInt(NodeIndex.none), // ret_type
        });
        const name_str = try copyNameLiteral(self, info.name); // "#method" as string_literal
        const setfn_args = try self.ast.addNodeList(&.{ fn_expr, name_str });
        const setfn_call = try self.addExtraNode(.call_expression, zero_span, &.{
            @backingInt(setfn_callee), setfn_args.start, setfn_args.len, 0,
        });

        // { value: __setFunctionName(...) }
        const value_key = try es_helpers.makePropertyName(self, "value");
        const value_prop = try makeObjProp(self, value_key, setfn_call);
        const desc_list = try self.ast.addNodeList(&.{value_prop});
        const desc_obj = try self.ast.addNode(.{ .tag = .object_expression, .span = zero_span, .data = .{ .list = desc_list } });

        // _descriptor = { value: ... }
        break :blk try self.ast.addNode(.{
            .tag = .assignment_expression,
            .span = zero_span,
            .data = .{ .binary = .{ .left = desc_ref, .right = desc_obj, .flags = 0 } },
        });
    } else try es_helpers.makeNullLiteral(self);

    // arg3: decorator 배열 (변수 참조 — 식 평가는 이미 소스 순서로 완료)
    const arg3 = if (info.deco_var_name) |vname| blk: {
        const reference = try es_helpers.makeSyntheticRef(self, vname);
        deco_apply_ref.* = reference;
        break :blk reference;
    } else blk: {
        const deco_list = try self.ast.addNodeList(info.decorators);
        break :blk try self.ast.addNode(.{ .tag = .array_expression, .span = zero_span, .data = .{ .list = deco_list } });
    };

    // arg4: context object { kind: "method", name: "greet", static: false, private: false, access: { ... }, metadata: _metadata }
    const arg4 = try buildContextObject(self, info, metadata_refs);

    // arg5: initializers (null for method/getter/setter, per-field var for field/accessor)
    const arg5 = if (info.initializers_name) |name| blk: {
        const reference = try es_helpers.makeSyntheticRef(self, name);
        info.initializers_decorate_ref = reference;
        break :blk reference;
    } else try es_helpers.makeNullLiteral(self);

    // arg6: extraInitializers (per-field var for field/accessor, shared var for method/getter/setter)
    const arg6 = if (info.extra_initializers_name) |name| blk: {
        const reference = try es_helpers.makeSyntheticRef(self, name);
        info.extra_initializers_decorate_ref = reference;
        break :blk reference;
    } else blk: {
        const extra_init_name = if (info.is_static) "_staticExtraInitializers" else "_instanceExtraInitializers";
        const reference = try es_helpers.makeSyntheticRef(self, extra_init_name);
        if (info.is_static) {
            try static_extra_initializer_refs.append(self.allocator, reference);
        } else {
            try instance_extra_initializer_refs.append(self.allocator, reference);
        }
        break :blk reference;
    };

    const args = try self.ast.addNodeList(&.{ arg1, arg2, arg3, arg4, arg5, arg6 });
    return self.addExtraNode(.call_expression, zero_span, &.{
        @backingInt(callee), args.start, args.len, 0,
    });
}

/// class decorator용 __esDecorate 호출:
/// __esDecorate(null, _classDescriptor = { value: _classThis }, _classDecorators, { kind: "class", name: _classThis.name, metadata: _metadata }, null, _classExtraInitializers)
pub fn buildClassEsDecorateCall(
    self: anytype,
    classThis_span: Span,
    metadata_refs: *std.ArrayList(NodeIndex),
    class_decorator_refs: *std.ArrayList(NodeIndex),
    class_descriptor_write_refs: *std.ArrayList(NodeIndex),
    class_extra_initializers_refs: *std.ArrayList(NodeIndex),
    class_this_read_refs: *std.ArrayList(NodeIndex),
) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };

    const callee = try es_helpers.makeRuntimeHelperRef(self, "__esDecorate");

    // arg1: null
    const arg1 = try es_helpers.makeNullLiteral(self);

    // arg2: _classDescriptor = { value: _classThis }
    const classThis_ref = try es_helpers.makeExactSyntheticRefFromSpan(self, classThis_span);
    try class_this_read_refs.append(self.allocator, classThis_ref);
    const value_key = try es_helpers.makePropertyName(self, "value");
    const value_prop = try makeObjProp(self, value_key, classThis_ref);
    const obj_list = try self.ast.addNodeList(&.{value_prop});
    const obj = try self.ast.addNode(.{ .tag = .object_expression, .span = zero_span, .data = .{ .list = obj_list } });

    const desc_ref = try es_helpers.makeSyntheticRef(self, "_classDescriptor");
    try class_descriptor_write_refs.append(self.allocator, desc_ref);
    const arg2 = try self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = zero_span,
        .data = .{ .binary = .{ .left = desc_ref, .right = obj, .flags = 0 } },
    });

    // arg3: _classDecorators (이미 static block에서 할당됨)
    const arg3 = try es_helpers.makeSyntheticRef(self, "_classDecorators");
    try class_decorator_refs.append(self.allocator, arg3);

    // arg4: { kind: "class", name: _classThis.name, metadata: _metadata }
    const kind_key = try es_helpers.makePropertyName(self, "kind");
    const kind_val_span = try self.ast.addString("\"class\"");
    const kind_val = try self.ast.addNode(.{ .tag = .string_literal, .span = kind_val_span, .data = .{ .string_ref = kind_val_span } });
    const kind_prop = try makeObjProp(self, kind_key, kind_val);

    const name_key = try es_helpers.makePropertyName(self, "name");
    // _classThis.name
    const classThis_ref2 = try es_helpers.makeExactSyntheticRefFromSpan(self, classThis_span);
    try class_this_read_refs.append(self.allocator, classThis_ref2);
    const name_prop_key = try es_helpers.makePropertyName(self, "name");
    const classThis_name = try self.addExtraNode(.static_member_expression, zero_span, &.{
        @backingInt(classThis_ref2), @backingInt(name_prop_key), 0,
    });
    const name_prop = try makeObjProp(self, name_key, classThis_name);

    const metadata_key = try es_helpers.makePropertyName(self, "metadata");
    const metadata_val = try makeMetadataRef(self, metadata_refs);
    const metadata_prop = try makeObjProp(self, metadata_key, metadata_val);

    const ctx_list = try self.ast.addNodeList(&.{ kind_prop, name_prop, metadata_prop });
    const arg4 = try self.ast.addNode(.{ .tag = .object_expression, .span = zero_span, .data = .{ .list = ctx_list } });

    // arg5: null
    const arg5 = try es_helpers.makeNullLiteral(self);

    // arg6: _classExtraInitializers
    const arg6 = try es_helpers.makeSyntheticRef(self, "_classExtraInitializers");
    try class_extra_initializers_refs.append(self.allocator, arg6);

    const args = try self.ast.addNodeList(&.{ arg1, arg2, arg3, arg4, arg5, arg6 });
    return self.addExtraNode(.call_expression, zero_span, &.{
        @backingInt(callee), args.start, args.len, 0,
    });
}

/// context object 생성: { kind: "method", name: "greet", static: false, private: false, access: { has: ..., get: ... }, metadata: _metadata }
pub fn buildContextObject(
    self: anytype,
    info: *Stage3MemberInfo,
    metadata_refs: *std.ArrayList(NodeIndex),
) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    var props: std.ArrayList(NodeIndex) = .empty;
    defer props.deinit(self.allocator);

    // kind
    var kind_buf: [16]u8 = undefined;
    kind_buf[0] = '"';
    const klen = info.kind.len;
    @memcpy(kind_buf[1 .. 1 + klen], info.kind);
    kind_buf[1 + klen] = '"';
    const kind_key = try es_helpers.makePropertyName(self, "kind");
    const kind_val_span = try self.ast.addString(kind_buf[0 .. 2 + klen]);
    const kind_val = try self.ast.addNode(.{ .tag = .string_literal, .span = kind_val_span, .data = .{ .string_ref = kind_val_span } });
    try props.append(self.allocator, try makeObjProp(self, kind_key, kind_val));

    // name
    const name_key = try es_helpers.makePropertyName(self, "name");
    const name_value = if (info.name_temp) |temp| blk: {
        const read = try es_helpers.makeSyntheticRefFromSpan(self, temp);
        info.name_temp_context_ref = read;
        break :blk read;
    } else info.name;
    try props.append(self.allocator, try makeObjProp(self, name_key, name_value));

    // static
    const static_key = try es_helpers.makePropertyName(self, "static");
    const static_val = try es_helpers.makeBoolLiteral(self, info.is_static);
    try props.append(self.allocator, try makeObjProp(self, static_key, static_val));

    // private
    const private_key = try es_helpers.makePropertyName(self, "private");
    const private_val = try es_helpers.makeBoolLiteral(self, info.is_private);
    try props.append(self.allocator, try makeObjProp(self, private_key, private_val));

    // access: { has: obj => "name" in obj, get: obj => obj.name, ... }
    const access_key = try es_helpers.makePropertyName(self, "access");
    const access_obj = try buildAccessObject(self, info);
    try props.append(self.allocator, try makeObjProp(self, access_key, access_obj));

    // metadata
    const metadata_key = try es_helpers.makePropertyName(self, "metadata");
    const metadata_val = try makeMetadataRef(self, metadata_refs);
    try props.append(self.allocator, try makeObjProp(self, metadata_key, metadata_val));

    const list = try self.ast.addNodeList(props.items);
    return self.ast.addNode(.{ .tag = .object_expression, .span = zero_span, .data = .{ .list = list } });
}

/// access 객체 생성: { has: obj => "name" in obj, get: obj => obj.name, set: (obj, value) => { obj.name = value; } }
/// kind에 따라 has/get/set 조합이 다르다:
/// - method/getter: has + get
/// - setter: has + set
/// - field/accessor: has + get + set
pub fn attachNameTempReference(
    self: anytype,
    identity: ?TempIdentityCapture,
    name_temp: ?Span,
    reference: NodeIndex,
    scope: @import("../../semantic/scope.zig").ScopeId,
) Error!void {
    if (!self.semantic_edit_enabled or name_temp == null or reference.isNone()) return;
    const capture = identity orelse return giveUp(self, "Stage 3 computed key reference lost its producer identity", .{});
    if (capture.span.start != name_temp.?.start or capture.span.end != name_temp.?.end)
        return giveUp(self, "Stage 3 computed key handle disagrees with its temp span", .{});
    if (capture.symbol_id) |symbol_id| {
        try self.addSyntheticRefInScope(reference, symbol_id, scope, .{ .read = true });
    } else {
        try es_helpers.trackDeferredTempIdentityReference(self, capture, reference, scope, .{ .read = true });
    }
}

fn bindAccessParameters(
    self: anytype,
    owner: NodeIndex,
    bindings: []const NodeIndex,
    refs: []const NodeIndex,
    name_temp: ?Span,
    name_temp_identity: ?TempIdentityCapture,
    temp_read: NodeIndex,
) Error!@import("../../semantic/scope.zig").ScopeId {
    if (!self.semantic_edit_enabled) return .none;
    std.debug.assert(bindings.len == refs.len);
    const scope = try self.addGeneratedFunctionScope(self.current_scope, owner);
    for (bindings, refs) |binding, ref| {
        const id = try self.declareSyntheticInScope(binding, self.ast.getNode(binding).span, .parameter, scope);
        try self.addSyntheticRefInScope(ref, id, scope, .{ .read = true });
    }
    try attachNameTempReference(self, name_temp_identity, name_temp, temp_read, scope);
    return scope;
}

/// The key of an access function: a read of the memoized computed key, or
/// the member name literal.
fn accessKey(self: anytype, info: *Stage3MemberInfo) Error!NodeIndex {
    const temp = info.name_temp orelse return copyNameLiteral(self, info.name);
    return es_helpers.makeSyntheticRefFromSpan(self, temp);
}

pub fn buildAccessObject(self: anytype, info: *Stage3MemberInfo) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    const none = @backingInt(NodeIndex.none);
    var access_props: std.ArrayList(NodeIndex) = .empty;
    defer access_props.deinit(self.allocator);

    // 멤버 이름 텍스트 추출 (string_literal "\"name\"" → "name"). A memoized
    // computed key has no text: every access reads its temp.
    const name_node: ast_mod.Node = if (info.name_temp != null)
        .{ .tag = .string_literal, .span = zero_span, .data = .{ .string_ref = zero_span } }
    else
        self.ast.getNode(info.name);
    const raw_name = if (info.name_temp != null) "" else self.ast.getText(name_node.data.string_ref);
    // 따옴표 제거: "\"foo\"" → "foo"
    const stripped = if (raw_name.len >= 2 and raw_name[0] == '"')
        raw_name[1 .. raw_name.len - 1]
    else
        raw_name;
    // raw_name 이 string_table 슬라이스(synthetic name)면, 아래 has/get/set 가 호출하는
    // addString("obj")/addString(member_name) 등 후속 addString 이 string_table 을 realloc 해
    // 이 슬라이스를 dangling 으로 만든다 → addString 의 alias 가드는 *현재* 버퍼만 보호하므로
    // stale ptr 은 not-in-table 로 분류돼 freed 메모리를 appendSlice → 출력에 0xaa garbage
    // (`obj.method` → `obj.<0xaa…>`, #3100 동류). 안정 owned 복사로 캡처해 함수 끝까지 유지.
    const member_name = try self.allocator.dupe(u8, stripped);
    defer self.allocator.free(member_name);

    // identifier-safe 판정: 숫자로 시작하거나 유효하지 않은 식별자면 computed access 사용
    // obj.name (static) vs obj["name"] or obj[0] (computed)
    const needs_computed = blk: {
        if (info.is_private) break :blk false; // private은 항상 obj.#name
        if (info.name_temp != null or member_name.len == 0) break :blk true;
        const first = member_name[0];
        if (first >= '0' and first <= '9') break :blk true; // 숫자로 시작
        // JS 식별자가 아닌 문자가 있으면 computed
        for (member_name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '$') break :blk true;
        }
        break :blk false;
    };

    // has: obj => "name" in obj (public) 또는 obj => #name in obj (private)
    {
        const has_key = try es_helpers.makePropertyName(self, "has");
        const obj_param_span = try self.ast.addString("obj");
        const obj_param = try es_helpers.makeSyntheticBinding(self, obj_param_span);

        const obj_ref = try es_helpers.makeSyntheticRefFromSpan(self, obj_param_span);

        const in_left = if (info.is_private) blk: {
            // #name (private_identifier)
            const priv_span = try self.ast.addString(member_name);
            break :blk try self.ast.addNode(.{
                .tag = .private_identifier,
                .span = priv_span,
                .data = .{ .string_ref = priv_span },
            });
        } else if (info.name_temp != null)
            try accessKey(self, info)
        else blk: {
            // "name" (string_literal)
            break :blk try self.ast.addNode(.{
                .tag = .string_literal,
                .span = name_node.data.string_ref,
                .data = .{ .string_ref = name_node.data.string_ref },
            });
        };
        const in_expr = try self.ast.addNode(.{
            .tag = .binary_expression,
            .span = zero_span,
            .data = .{ .binary = .{ .left = in_left, .right = obj_ref, .flags = @backingInt(Kind.kw_in) } },
        });

        const has_arrow = try self.addExtraNode(.arrow_function_expression, zero_span, &.{
            @backingInt(obj_param), @backingInt(in_expr), 0,
        });
        info.access_function_scopes[0] = try bindAccessParameters(
            self,
            has_arrow,
            &.{obj_param},
            &.{obj_ref},
            if (info.is_private) null else info.name_temp,
            if (info.is_private) null else info.name_temp_identity,
            in_left,
        );
        try access_props.append(self.allocator, try makeObjProp(self, has_key, has_arrow));
    }

    // get: obj => obj.name (method, getter, field, accessor — not setter)
    const is_setter_only = std.mem.eql(u8, info.kind, "setter");
    if (!is_setter_only) {
        const get_key = try es_helpers.makePropertyName(self, "get");
        const obj_param_span = try self.ast.addString("obj");
        const obj_param = try es_helpers.makeSyntheticBinding(self, obj_param_span);

        // obj.name (public) / obj.#name (private) / obj["name"] or obj[0] (computed key)
        const obj_ref = try es_helpers.makeSyntheticRefFromSpan(self, obj_param_span);
        var get_temp_read: NodeIndex = .none;
        const obj_member = if (needs_computed) blk: {
            // obj["name"] 또는 obj[0]
            const key_node = try accessKey(self, info); // string_literal "\"name\"" 또는 temp 읽기
            get_temp_read = key_node;
            break :blk try es_helpers.makeComputedMember(self, obj_ref, key_node, zero_span);
        } else blk: {
            const member_key_span = try self.ast.addString(member_name);
            const member_key_node = if (info.is_private)
                try self.ast.addNode(.{
                    .tag = .private_identifier,
                    .span = member_key_span,
                    .data = .{ .string_ref = member_key_span },
                })
            else
                try es_helpers.makePropertyNameFromSpan(self, member_key_span);
            if (info.is_private) {
                // Private lowering dispatches on this tag; a generic member
                // expression can leave raw `obj.#name` syntax in ES5 output.
                break :blk try self.addExtraNode(.private_field_expression, zero_span, &.{
                    @backingInt(obj_ref), @backingInt(member_key_node), 0,
                });
            }
            break :blk try es_helpers.makeStaticMember(self, obj_ref, member_key_node, zero_span);
        };

        const get_arrow = try self.addExtraNode(.arrow_function_expression, zero_span, &.{
            @backingInt(obj_param), @backingInt(obj_member), 0,
        });
        info.access_function_scopes[1] = try bindAccessParameters(
            self,
            get_arrow,
            &.{obj_param},
            &.{obj_ref},
            info.name_temp,
            info.name_temp_identity,
            get_temp_read,
        );
        try access_props.append(self.allocator, try makeObjProp(self, get_key, get_arrow));
    }

    // set: (obj, value) => { obj.name = value; } (setter, field, accessor — not method/getter)
    const needs_set = std.mem.eql(u8, info.kind, "setter") or
        std.mem.eql(u8, info.kind, "field") or
        std.mem.eql(u8, info.kind, "accessor");
    if (needs_set) {
        const set_key = try es_helpers.makePropertyName(self, "set");

        // function(obj, value) { obj.name = value; }
        // function_expression: extra = [name(0), params_start, params_len, body(3), flags, ret_type(5)]
        const obj_param_span = try self.ast.addString("obj");
        const obj_param = try es_helpers.makeSyntheticBinding(self, obj_param_span);
        const val_param_span = try self.ast.addString("value");
        const val_param = try es_helpers.makeSyntheticBinding(self, val_param_span);
        const fn_params = try self.ast.addNodeList(&.{ obj_param, val_param });

        // body: { obj.name = value; } / { obj.#name = value; } / { obj["name"] = value; }
        const obj_ref = try es_helpers.makeSyntheticRefFromSpan(self, obj_param_span);
        var set_temp_read: NodeIndex = .none;
        const obj_member = if (needs_computed) blk: {
            set_temp_read = try accessKey(self, info);
            break :blk try es_helpers.makeComputedMember(self, obj_ref, set_temp_read, zero_span);
        } else blk: {
            const set_key_span = try self.ast.addString(member_name);
            const set_key_node = if (info.is_private)
                try self.ast.addNode(.{
                    .tag = .private_identifier,
                    .span = set_key_span,
                    .data = .{ .string_ref = set_key_span },
                })
            else
                try es_helpers.makePropertyNameFromSpan(self, set_key_span);
            if (info.is_private) {
                // Keep private writes visible to the same downleveling path.
                break :blk try self.addExtraNode(.private_field_expression, zero_span, &.{
                    @backingInt(obj_ref), @backingInt(set_key_node), 0,
                });
            }
            break :blk try es_helpers.makeStaticMember(self, obj_ref, set_key_node, zero_span);
        };
        const val_ref = try es_helpers.makeSyntheticRefFromSpan(self, val_param_span);
        const assign = try self.ast.addNode(.{
            .tag = .assignment_expression,
            .span = zero_span,
            .data = .{ .binary = .{ .left = obj_member, .right = val_ref, .flags = 0 } },
        });
        const assign_stmt = try self.ast.addNode(.{
            .tag = .expression_statement,
            .span = zero_span,
            .data = .{ .unary = .{ .operand = assign, .flags = 0 } },
        });
        const body_list = try self.ast.addNodeList(&.{assign_stmt});
        const fn_body = try self.ast.addNode(.{
            .tag = .block_statement,
            .span = zero_span,
            .data = .{ .list = body_list },
        });

        const set_fn_params_node = try self.ast.addFormalParameters(fn_params, zero_span);
        const set_fn = try self.addExtraNode(.function_expression, zero_span, &.{
            none, // name (anonymous)
            @backingInt(set_fn_params_node),
            @backingInt(fn_body),
            0, // flags
            none, // ret_type
        });
        info.access_function_scopes[2] = try bindAccessParameters(
            self,
            set_fn,
            &.{ obj_param, val_param },
            &.{ obj_ref, val_ref },
            info.name_temp,
            info.name_temp_identity,
            set_temp_read,
        );
        try access_props.append(self.allocator, try makeObjProp(self, set_key, set_fn));
    }

    const list = try self.ast.addNodeList(access_props.items);
    return self.ast.addNode(.{ .tag = .object_expression, .span = zero_span, .data = .{ .list = list } });
}

/// const _metadata = typeof Symbol === "function" && Symbol.metadata ? Object.create(null) : void 0;
pub fn buildMetadataDecl(self: anytype, metadata_name: []const u8) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    const none = @backingInt(NodeIndex.none);

    // typeof Symbol === "function"
    const symbol_ref = try es_helpers.makeGlobalRef(self, "Symbol");
    const typeof_expr = try self.addExtraNode(.unary_expression, zero_span, &.{
        @backingInt(symbol_ref), @backingInt(Kind.kw_typeof),
    });
    const func_str_span = try self.ast.addString("\"function\"");
    const func_str = try self.ast.addNode(.{ .tag = .string_literal, .span = func_str_span, .data = .{ .string_ref = func_str_span } });
    const typeof_check = try self.ast.addNode(.{
        .tag = .binary_expression,
        .span = zero_span,
        .data = .{ .binary = .{ .left = typeof_expr, .right = func_str, .flags = @backingInt(Kind.eq3) } },
    });

    // Symbol.metadata
    const symbol_ref2 = try es_helpers.makeGlobalRef(self, "Symbol");
    const metadata_prop = try es_helpers.makePropertyName(self, "metadata");
    const symbol_metadata = try self.addExtraNode(.static_member_expression, zero_span, &.{
        @backingInt(symbol_ref2), @backingInt(metadata_prop), 0,
    });

    // typeof Symbol === "function" && Symbol.metadata
    const and_expr = try self.ast.addNode(.{
        .tag = .binary_expression,
        .span = zero_span,
        .data = .{ .binary = .{ .left = typeof_check, .right = symbol_metadata, .flags = @backingInt(Kind.amp2) } },
    });

    // Object.create(null)
    const object_ref = try es_helpers.makeGlobalRef(self, "Object");
    const create_key = try es_helpers.makePropertyName(self, "create");
    const obj_create = try self.addExtraNode(.static_member_expression, zero_span, &.{
        @backingInt(object_ref), @backingInt(create_key), 0,
    });
    const null_arg = try es_helpers.makeNullLiteral(self);
    const null_args = try self.ast.addNodeList(&.{null_arg});
    const obj_create_call = try self.addExtraNode(.call_expression, zero_span, &.{
        @backingInt(obj_create), null_args.start, null_args.len, 0,
    });

    // void 0
    const void0 = try es_helpers.makeVoidZero(self, .{ .start = 0, .end = 0 });

    // ... ? Object.create(null) : void 0
    const ternary = try self.ast.addNode(.{
        .tag = .conditional_expression,
        .span = zero_span,
        .data = .{ .ternary = .{ .a = and_expr, .b = obj_create_call, .c = void0 } },
    });

    // const _metadata = ...;
    const metadata_span = try self.ast.addString(metadata_name);
    const metadata_binding = try es_helpers.makeExactSyntheticBindingFromSpan(self, metadata_span);
    const declarator = try self.addExtraNode(.variable_declarator, zero_span, &.{
        @backingInt(metadata_binding), none, @backingInt(ternary),
    });
    const decl_list = try self.ast.addNodeList(&.{declarator});
    return self.addExtraNode(.variable_declaration, zero_span, &.{
        2, decl_list.start, decl_list.len, // 2 = const
    });
}

/// Foo = _classThis = _classDescriptor.value; 문 생성
/// `class_name_node` 는 원래 클래스 이름 바인딩(익명·`default` 면 `.none`) — 심볼을 물려준다.
pub fn buildClassReassign(
    self: anytype,
    class_name: []const u8,
    exact_class_name_binding: NodeIndex,
    classThis_span: Span,
    class_descriptor_read_refs: *std.ArrayList(NodeIndex),
    class_this_write_refs: *std.ArrayList(NodeIndex),
    class_name_write_refs: *std.ArrayList(NodeIndex),
) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };

    // _classDescriptor.value
    const desc_ref = try es_helpers.makeSyntheticRef(self, "_classDescriptor");
    try class_descriptor_read_refs.append(self.allocator, desc_ref);
    const value_key = try es_helpers.makePropertyName(self, "value");
    const desc_value = try self.addExtraNode(.static_member_expression, zero_span, &.{
        @backingInt(desc_ref), @backingInt(value_key), 0,
    });

    // _classThis = _classDescriptor.value
    const classThis_ref = try es_helpers.makeExactSyntheticRefFromSpan(self, classThis_span);
    try class_this_write_refs.append(self.allocator, classThis_ref);
    const inner_assign = try self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = zero_span,
        .data = .{ .binary = .{ .left = classThis_ref, .right = desc_value, .flags = 0 } },
    });

    // Foo = _classThis = ...
    const foo_ref = try self.makeIdentifierRefWithSymbol(try self.ast.addString(class_name), exact_class_name_binding);
    try class_name_write_refs.append(self.allocator, foo_ref);
    const outer_assign = try self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = zero_span,
        .data = .{ .binary = .{ .left = foo_ref, .right = inner_assign, .flags = 0 } },
    });

    return self.ast.addNode(.{
        .tag = .expression_statement,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = outer_assign, .flags = 0 } },
    });
}

/// __runInitializers(target_span_ref, name) 호출 생성.
/// target은 Span(identifier_reference로 변환)
pub fn buildRunInitializersCall(
    self: anytype,
    target_span: Span,
    init_name: []const u8,
    init_refs: *std.ArrayList(NodeIndex),
    class_this_read_refs: *std.ArrayList(NodeIndex),
) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    const callee = try es_helpers.makeRuntimeHelperRef(self, "__runInitializers");
    // The producer has already resolved this helper name for the binding.
    // Re-running synthetic-name collision checks can turn `_classThis2`
    // into `_classThis22`, leaving one generated use disconnected.
    const target = try es_helpers.makeExactSyntheticRefFromSpan(self, target_span);
    try class_this_read_refs.append(self.allocator, target);
    const init_ref = try es_helpers.makeSyntheticRef(self, init_name);
    try init_refs.append(self.allocator, init_ref);
    const args = try self.ast.addNodeList(&.{ target, init_ref });
    return self.addExtraNode(.call_expression, zero_span, &.{
        @backingInt(callee), args.start, args.len, 0,
    });
}

/// __runInitializers(target_node, name) 호출 생성.
/// target은 이미 생성된 NodeIndex (예: this)
pub fn buildRunInitializersCall2(self: anytype, target_node: NodeIndex, init_name: []const u8, init_ref_out: *NodeIndex) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    const callee = try es_helpers.makeRuntimeHelperRef(self, "__runInitializers");
    const init_ref = try es_helpers.makeSyntheticRef(self, init_name);
    init_ref_out.* = init_ref;
    const args = try self.ast.addNodeList(&.{ target_node, init_ref });
    return self.addExtraNode(.call_expression, zero_span, &.{
        @backingInt(callee), args.start, args.len, 0,
    });
}

/// IIFE 내부 let 선언들 생성.
/// let _classDecorators = [...]; let _classDescriptor; let _classExtraInitializers = []; let _classThis;
/// let _instanceExtraInitializers = []; (instance decorator 있을 때)
pub fn buildStage3LetDeclarations(
    self: anytype,
    class_deco_start: u32,
    class_deco_len: u32,
    member_infos: []Stage3MemberInfo,
    has_instance: bool,
    has_static: bool,
    class_this_name: []const u8,
    class_decorators_binding: *NodeIndex,
    class_descriptor_binding: *NodeIndex,
    class_extra_initializers_binding: *NodeIndex,
    class_this_binding: *NodeIndex,
    static_extra_initializers_binding: *NodeIndex,
    instance_extra_initializers_binding: *NodeIndex,
) Error![]NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    const none = @backingInt(NodeIndex.none);
    var stmts: std.ArrayList(NodeIndex) = .empty;
    defer stmts.deinit(self.allocator);

    // let _classThis; — static { _classThis = this; } 에서 항상 사용
    const class_this = try makeLetWithExactBinding(self, zero_span, class_this_name, .none);
    class_this_binding.* = class_this.binding;
    try stmts.append(self.allocator, class_this.declaration);

    // class decorator가 있으면 추가 변수 (식 평가는 소스 순서 — class body보다 먼저)
    if (class_deco_len > 0) {
        // let _classDecorators = [dec1, dec2]; (IIFE 최상단에서 평가 — TC39 소스 순서)
        const decos = try collectStage3Decorators(self, class_deco_start, class_deco_len);
        defer self.allocator.free(decos);
        const deco_list = try self.ast.addNodeList(decos);
        const deco_arr = try self.ast.addNode(.{ .tag = .array_expression, .span = zero_span, .data = .{ .list = deco_list } });
        const class_decorators = try makeLetWithBinding(self, zero_span, "_classDecorators", deco_arr);
        class_decorators_binding.* = class_decorators.binding;
        try stmts.append(self.allocator, class_decorators.declaration);

        // let _classDescriptor;
        const class_descriptor = try makeLetWithBinding(self, zero_span, "_classDescriptor", .none);
        class_descriptor_binding.* = class_descriptor.binding;
        try stmts.append(self.allocator, class_descriptor.declaration);

        // let _classExtraInitializers = [];
        const empty_arr_list = try self.ast.addNodeList(&.{});
        const empty_arr = try self.ast.addNode(.{ .tag = .array_expression, .span = zero_span, .data = .{ .list = empty_arr_list } });
        const class_extra_initializers = try makeLetWithBinding(self, zero_span, "_classExtraInitializers", empty_arr);
        class_extra_initializers_binding.* = class_extra_initializers.binding;
        try stmts.append(self.allocator, class_extra_initializers.declaration);
    }

    // instance/static extra initializers
    if (has_instance) {
        const empty_arr_list = try self.ast.addNodeList(&.{});
        const empty_arr = try self.ast.addNode(.{ .tag = .array_expression, .span = zero_span, .data = .{ .list = empty_arr_list } });
        const instance_extra_initializers = try makeLetWithBinding(self, zero_span, "_instanceExtraInitializers", empty_arr);
        instance_extra_initializers_binding.* = instance_extra_initializers.binding;
        try stmts.append(self.allocator, instance_extra_initializers.declaration);
    }
    if (has_static) {
        const empty_arr_list = try self.ast.addNodeList(&.{});
        const empty_arr = try self.ast.addNode(.{ .tag = .array_expression, .span = zero_span, .data = .{ .list = empty_arr_list } });
        const static_extra_initializers = try makeLetWithBinding(self, zero_span, "_staticExtraInitializers", empty_arr);
        static_extra_initializers_binding.* = static_extra_initializers.binding;
        try stmts.append(self.allocator, static_extra_initializers.declaration);
    }

    // member decorator 변수 + initializers + descriptor 변수
    for (member_infos) |*info| {
        if (info.deco_var_name) |vname| {
            const decorator_array = try makeLetWithBinding(self, zero_span, vname, .none);
            info.deco_binding = decorator_array.binding;
            try stmts.append(self.allocator, decorator_array.declaration);
        }
        if (info.descriptor_name) |dname| {
            // let _private_method_descriptor;
            const descriptor = try makeLetWithBinding(self, zero_span, dname, .none);
            info.descriptor_binding = descriptor.binding;
            try stmts.append(self.allocator, descriptor.declaration);
        }
        if (info.initializers_name) |init_name| {
            const empty_arr_list = try self.ast.addNodeList(&.{});
            const empty_arr = try self.ast.addNode(.{ .tag = .array_expression, .span = zero_span, .data = .{ .list = empty_arr_list } });
            const initializers = try makeLetWithBinding(self, zero_span, init_name, empty_arr);
            info.initializers_binding = initializers.binding;
            try stmts.append(self.allocator, initializers.declaration);
        }
        if (info.extra_initializers_name) |extra_name| {
            const empty_arr_list2 = try self.ast.addNodeList(&.{});
            const empty_arr2 = try self.ast.addNode(.{ .tag = .array_expression, .span = zero_span, .data = .{ .list = empty_arr_list2 } });
            const extra_initializers = try makeLetWithBinding(self, zero_span, extra_name, empty_arr2);
            info.extra_initializers_binding = extra_initializers.binding;
            try stmts.append(self.allocator, extra_initializers.declaration);
        }
    }

    _ = none;
    return stmts.toOwnedSlice(self.allocator);
}

/// object property { key: value } 노드 생성
pub fn makeObjProp(self: anytype, key: NodeIndex, value: NodeIndex) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    return self.ast.addNode(.{
        .tag = .object_property,
        .span = zero_span,
        .data = .{ .binary = .{ .left = key, .right = value, .flags = 0 } },
    });
}

/// let name = init; 또는 let name; 선언 생성
pub fn makeLet(self: anytype, span: Span, name: []const u8, init: NodeIndex) Error!NodeIndex {
    return (try makeLetWithBinding(self, span, name, init)).declaration;
}

const LetWithBinding = struct {
    declaration: NodeIndex,
    binding: NodeIndex,
};

fn makeLetWithBinding(self: anytype, span: Span, name: []const u8, init: NodeIndex) Error!LetWithBinding {
    const name_span = try self.ast.addString(name);
    const binding = try es_helpers.makeSyntheticBinding(self, name_span);
    return try makeLetDeclarationWithBinding(self, span, binding, init);
}

/// Build a declaration around a spelling that has already been resolved.
/// Re-running the global synthetic allocator can silently select another
/// spelling than the exact references attached to this binding.
fn makeLetWithExactBinding(self: anytype, span: Span, name: []const u8, init: NodeIndex) Error!LetWithBinding {
    const binding = try es_helpers.makeExactSyntheticBinding(self, name);
    return try makeLetDeclarationWithBinding(self, span, binding, init);
}

fn makeLetDeclarationWithBinding(self: anytype, span: Span, binding: NodeIndex, init: NodeIndex) Error!LetWithBinding {
    const declarator = try self.addExtraNode(.variable_declarator, span, &.{
        @backingInt(binding), @backingInt(NodeIndex.none), @backingInt(init),
    });
    const decl_list = try self.ast.addNodeList(&.{declarator});
    const declaration = try self.addExtraNode(.variable_declaration, span, &.{
        1, decl_list.start, decl_list.len, // 1 = let
    });
    return .{ .declaration = declaration, .binding = binding };
}

/// field/accessor decorator용 initializers 변수명 생성 헬퍼.
/// 따옴표 포함된 string_literal 노드에서 clean name을 추출하고
/// _name_initializers / _name_extraInitializers 문자열을 할당한다.
pub const FieldInitNames = struct {
    init_name: []const u8,
    extra_name: []const u8,
    clean_name: []const u8,
};

pub fn buildFieldInitNames(self: anytype, name_node_idx: NodeIndex, name_temp: ?Span) Error!FieldInitNames {
    // A memoized computed key (#5669) names its locals after the key temp.
    const var_name = if (name_temp) |temp| self.ast.getText(temp) else extractCleanVarName(self, name_node_idx);
    // clean_name은 #을 포함 (private field identity), var_name은 # 제거 (JS 변수명)
    // A memoized computed key (#5669) has no name node.
    const raw_name = if (name_node_idx.isNone()) "" else self.ast.getText(self.ast.getNode(name_node_idx).data.string_ref);
    const clean_name = if (raw_name.len >= 2 and raw_name[0] == '"')
        raw_name[1 .. raw_name.len - 1]
    else
        raw_name;
    const init_name = try memberLocalName(self, "_{s}_initializers", .{var_name});
    const extra_name = try memberLocalName(self, "_{s}_extraInitializers", .{var_name});
    return .{ .init_name = init_name, .extra_name = extra_name, .clean_name = clean_name };
}

/// if (_metadata) Object.defineProperty(_classThis, Symbol.metadata, { enumerable: true, configurable: true, writable: true, value: _metadata });
pub fn buildMetadataDefineProperty(
    self: anytype,
    classThis_span: Span,
    metadata_refs: *std.ArrayList(NodeIndex),
    class_this_read_refs: *std.ArrayList(NodeIndex),
) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };

    // _metadata (condition)
    const metadata_cond = try makeMetadataRef(self, metadata_refs);

    // Object.defineProperty(_classThis, Symbol.metadata, { enumerable: true, configurable: true, writable: true, value: _metadata })
    const object_ref = try es_helpers.makeGlobalRef(self, "Object");
    const defprop_key = try es_helpers.makePropertyName(self, "defineProperty");
    const obj_defprop = try es_helpers.makeStaticMember(self, object_ref, defprop_key, zero_span);

    // arg1: _classThis
    const ct_ref = try es_helpers.makeExactSyntheticRefFromSpan(self, classThis_span);
    try class_this_read_refs.append(self.allocator, ct_ref);

    // arg2: Symbol.metadata
    const sym_ref = try es_helpers.makeGlobalRef(self, "Symbol");
    const meta_key = try es_helpers.makePropertyName(self, "metadata");
    const sym_meta = try es_helpers.makeStaticMember(self, sym_ref, meta_key, zero_span);

    // arg3: { enumerable: true, configurable: true, writable: true, value: _metadata }
    const enum_k = try es_helpers.makePropertyName(self, "enumerable");
    const enum_v = try es_helpers.makeBoolLiteral(self, true);
    const conf_k = try es_helpers.makePropertyName(self, "configurable");
    const conf_v = try es_helpers.makeBoolLiteral(self, true);
    const writ_k = try es_helpers.makePropertyName(self, "writable");
    const writ_v = try es_helpers.makeBoolLiteral(self, true);
    const val_k = try es_helpers.makePropertyName(self, "value");
    const val_v = try makeMetadataRef(self, metadata_refs);

    const p1 = try makeObjProp(self, enum_k, enum_v);
    const p2 = try makeObjProp(self, conf_k, conf_v);
    const p3 = try makeObjProp(self, writ_k, writ_v);
    const p4 = try makeObjProp(self, val_k, val_v);
    const props_list = try self.ast.addNodeList(&.{ p1, p2, p3, p4 });
    const desc_obj = try self.ast.addNode(.{ .tag = .object_expression, .span = zero_span, .data = .{ .list = props_list } });

    const call_args = try self.ast.addNodeList(&.{ ct_ref, sym_meta, desc_obj });
    const call = try self.addExtraNode(.call_expression, zero_span, &.{
        @backingInt(obj_defprop), call_args.start, call_args.len, 0,
    });

    // if (_metadata) call;
    const call_stmt = try self.ast.addNode(.{
        .tag = .expression_statement,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = call, .flags = 0 } },
    });
    const body_list = try self.ast.addNodeList(&.{call_stmt});
    const body = try self.ast.addNode(.{
        .tag = .block_statement,
        .span = zero_span,
        .data = .{ .list = body_list },
    });

    return self.ast.addNode(.{
        .tag = .if_statement,
        .span = zero_span,
        .data = .{ .ternary = .{ .a = metadata_cond, .b = body, .c = .none } },
    });
}

/// getter method_definition 생성 헬퍼: get key() { return return_expr; }
/// private method → getter 변환, accessor → getter 생성 양쪽에서 공용.
pub fn buildGetterMethod(self: anytype, key: NodeIndex, return_expr: NodeIndex, is_static: bool, span: Span) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };
    const return_stmt = try self.ast.addNode(.{
        .tag = .return_statement,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = return_expr, .flags = 0 } },
    });
    const body_list = try self.ast.addNodeList(&.{return_stmt});
    const getter_body = try self.ast.addNode(.{
        .tag = .block_statement,
        .span = zero_span,
        .data = .{ .list = body_list },
    });
    const empty_params = try self.ast.addNodeList(&.{});
    const empty_params_node = try self.ast.addFormalParameters(empty_params, span);
    const empty_decos = try self.ast.addNodeList(&.{});
    const getter_flags: u32 = 0x02 | (if (is_static) @as(u32, 0x01) else 0);
    return self.addExtraNode(.method_definition, span, &.{
        @backingInt(key),
        @backingInt(empty_params_node),
        @backingInt(getter_body),
        getter_flags,
        empty_decos.start,
        empty_decos.len,
    });
}

/// setter method_definition 생성 헬퍼: set key(value) { assign_target = value; }
/// param name 은 Babel/SWC 관례대로 "value" 고정. assign_target 은 caller 가 pre-build
/// (예: this.#storage 노드). buildGetterMethod 와 대칭.
pub fn buildSetterMethod(self: anytype, key: NodeIndex, assign_target: NodeIndex, is_static: bool, span: Span) Error!NodeIndex {
    return (try buildSetterMethodWithHandles(self, key, assign_target, is_static, span)).method;
}

/// Exact nodes carried until the generated setter's output scope is known.
pub const GeneratedSetterHandles = struct {
    method: NodeIndex,
    parameter: NodeIndex,
    value_reference: NodeIndex,
};

pub fn buildSetterMethodWithHandles(self: anytype, key: NodeIndex, assign_target: NodeIndex, is_static: bool, span: Span) Error!GeneratedSetterHandles {
    const val_span = try self.ast.addString("value");
    const val_param = try es_helpers.makeSyntheticBinding(self, val_span);
    const params_list = try self.ast.addNodeList(&.{val_param});
    const params_node = try self.ast.addFormalParameters(params_list, span);

    const val_ref = try es_helpers.makeSyntheticRefFromSpan(self, val_span);
    const assign = try self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = span,
        .data = .{ .binary = .{ .left = assign_target, .right = val_ref, .flags = 0 } },
    });
    const assign_stmt = try self.ast.addNode(.{
        .tag = .expression_statement,
        .span = span,
        .data = .{ .unary = .{ .operand = assign, .flags = 0 } },
    });
    const body_list = try self.ast.addNodeList(&.{assign_stmt});
    const body = try self.ast.addNode(.{
        .tag = .block_statement,
        .span = span,
        .data = .{ .list = body_list },
    });
    const empty_decos = try self.ast.addNodeList(&.{});
    const setter_flags: u32 = 0x04 | (if (is_static) @as(u32, 0x01) else 0);
    return .{
        .method = try self.addExtraNode(.method_definition, span, &.{
            @backingInt(key),
            @backingInt(params_node),
            @backingInt(body),
            setter_flags,
            empty_decos.start,
            empty_decos.len,
        }),
        .parameter = val_param,
        .value_reference = val_ref,
    };
}

/// 멤버 이름이 든 지역 변수 이름을 만든다. 문자열·숫자 key 에는 공백이나 따옴표처럼
/// 식별자에 못 쓰는 문자가 올 수 있으므로 그때는 `_` 로 바꾼다. caller 가 free.
pub fn memberLocalName(self: anytype, comptime format: []const u8, args: anytype) @import("../failure.zig").Error![]const u8 {
    const unicode = @import("../../lexer/unicode.zig");
    const name = try std.fmt.allocPrint(self.allocator, format, args);
    const valid = valid: {
        const view = std.unicode.Utf8View.init(name) catch break :valid false;
        var codepoints = view.iterator();
        while (codepoints.nextCodepoint()) |codepoint| {
            if (!unicode.isIdentifierContinue(codepoint)) break :valid false;
        }
        break :valid true;
    };
    if (!valid) for (name) |*byte| {
        if (!std.ascii.isAlphanumeric(byte.*) and byte.* != '_' and byte.* != '$') byte.* = '_';
    };
    return name;
}

/// 문자열 리터럴 노드에서 JS 변수명으로 사용 가능한 이름 추출.
/// 따옴표 제거 ("\"foo\"" → "foo") + # 제거 ("#foo" → "foo").
/// string_literal 이 아닌 노드 (computed expression 의 non-literal inner 등) 는
/// `data.string_ref` 가 다른 union variant 와 메모리 공유라 garbage span 으로
/// 읽혀 slice panic 을 일으킨다 → tag guard 로 빈 문자열 반환.
pub fn extractCleanVarName(self: anytype, name_node_idx: NodeIndex) []const u8 {
    if (name_node_idx.isNone()) return "";
    const name_node = self.ast.getNode(name_node_idx);
    if (name_node.tag != .string_literal) return "";
    const raw_name = self.ast.getText(name_node.data.string_ref);
    const clean = if (raw_name.len >= 2 and raw_name[0] == '"')
        raw_name[1 .. raw_name.len - 1]
    else
        raw_name;
    return if (clean.len > 0 and clean[0] == '#') clean[1..] else clean;
}

/// __esDecorate 호출문을 static_block_stmts에 추가하는 헬퍼
pub fn appendEsDecorateStmt(
    self: anytype,
    stmts: *std.ArrayList(NodeIndex),
    info: *Stage3MemberInfo,
    metadata_refs: *std.ArrayList(NodeIndex),
    static_extra_initializer_refs: *std.ArrayList(NodeIndex),
    instance_extra_initializer_refs: *std.ArrayList(NodeIndex),
    deco_apply_ref: *NodeIndex,
) Error!void {
    const zero_span = Span{ .start = 0, .end = 0 };
    const call = try buildEsDecorateCall(self, info, metadata_refs, static_extra_initializer_refs, instance_extra_initializer_refs, deco_apply_ref);
    try stmts.append(self.allocator, try es_helpers.makeExprStmt(self, call, zero_span));
}

fn makeMetadataRef(self: anytype, refs: *std.ArrayList(NodeIndex)) Error!NodeIndex {
    const reference = try es_helpers.makeSyntheticRef(self, "_metadata");
    try refs.append(self.allocator, reference);
    return reference;
}
