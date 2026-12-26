//! ES 다운레벨링 공통 헬퍼
//!
//! 임시 변수 생성, void 0, null 비교 등 여러 ES 버전 변환에서 공유하는 유틸리티.
//!
//! 참고:
//! - esbuild: internal/js_parser/js_parser_lower_class.go (privateTempRef 패턴)
//! - `== null` vs `=== null`: JS에서 `x == null`은 null과 undefined 모두 체크 (loose equality)

const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const lost = @import("failure.zig").lost;
const ast_mod = @import("../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const VariableDeclarationKind = ast_mod.VariableDeclarationKind;
const token_mod = @import("../lexer/token.zig");
const Span = token_mod.Span;
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const symbol_mod = @import("../semantic/symbol.zig");
const Scanner = @import("../lexer/scanner.zig").Scanner;
const string_escape = @import("../string_escape.zig");
const cooked_name = @import("cooked_name.zig");

/// Whether standalone output assigns this generated binding's final spelling
/// from its exact SymbolId after all lowering has established the output scopes.
/// Keep this policy shared with transforms that otherwise assign an earlier
/// block-scoping rename to the same generated identity.
pub fn isStandaloneLateOutputNameSymbol(symbol: symbol_mod.Symbol) bool {
    const kind = symbol.synthetic_kind orelse return false;
    return switch (kind) {
        .runtime_helper_preamble,
        .runtime_helper_import,
        .namespace_iife_parameter,
        .enum_iife_parameter,
        .optional_catch_binding,
        .stage3_metadata_binding,
        .stage3_class_this_binding,
        .stage3_class_decorator_binding,
        .stage3_member_decorator_binding,
        .generator_state_parameter,
        .class_super_parameter,
        .new_target_capture_binding,
        .this_capture_binding,
        .arguments_capture_binding,
        .class_self_write_binding,
        .class_self_alias_binding,
        .anonymous_class_export_binding,
        .anonymous_class_expression_binding,
        .block_scoping_loop_binding,
        .for_of_step_binding,
        .object_super_home_binding,
        .block_scoping_loop_ret_binding,
        .tagged_template_function_binding,
        .standalone_temp_binding,
        .standalone_generated_binding,
        .lexical_initialization_flag,
        => true,

        .implicit_arguments,
        .default_export,
        .enum_iife_member,
        .cjs_exports,
        .cjs_require,
        .esm_init,
        .worklet_factory_local,
        .cjs_wrapper_exports_parameter,
        .cjs_wrapper_module_parameter,
        .cjs_runtime_factory,
        .cjs_runtime_internal_local,
        .bundler_runtime_helper,
        .esm_runtime_internal_local,
        .esm_interop_runtime_internal_local,
        .hmr_runtime_internal_local,
        .require_shim_local,
        => false,
    };
}

/// static private field descriptor 선언 생성: `var _x = { writable: true, value: initValue };`
/// __classStaticPrivateFieldSpecGet/Set 헬퍼가 descriptor 객체의 value/get/set 슬롯을 읽는다.
///
/// #3680-F1: descriptor 는 class body 밖 (모듈 top-level / IIFE) 에 emit 되므로 init 안의
/// `super.x` 는 raw 로 두면 SyntaxError. init visit 동안 `current_super_in_extracted_fn=true`
/// + `current_super_is_static=true` 로 강제 lowering (static private field → static super 의미).
///
/// V1 fix: `class_name_span` 이 주어지면 init visit 동안 current_super_static_receiver 를
/// 그 class 의 이름으로 set — 그러면 buildSuperReceiver 가 raw `this` 가 아닌 class 식별자를
/// receiver 로 사용. 추출 위치가 module top-level (this=undefined in ESM) 인 점을 보정한다.
/// `null` 이면 호출자가 class 이름 없는 컨텍스트 (익명 IIFE 등) — fallback 으로 raw `this` 유지.
pub fn buildStaticPrivateFieldDescriptor(self: anytype, var_name: []const u8, init_idx: NodeIndex, span: Span, class_name_span: ?Span, binding_node: NodeIndex) !NodeIndex {
    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);
    const source_class_scope = self.current_scope;
    const output_scope = if (self.semantic_edit_enabled)
        self.outputScopeParent(source_class_scope)
    else
        source_class_scope;

    // Every emitted descriptor owns its shape tag. The runtime must not read
    // Object.prototype to distinguish data members from accessors.
    const kind_key = try makePropertyName(self, "kind");
    const kind_value = try makeNumericLiteral(self, 0);
    try self.scratch.append(self.allocator, try self.ast.addNode(.{
        .tag = .object_property,
        .span = span,
        .data = .{ .binary = .{ .left = kind_key, .right = kind_value, .flags = 0 } },
    }));

    const writable_key = try makePropertyName(self, "writable");
    const true_span = try self.ast.addString("true");
    const true_val = try self.ast.addNode(.{
        .tag = .boolean_literal,
        .span = true_span,
        .data = .{ .none = 1 },
    });
    try self.scratch.append(self.allocator, try self.ast.addNode(.{
        .tag = .object_property,
        .span = span,
        .data = .{ .binary = .{ .left = writable_key, .right = true_val, .flags = 0 } },
    }));

    // #3680-F1 / #4801: 클래스 밖 descriptor 로 옮기는 init — `this`·`super` 를 클래스 기준으로.
    const static_ctx = try enterStaticInitContext(self, class_name_span);
    defer leaveStaticInitContext(self, static_ctx);

    const value_key = try makePropertyName(self, "value");
    const value_init = if (!init_idx.isNone()) try @import("class_strict_context.zig").visitInitializer(self, init_idx, source_class_scope, output_scope) else try makeVoidZero(self, span);
    if (self.semantic_edit_enabled and !init_idx.isNone())
        try self.reparentMovedStaticInitializerScopes(value_init, source_class_scope, output_scope);
    const named_init = if (init_idx.isNone()) value_init else blk: {
        self.current_scope = output_scope;
        defer self.current_scope = source_class_scope;
        break :blk try @import("parameter_environment.zig").finishRuntimeKeyClass(self, null, init_idx, value_init, false, output_scope, span);
    };
    try self.scratch.append(self.allocator, try self.ast.addNode(.{
        .tag = .object_property,
        .span = span,
        .data = .{ .binary = .{ .left = value_key, .right = named_init, .flags = 0 } },
    }));

    const obj = try makeObjectLiteral(self, self.scratch.items[scratch_top..], span);

    const binding = if (binding_node.isNone()) try makeExactSyntheticBinding(self, var_name) else binding_node;
    const declarator = try makeDeclarator(self, binding, obj, span);
    return makeVarDeclaration(self, &.{declarator}, .@"var", span);
}

/// A static private method is read-only; an accessor has independent get/set slots.
/// Both accessor halves share one descriptor, regardless of declaration order.
pub fn buildStaticPrivateMethodDescriptor(self: anytype, var_name: []const u8, method_fn: ?NodeIndex, getter_fn: ?NodeIndex, setter_fn: ?NodeIndex, span: Span, binding_node: NodeIndex) !NodeIndex {
    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);

    const kind_key = try makePropertyName(self, "kind");
    const kind_value = try makeNumericLiteral(self, if (method_fn != null) 0 else 1);
    try self.scratch.append(self.allocator, try self.ast.addNode(.{
        .tag = .object_property,
        .span = span,
        .data = .{ .binary = .{ .left = kind_key, .right = kind_value, .flags = 0 } },
    }));

    if (method_fn) |value| {
        const key = try makePropertyName(self, "value");
        try self.scratch.append(self.allocator, try self.ast.addNode(.{
            .tag = .object_property,
            .span = span,
            .data = .{ .binary = .{ .left = key, .right = value, .flags = 0 } },
        }));
        const writable_key = try makePropertyName(self, "writable");
        const false_span = try self.ast.addString("false");
        const false_val = try self.ast.addNode(.{
            .tag = .boolean_literal,
            .span = false_span,
            .data = .{ .none = 0 },
        });
        try self.scratch.append(self.allocator, try self.ast.addNode(.{
            .tag = .object_property,
            .span = span,
            .data = .{ .binary = .{ .left = writable_key, .right = false_val, .flags = 0 } },
        }));
    } else {
        // Both slots are own properties even for one-sided accessors. An
        // inherited getter/setter must never change the descriptor's shape.
        const get_key = try makePropertyName(self, "get");
        const get_value = if (getter_fn) |value| value else try makeVoidZero(self, span);
        try self.scratch.append(self.allocator, try self.ast.addNode(.{
            .tag = .object_property,
            .span = span,
            .data = .{ .binary = .{ .left = get_key, .right = get_value, .flags = 0 } },
        }));
        const set_key = try makePropertyName(self, "set");
        const set_value = if (setter_fn) |value| value else try makeVoidZero(self, span);
        try self.scratch.append(self.allocator, try self.ast.addNode(.{
            .tag = .object_property,
            .span = span,
            .data = .{ .binary = .{ .left = set_key, .right = set_value, .flags = 0 } },
        }));
    }

    const obj = try makeObjectLiteral(self, self.scratch.items[scratch_top..], span);
    const binding = if (binding_node.isNone())
        try makeExactSyntheticBinding(self, var_name)
    else
        binding_node;
    const declarator = try makeDeclarator(self, binding, obj, span);
    return makeVarDeclaration(self, &.{declarator}, .@"var", span);
}

/// Move only native descriptor storage before the class. Its value is assigned
/// at the original initialization point, preserving early private-read TypeError
/// and all initializer side effects without sharing storage across iterations.
pub fn splitPrivateDescriptorStorage(self: anytype, descriptor: NodeIndex, name: []const u8, binding: NodeIndex, symbol_id: ?u32, pre: *std.ArrayList(NodeIndex), span: Span) !NodeIndex {
    if (self.options.unsupported.class) return descriptor;
    const declaration = self.ast.getNode(descriptor);
    const extra = declaration.data.extra;
    const list_start = self.ast.extra_data.items[extra + 1];
    const declarator = self.ast.getNode(@fromBackingInt(@intCast(self.ast.extra_data.items[list_start])));
    const value: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[declarator.data.extra + 2]));
    const parts = try buildCapturedFunctionAssignment(self, name, value, span, binding, symbol_id);
    try pre.append(self.allocator, parts.declaration);
    return parts.assignment;
}

/// Reserve one exact WeakSet/descriptor binding for each private method name.
/// Getter and setter mappings intentionally share the same binding identity.
pub fn reservePrivateMethodWeakSetSymbols(self: anytype, mappings: anytype, scope: ScopeId, span: Span) !void {
    if (!self.semantic_edit_enabled or mappings.len == 0) return;
    if (scope.isNone()) return giveUp(self, "private method helper has no planned output scope", .{});

    for (mappings, 0..) |*mapping, i| {
        if (mapping.weakset_symbol_id != null) continue;
        var shared_binding: NodeIndex = .none;
        var shared_symbol_id: ?u32 = null;
        for (mappings[0..i]) |*previous| {
            if (!std.mem.eql(u8, previous.weakset_name, mapping.weakset_name)) continue;
            shared_binding = previous.weakset_binding_node;
            shared_symbol_id = previous.weakset_symbol_id;
            break;
        }

        if (!shared_binding.isNone()) {
            mapping.weakset_binding_node = shared_binding;
            mapping.weakset_symbol_id = shared_symbol_id orelse
                return giveUp(self, "shared private method helper has no SymbolId", .{});
            continue;
        }

        const binding = try makeExactSyntheticBinding(self, mapping.weakset_name);
        const symbol_id = try self.declareSyntheticInScope(binding, span, privateStorageSymbolKind(self), scope) orelse
            return giveUp(self, "private method helper has no direct SymbolId", .{});
        mapping.weakset_binding_node = binding;
        mapping.weakset_symbol_id = @backingInt(symbol_id);
        try self.private_helper_symbol_ids.put(self.allocator, @backingInt(symbol_id), {});
    }
}

/// Reserve exact function bindings for extracted private methods. A method
/// that captures class-self gets an inner binding in its reserved factory
/// scope; captured instance methods also get the outer closure variable used
/// by references in the class helper scope.
pub fn reservePrivateMethodFunctionSymbols(self: anytype, mappings: anytype, field_mappings: anytype, scope: ScopeId, span: Span) !void {
    if (!self.semantic_edit_enabled or mappings.len == 0) return;
    if (scope.isNone()) return giveUp(self, "private method function has no planned output scope", .{});

    for (mappings) |*mapping| {
        const capture_class_self_id = try privateMethodNeedsClassSelfCapture(self, mapping.*, mappings, field_mappings);
        const captures_class_self = capture_class_self_id != null;
        mapping.capture_class_self_symbol_id = capture_class_self_id;
        const function_scope = if (captures_class_self)
            try self.reserveGeneratedFunctionScope(scope)
        else
            scope;
        const binding = try makeExactSyntheticBinding(self, mapping.func_name);
        const symbol_id = try self.declareSyntheticInScope(binding, span, .function_decl, function_scope) orelse
            return giveUp(self, "private method function has no direct SymbolId", .{});
        mapping.func_binding_node = binding;
        mapping.func_symbol_id = @backingInt(symbol_id);
        try self.private_helper_symbol_ids.put(self.allocator, @backingInt(symbol_id), {});
        if (captures_class_self) {
            mapping.func_factory_scope = function_scope;
            if (mapping.class_name == null) {
                const outer_binding = try makeExactSyntheticBinding(self, mapping.func_name);
                const outer_symbol_id = try self.declareSyntheticInScope(outer_binding, span, privateStorageSymbolKind(self), scope) orelse
                    return giveUp(self, "captured private method function has no outer SymbolId", .{});
                mapping.func_outer_binding_node = outer_binding;
                mapping.func_outer_symbol_id = @backingInt(outer_symbol_id);
                try self.private_helper_symbol_ids.put(self.allocator, @backingInt(outer_symbol_id), {});
            }
        }
    }
}

/// Match the class-self capture precondition against the parser-owned method
/// node before visiting its body, so its exact binding scopes can be reserved
/// before lowering creates references to sibling methods.
fn privateMethodNeedsClassSelfCapture(self: anytype, pm: anytype, method_mappings: anytype, field_mappings: anytype) !?u32 {
    if (!self.semantic_edit_enabled) return null;
    const class_name_node = if (!pm.class_name_node.isNone()) pm.class_name_node else self.current_class_name_node;
    if (class_name_node.isNone()) return null;
    const class_self_id = self.current_class_self_symbol_id orelse self.getSymbolIdAt(class_name_node) orelse return null;
    const source_owner = if (!pm.source_member_idx.isNone()) pm.source_member_idx else pm.member_idx;
    if (source_owner.isNone()) return null;

    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(self.allocator);
    const source_node = self.ast.getNode(source_owner);
    if (source_node.tag == .method_definition) {
        const params = self.readNodeIdx(source_node.data.extra, ast_mod.MethodExtra.params);
        const body = self.readNodeIdx(source_node.data.extra, ast_mod.MethodExtra.body);
        if (!params.isNone()) try stack.append(self.allocator, params);
        if (!body.isNone()) try stack.append(self.allocator, body);
    } else {
        try stack.append(self.allocator, source_owner);
    }
    while (stack.pop()) |current| {
        if (current.isNone() or @backingInt(current) >= self.ast.nodes.items.len) continue;
        const raw = @backingInt(current);
        if (seen.contains(raw)) continue;
        try seen.put(self.allocator, raw, {});
        const node = self.ast.getNode(current);
        if (current != source_owner and (node.tag == .class_declaration or node.tag == .class_expression)) continue;
        if ((node.tag == .identifier_reference or node.tag == .assignment_target_identifier) and
            self.getSymbolIdAt(current) == class_self_id)
        {
            return class_self_id;
        }
        if (node.tag == .private_identifier) {
            const name = self.ast.getText(node.span);
            for (field_mappings) |field| {
                if (field.class_name != null and privateNamesEqual(field.original_name, name)) return class_self_id;
            }
            for (method_mappings) |method| {
                if (method.class_name != null and privateNamesEqual(method.original_name, name)) return class_self_id;
            }
        }
        if (@import("static_class_capture.zig").isDirectEvalCall(self, node)) return class_self_id;
        var children = @import("../parser/ast_walk.zig").children(self.ast, node);
        while (children.next()) |child| try stack.append(self.allocator, child);
    }
    return null;
}

/// A static private brand belongs to its producer's exact class binding.
/// Moved initializers use that class's immutable snapshot; ordinary native
/// class bodies retain the existing class-self reference path.
pub fn makePrivateClassValueRef(self: anytype, class_name: []const u8, class_binding: NodeIndex) !NodeIndex {
    if (try @import("static_class_capture.zig").makeClassBindingReference(self, class_binding)) |capture|
        return capture;
    const current_node = self.current_class_name_node;
    const current_self = self.current_class_self_symbol_id;
    defer self.current_class_name_node = current_node;
    defer self.current_class_self_symbol_id = current_self;
    // An outer class's brand is read through that class, not the one around the read.
    if (!class_binding.isNone() and class_binding != current_node) {
        var index = self.enclosing_class_names.items.len;
        while (index > 0) {
            index -= 1;
            const outer = self.enclosing_class_names.items[index];
            if (outer.node != class_binding) continue;
            self.current_class_name_node = outer.node;
            self.current_class_self_symbol_id = outer.self_symbol;
            break;
        }
    }
    return self.makeUserRefNamed(freshClassNameText(self, class_name, class_binding), class_binding);
}

/// Build a reference to the exact WeakSet/descriptor identity carried by a
/// private method mapping. Attach its exact current/planned use ScopeId now;
/// class assembly only verifies the node and never fills a missing row.
pub fn makePrivateMethodWeakSetRef(self: anytype, mapping: anytype) !NodeIndex {
    return makePrivateExactSyntheticRef(self, mapping.weakset_name, mapping.weakset_symbol_id);
}

/// Reference an extracted private method function when it has a direct
/// producer-owned binding. Captured instance methods resolve to the outer
/// closure variable; their factory return uses the inner function identity.
pub fn makePrivateMethodFunctionRef(self: anytype, mapping: anytype) !NodeIndex {
    if (mapping.func_outer_symbol_id) |symbol_id|
        return makePrivateExactSyntheticRef(self, mapping.func_name, symbol_id);
    if (mapping.func_symbol_id) |symbol_id|
        return makePrivateExactSyntheticRef(self, mapping.func_name, symbol_id);
    if (self.semantic_edit_enabled)
        return giveUp(self, "private method function reference has no producer-selected SymbolId", .{});
    return makeExactSyntheticRef(self, mapping.func_name);
}

/// Extracted static private functions execute outside the class body. Capture
/// the class-self value at descriptor creation, then bind its original name as
/// an immutable lexical alias for the moved method. This preserves class
/// identity after outer reassignment and the class binding's read-only rules.
fn isParameterScopeOwnerTag(tag: Node.Tag) bool {
    return switch (tag) {
        .formal_parameters, .formal_parameter, .assignment_pattern, .assignment_expression, .assignment_target_with_default, .object_pattern, .object_assignment_target, .array_pattern, .array_assignment_target, .parenthesized_expression, .sequence_expression => true,
        else => false,
    };
}

fn isParameterEnvironmentScope(self: anytype, scope: ScopeId) bool {
    if (scope.isNone()) return false;
    const owners = if (self.semantic_editor) |*editor| &editor.scope_owner_map else &self.scope_owner_map;
    var iter = owners.iterator();
    while (iter.next()) |entry| {
        if (entry.value_ptr.* != @backingInt(scope) or entry.key_ptr.* >= self.ast.nodes.items.len) continue;
        if (isParameterScopeOwnerTag(self.ast.nodes.items[entry.key_ptr.*].tag)) return true;
    }
    return false;
}

fn privateFactorySourceHasUnsafeEval(self: anytype, pm: anytype, class_self_id: u32) !bool {
    const Entry = struct { node: NodeIndex, scope: ScopeId, parameters: bool };
    const owner = if (!pm.source_member_idx.isNone()) pm.source_member_idx else pm.member_idx;
    if (owner.isNone()) return false;
    const source = self.ast.getNode(owner);
    const original_scope: ScopeId = if (self.scope_owner_map.get(@backingInt(owner))) |raw| @fromBackingInt(@intCast(raw)) else .none;
    var stack: std.ArrayList(Entry) = .empty;
    defer stack.deinit(self.allocator);
    if (source.tag == .method_definition) {
        try stack.append(self.allocator, .{ .node = self.readNodeIdx(source.data.extra, ast_mod.MethodExtra.params), .scope = original_scope, .parameters = true });
        try stack.append(self.allocator, .{ .node = self.readNodeIdx(source.data.extra, ast_mod.MethodExtra.body), .scope = original_scope, .parameters = false });
    } else try stack.append(self.allocator, .{ .node = owner, .scope = original_scope, .parameters = false });
    while (stack.pop()) |entry| {
        if (entry.node.isNone()) continue;
        const node = self.ast.getNode(entry.node);
        const scope: ScopeId = if (self.scope_owner_map.get(@backingInt(entry.node))) |raw| @fromBackingInt(@intCast(raw)) else entry.scope;
        if (@import("static_class_capture.zig").unsafePrivateFactoryEval(self, node, scope, class_self_id, entry.parameters)) return true;
        if (node.tag == .function_expression or node.tag == .function_declaration or node.tag == .function or node.tag == .method_definition) {
            const params = self.readNodeIdx(node.data.extra, if (node.tag == .method_definition) ast_mod.MethodExtra.params else ast_mod.FunctionExtra.params);
            const body = self.readNodeIdx(node.data.extra, if (node.tag == .method_definition) ast_mod.MethodExtra.body else ast_mod.FunctionExtra.body);
            try stack.append(self.allocator, .{ .node = params, .scope = scope, .parameters = true });
            try stack.append(self.allocator, .{ .node = body, .scope = scope, .parameters = false });
        } else if (node.tag == .arrow_function_expression) {
            try stack.append(self.allocator, .{ .node = self.readNodeIdx(node.data.extra, ast_mod.ArrowExtra.params), .scope = scope, .parameters = true });
            try stack.append(self.allocator, .{ .node = self.readNodeIdx(node.data.extra, ast_mod.ArrowExtra.body), .scope = scope, .parameters = false });
        } else {
            var children = @import("../parser/ast_walk.zig").children(self.ast, node);
            while (children.next()) |child| try stack.append(self.allocator, .{ .node = child, .scope = scope, .parameters = entry.parameters });
        }
    }
    return false;
}

pub fn capturePrivateClassSelf(self: anytype, pm: anytype, function_node: NodeIndex, span: Span) !?NodeIndex {
    if (!self.semantic_edit_enabled) return null;
    const class_name_node = if (!pm.class_name_node.isNone()) pm.class_name_node else self.current_class_name_node;
    if (class_name_node.isNone()) return null;
    const class_self_id = pm.capture_class_self_symbol_id orelse
        self.current_class_self_symbol_id orelse
        self.getSymbolIdAt(class_name_node) orelse
        return null;
    const function_scope = self.outputOwnedScope(function_node) orelse
        return giveUp(self, "static private method has no output function scope", .{});
    if (self.options.unsupported.class and try privateFactorySourceHasUnsafeEval(self, pm, class_self_id))
        self.used_unsupported_static_initializer_dynamic_scope = true;

    var references: std.ArrayList(NodeIndex) = .empty;
    defer references.deinit(self.allocator);
    // Calls of the method in itself. They ask for the outer variable, whose name means the inner
    // function in here.
    var own_calls: std.ArrayList(NodeIndex) = .empty;
    defer own_calls.deinit(self.allocator);
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(self.allocator);
    var has_direct_eval = false;
    var own_read: NodeIndex = .none;
    try stack.append(self.allocator, function_node);
    while (stack.pop()) |current| {
        if (current.isNone() or @backingInt(current) >= self.ast.nodes.items.len) continue;
        const raw = @backingInt(current);
        if (seen.contains(raw)) continue;
        try seen.put(self.allocator, raw, {});
        const node = self.ast.getNode(current);
        if ((node.tag == .identifier_reference or node.tag == .assignment_target_identifier) and
            self.getSymbolIdAt(current) == class_self_id)
        {
            try references.append(self.allocator, current);
        }
        if (node.tag == .identifier_reference and pm.func_outer_symbol_id != null and self.getSymbolIdAt(current) == pm.func_outer_symbol_id)
            try own_calls.append(self.allocator, current);
        if (node.tag == .identifier_reference and pm.func_symbol_id != null and self.getSymbolIdAt(current) == pm.func_symbol_id and
            self.semantic_editor != null and (self.semantic_editor.?.referenceForNode(current) catch null) == null) own_read = current;
        if (@import("static_class_capture.zig").isDirectEvalCall(self, node)) {
            has_direct_eval = true;
        }
        var children = @import("../parser/ast_walk.zig").children(self.ast, node);
        while (children.next()) |child| try stack.append(self.allocator, child);
    }
    // Direct eval can name the class binding through a string, so no AST
    // identifier reference exists to reveal that capture requirement. The
    // source prepass reserves the factory before lowering; lowering may replace
    // class-self writes with the shared write target, so the emitted function
    // can legitimately have no references to the original class-self SymbolId.
    if (pm.func_factory_scope.isNone()) {
        if (references.items.len != 0 or has_direct_eval)
            return giveUp(self, "private method capture was not reserved before exact function emission: {s}", .{pm.func_name});
        return null;
    }
    if (pm.func_symbol_id == null)
        return giveUp(self, "captured private method has no reserved inner function identity", .{});

    const class_name_span = self.ast.getNode(class_name_node).data.string_ref;
    const class_name = pm.class_name orelse self.ast.getText(class_name_span);
    if (!std.mem.eql(u8, self.ast.getText(class_name_span), class_name))
        return giveUp(self, "static private method class name lost its source binding", .{});
    const function_parent = self.outputScopeParent(function_scope);
    const parameter_scope = if (isParameterEnvironmentScope(self, function_parent)) function_parent else ScopeId.none;
    const output_scope = if (parameter_scope.isNone()) function_parent else self.outputScopeParent(parameter_scope);
    if (output_scope.isNone()) return giveUp(self, "static private method has no emitted parent scope", .{});
    const factory_scope = pm.func_factory_scope;
    if (self.outputScopeParent(factory_scope) != output_scope)
        return giveUp(self, "captured private method factory scope has the wrong parent", .{});
    if (pm.class_name == null and (pm.func_outer_binding_node.isNone() or pm.func_outer_symbol_id == null))
        return giveUp(self, "captured private instance method has no outer closure identity", .{});

    try self.reparentGeneratedScope(if (parameter_scope.isNone()) function_scope else parameter_scope, factory_scope);
    if (!own_read.isNone()) try self.trackUserReadFromBinding(own_read, pm.func_binding_node, function_scope);
    for (own_calls.items) |call| try self.rebindOutputReference(call, pm.func_symbol_id.?);

    // The reserved function still needs its factory owner after class-self
    // writes become setter calls. Only remaining reads or direct eval need
    // the original class name, parameter and argument in that factory.
    const needs_capture = references.items.len != 0 or has_direct_eval;
    var capture_binding: NodeIndex = .none;
    var class_alias_decl: NodeIndex = .none;
    if (needs_capture) {
        var capture_counter: u32 = 0;
        const capture_name = try uniqueSyntheticNameAvoidingAnyDynamicEval(self, "__zntc_class_self_value", &capture_counter);
        const capture_name_span = try self.ast.addString(capture_name);
        capture_binding = try makeExactSyntheticBindingFromSpan(self, capture_name_span);
        const capture_symbol = try self.declareSyntheticInScope(capture_binding, span, .parameter, factory_scope) orelse
            return giveUp(self, "static private method capture parameter has no SymbolId", .{});

        const class_alias_name_span = try self.ast.addString(self.ast.getText(class_name_span));
        const class_alias_binding = try makeExactSyntheticBindingFromSpan(self, class_alias_name_span);
        const class_alias_symbol = try self.declareSyntheticInScope(class_alias_binding, span, if (self.options.unsupported.class) .variable_var else .variable_const, factory_scope) orelse
            return giveUp(self, "static private method class alias has no SymbolId", .{});
        const capture_ref = try makeExactSyntheticRefFromSpan(self, capture_name_span);
        try self.addSyntheticRefInScope(capture_ref, capture_symbol, factory_scope, .{ .read = true });
        class_alias_decl = try makeVarDeclaration(
            self,
            &.{try makeDeclarator(self, class_alias_binding, capture_ref, span)},
            if (self.options.unsupported.class) .@"var" else .@"const",
            span,
        );
        if (!self.options.unsupported.class)
            try self.ast.preserve_lexical_declaration_indices.append(self.allocator, @backingInt(class_alias_decl));

        for (references.items) |reference| try self.rebindOutputReference(reference, @backingInt(class_alias_symbol));
    }

    const function_ref = try makePrivateExactSyntheticRefAtScope(self, pm.func_name, pm.func_symbol_id, factory_scope);
    const return_stmt = try self.ast.addNode(.{
        .tag = .return_statement,
        .span = span,
        .data = .{ .unary = .{ .operand = function_ref, .flags = 0 } },
    });
    const factory_body_list = try self.ast.addNodeList(if (needs_capture)
        &.{ class_alias_decl, function_node, return_stmt }
    else
        &.{ function_node, return_stmt });
    const factory_body = try self.ast.addNode(.{
        .tag = .block_statement,
        .span = span,
        .data = .{ .list = factory_body_list },
    });
    try @import("class_strict_context.zig").prependDirective(self, factory_body);
    const params = try self.ast.addFormalParameters(try self.ast.addNodeList(if (needs_capture) &.{capture_binding} else &.{}), span);
    const none = @backingInt(NodeIndex.none);
    const factory_extra = try self.ast.addExtras(&.{ none, @backingInt(params), @backingInt(factory_body), 0, none });
    const factory = try self.ast.addNode(.{
        .tag = .function_expression,
        .span = span,
        .data = .{ .extra = factory_extra },
    });
    try self.bindReservedFunctionOwner(factory_scope, factory);

    if (!needs_capture) return try makeCallExpr(self, factory, &.{}, span);
    const class_ref = try self.makeUserRefNamedAtScope(class_name, class_name_node, output_scope);
    return try makeCallExpr(self, factory, &.{class_ref}, span);
}

/// class member의 key가 non-computed `constructor` 이름인지 판별.
/// IdentifierName/StringLiteral constructor는 실제 class constructor지만,
/// ComputedPropertyName `['constructor']` 는 일반 prototype method 이다.
pub fn isConstructorKey(self: anytype, key_idx: NodeIndex) bool {
    if (key_idx.isNone()) return false;
    const key = self.ast.getNode(key_idx);
    return switch (key.tag) {
        .identifier_reference, .binding_identifier => blk: {
            const raw = self.ast.identifierNameText(key);
            var buffer: [64]u8 = undefined;
            const name = @import("../lexer/scanner.zig").Scanner.decodeIdentifierEscapesInto(raw, &buffer) orelse break :blk false;
            break :blk std.mem.eql(u8, name, "constructor");
        },
        .string_literal => blk: {
            const name = (self.ast.directStaticKeyName(self.allocator, key_idx) catch break :blk false) orelse break :blk false;
            defer self.allocator.free(name);
            break :blk std.mem.eql(u8, name, "constructor");
        },
        else => false,
    };
}

/// A key's StringValue does not distinguish a class constructor from an
/// ordinary object method. Preserve the actual class-member edge, including
/// exact scope-owner aliases produced by copying a source method.
pub fn classConstructorOwner(self: anytype, owner: NodeIndex, node: Node) ?NodeIndex {
    if (node.tag != .method_definition or
        self.ast.readExtra(node.data.extra, ast_mod.MethodExtra.flags) & ast_mod.MethodFlags.is_static != 0 or
        !isConstructorKey(self, self.ast.readExtraNode(node.data.extra, ast_mod.MethodExtra.key))) return null;
    const scope = if (self.semantic_edit_enabled) self.outputOwnedScope(owner) else null;
    for (self.ast.nodes.items, 0..) |class, class_raw| {
        if (class.tag != .class_declaration and class.tag != .class_expression) continue;
        const body_idx = self.ast.readExtraNode(class.data.extra, ast_mod.ClassExtra.body);
        if (body_idx.isNone()) continue;
        const body = self.ast.getNode(body_idx);
        for (self.ast.extra_data.items[body.data.list.start .. body.data.list.start + body.data.list.len]) |raw| {
            if (raw == @backingInt(owner)) return @fromBackingInt(@intCast(class_raw));
            if (scope) |method_scope| {
                const member: NodeIndex = @fromBackingInt(raw);
                const candidate = self.ast.getNode(member);
                if (candidate.tag != .method_definition or
                    self.ast.readExtra(candidate.data.extra, ast_mod.MethodExtra.flags) & ast_mod.MethodFlags.is_static != 0 or
                    !isConstructorKey(self, self.ast.readExtraNode(candidate.data.extra, ast_mod.MethodExtra.key))) continue;
                if (self.outputOwnedScope(member) == method_scope) return @fromBackingInt(@intCast(class_raw));
            }
        }
    }
    return null;
}

pub fn isClassConstructorMethod(self: anytype, owner: NodeIndex, node: Node) bool {
    return classConstructorOwner(self, owner, node) != null;
}

/// 인덱스로부터 임시 변수명 생성: _a, _b, _c, ..., _a2, _b2, ...
/// makeTempVarSpan에서 사용. hoistTempVars는 생성된 Span을 재사용한다.
pub fn tempVarName(idx: u32, buf: *[16]u8) []const u8 {
    const letter: u8 = 'a' + @as(u8, @intCast(idx % 26));
    const cycle = idx / 26;
    return if (cycle == 0)
        std.fmt.bufPrint(buf, "_{c}", .{letter}) catch "_"
    else
        std.fmt.bufPrint(buf, "_{c}{d}", .{ letter, cycle + 1 }) catch "_";
}

/// 임시 변수명 생성: _a, _b, _c, ..., _a2, _b2, ...
/// private field var 이름(`#name` → `_name`)과 충돌하면 다음 이름으로 건너뜀.
/// 같은 letter 끝자는 해시 충돌 가능하므로 #1485 수정의 일환으로 회피 로직 추가.
pub fn makeTempVarSpan(self: anytype) !Span {
    var buf: [16]u8 = undefined;
    while (true) {
        const idx = self.temp_var_counter;
        self.temp_var_counter += 1;
        // 카운터는 함수마다 되감긴다. 이전 함수의 같은 슬롯을 남기지 않는다.
        _ = self.temp_span_by_counter.remove(idx);
        _ = self.temp_symbol_ids_by_counter.remove(idx);
        _ = self.temp_producer_id_by_counter.remove(idx);
        _ = self.callback_temp_bindings_by_counter.remove(idx);
        const name = tempVarName(idx, &buf);
        if (collidesWithPrivateField(self, name)) continue;
        // Parameters are lowered after the classes, when no private name is in scope any more.
        if (self.synthetic_taken.contains(name)) continue;
        // #4220: 사용자 식별자(_a 등)와 충돌하면 skip — 충돌 시 temp 대입이
        // 사용자 const 를 덮거나(TypeError) mangler/tree-shake 가 선언·사용을
        // 잘못 결합해 silent miscompile 이었다.
        if (try collidesWithUserSymbol(self, name)) continue;
        // Nested callbacks can move their live temps into an enclosing var
        // scope after the local counter has been restored. Avoid reusing a
        // name already registered there, even if it was generated (and thus
        // absent from the original analyzer symbol slice).
        if (collidesWithCurrentVarScopeSymbol(self, name)) continue;
        // Direct eval can read generated bindings by name. Reserve names
        // found in source strings and statically computable string expressions.
        if (try nameAppearsInDynamicEvalString(self, self.current_scope, name)) continue;
        const span = try self.ast.addUniqueString(name);
        try self.temp_span_by_counter.put(self.allocator, idx, span);
        if (self.next_temp_producer_id == 0 or self.next_temp_producer_id == std.math.maxInt(u64))
            return giveUp(self, "synthetic temp producer identity space exhausted", .{});
        try self.temp_producer_id_by_counter.put(self.allocator, idx, self.next_temp_producer_id);
        self.next_temp_producer_id += 1;
        try self.generated_temp_spans.append(self.allocator, span);
        return span;
    }
}

/// Detect that an exact span belongs to at least one live allocator slot.
/// Callers may use this only to reject a missing producer handle; never to
/// select a slot or recover its ID.
pub fn hasTempAllocatorSpan(self: anytype, name_span: Span) bool {
    var iter = self.temp_span_by_counter.iterator();
    while (iter.next()) |entry| {
        const candidate = entry.value_ptr.*;
        if (candidate.start == name_span.start and candidate.end == name_span.end) return true;
    }
    return false;
}

/// Return the producer ID already attached to a generated temp reference.
/// Source references keep their normal move/reanalysis path; a synthetic
/// temp's node identity survives allocator counter restoration and reuse.
pub fn producerTempSymbolIdAtRef(self: anytype, node: NodeIndex) ?symbol_mod.SymbolId {
    if (!self.semantic_edit_enabled or node.isNone()) return null;
    const reference = self.ast.getNode(node);
    if (reference.tag != .identifier_reference and reference.tag != .assignment_target_identifier) return null;
    if (!isTempLikeName(self.ast.getText(reference.data.string_ref))) return null;
    const raw_symbol_id = self.getSymbolIdAt(node) orelse return null;
    if (raw_symbol_id < self.symbols.len) return null;
    return @fromBackingInt(raw_symbol_id);
}

/// Generator lowering has a separate exact handoff for state-machine refs:
/// it records the producer SymbolId on the node and later resolves the final
/// callback scope from the emitted AST. Preserve that path instead of asking
/// the ordinary temp allocator for a second producer handle.
fn hasTrackedGeneratorStateReference(
    self: anytype,
    node: NodeIndex,
    symbol_id: symbol_mod.SymbolId,
    flags: @import("../semantic/mod.zig").ReferenceFlags,
) bool {
    var found = false;
    for (self.generator_state_semantic_refs.items) |pending| {
        if (pending.node != node) continue;
        if (pending.symbol_id != @backingInt(symbol_id) or !std.meta.eql(pending.flags, flags))
            return lost(self, false, "generator state reference changed its exact identity or access mode", .{});
        found = true;
    }
    return found;
}

/// Record a generated temp reference only when its exact name span is still
/// owned by the active temp allocator. This lets class lowering attach a
/// prehoisted computed-key reference after moving it into its final function
/// scope without treating a same-spelled source identifier as a temp.
pub fn trackKnownHoistedTempRef(
    self: anytype,
    node: NodeIndex,
    scope: ScopeId,
    flags: @import("../semantic/mod.zig").ReferenceFlags,
) !bool {
    if (!self.semantic_edit_enabled or node.isNone()) return false;
    const ref = self.ast.getNode(node);
    if (ref.tag != .identifier_reference and ref.tag != .assignment_target_identifier) return false;
    const name_span = ref.data.string_ref;
    const has_pending_producer = try self.trackPendingTempProducerReferenceInScope(node, scope, flags);
    if (producerTempSymbolIdAtRef(self, node)) |producer_id| {
        if (hasTrackedGeneratorStateReference(self, node, producer_id, flags)) return true;
        if (try self.trackKnownSyntheticTempReferenceByIdInScope(producer_id, node, scope, flags))
            return true;
        if (self.tempProducerIdForSymbolId(producer_id)) |temp_producer_id| {
            try self.trackHoistedTempRefByProducerIdInScope(
                temp_producer_id,
                name_span,
                node,
                scope,
                flags,
            );
            return true;
        }
        if (hasTempAllocatorSpan(self, name_span))
            return giveUp(self, "generated temp reference has no allocator producer ID", .{});
    }
    if (has_pending_producer) return true;
    if (hasTempAllocatorSpan(self, name_span)) {
        // The span identifies a generated spelling but cannot distinguish
        // allocator slots after counter restoration or string interning.
        return giveUp(self, "generated temp reference has no exact allocator producer ID", .{});
    }
    return false;
}

/// Attach a generated reference to a producer handle already carried by its
/// source node or allocator binding. The name span validates the AST only.
pub fn trackKnownHoistedTempRefByProducerId(
    self: anytype,
    temp_producer_id: u64,
    node: NodeIndex,
    scope: ScopeId,
    flags: @import("../semantic/mod.zig").ReferenceFlags,
) !bool {
    if (!self.semantic_edit_enabled or node.isNone()) return false;
    const reference = self.ast.getNode(node);
    if (reference.tag != .identifier_reference and reference.tag != .assignment_target_identifier) return false;
    try self.trackHoistedTempRefByProducerIdInScope(
        temp_producer_id,
        reference.data.string_ref,
        node,
        scope,
        flags,
    );
    return true;
}

/// Copy exact producer identity when a lowering emits a fresh ref from an
/// existing producer-owned reference. A span-only match is rejected.
pub fn trackKnownHoistedTempRefFromProducerReference(
    self: anytype,
    producer_ref: NodeIndex,
    node: NodeIndex,
    scope: ScopeId,
    flags: @import("../semantic/mod.zig").ReferenceFlags,
) !bool {
    if (!self.semantic_edit_enabled or producer_ref.isNone())
        return trackKnownHoistedTempRef(self, node, scope, flags);
    if (producerTempSymbolIdAtRef(self, producer_ref)) |symbol_id| {
        if (try self.trackKnownSyntheticTempReferenceByIdInScope(symbol_id, node, scope, flags)) return true;
        if (self.tempProducerIdForSymbolId(symbol_id)) |producer_id|
            return trackKnownHoistedTempRefByProducerId(self, producer_id, node, scope, flags);
    }
    if (try self.pendingTempProducerIdForReference(producer_ref)) |producer_id|
        return trackKnownHoistedTempRefByProducerId(self, producer_id, node, scope, flags);
    return trackKnownHoistedTempRef(self, node, scope, flags);
}

/// A computed property key stores its expression below the wrapper node.
pub fn trackKnownHoistedComputedKeyRef(self: anytype, key: NodeIndex, scope: ScopeId) !void {
    if (key.isNone()) return;
    const node = self.ast.getNode(key);
    const ref = if (node.tag == .computed_property_key) node.data.unary.operand else key;
    _ = try trackKnownHoistedTempRef(self, ref, scope, .{ .read = true });
}

/// The variable of a field initializer is declared further out than the constructor it runs in,
/// and no function in between may hide it.
fn collidesWithCurrentVarScopeSymbol(self: anytype, name: []const u8) bool {
    const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
    const scope_maps = if (self.semantic_editor) |*editor| editor.scope_maps.items else self.scope_maps;
    var scope = self.current_scope;
    const last: ?@import("../semantic/scope.zig").ScopeId = if (self.semantic_edit_enabled and self.initializer_temps != null and !scope.isNone())
        @import("class_strict_context.zig").temporaryScope(self)
    else
        null;
    var hops: usize = 0;
    while (!scope.isNone() and hops < scopes.len) : (hops += 1) {
        const idx = scope.toIndex();
        if (idx >= scopes.len or idx >= scope_maps.len) return false;
        if (scopes[idx].kind.isVarScope()) {
            if (scope_maps[idx].contains(name)) return true;
            if (last == null or scope == last.?) return false;
        }
        scope = scopes[idx].parent;
    }
    return false;
}

/// Remove a temp that already has an explicit declaration from the later
/// synthetic-temp hoist. Keep the counter advanced so a later temp cannot
/// reuse its output name in the same allocation frame.
pub fn consumeTempVarSpan(self: anytype, span: Span) void {
    var key_to_remove: ?u32 = null;
    var iter = self.temp_span_by_counter.iterator();
    while (iter.next()) |entry| {
        if (entry.value_ptr.start == span.start and entry.value_ptr.end == span.end) {
            key_to_remove = entry.key_ptr.*;
            break;
        }
    }
    if (key_to_remove) |key| {
        _ = self.temp_span_by_counter.remove(key);
        _ = self.temp_producer_id_by_counter.remove(key);
    }
}

/// Consume one allocator slot by its stable producer ID. Span-only removal is
/// ambiguous when reused counters or string interning give two producers the
/// same name span.
pub fn consumeTempVarProducer(self: anytype, temp_producer_id: u64, expected_span: Span) void {
    if (temp_producer_id == 0) return lost(self, {}, "cannot consume an invalid temp producer ID", .{});
    var counter_index: ?u32 = null;
    var iter = self.temp_producer_id_by_counter.iterator();
    while (iter.next()) |entry| {
        if (entry.value_ptr.* != temp_producer_id) continue;
        if (counter_index != null) return lost(self, {}, "temp producer ID belongs to multiple allocator slots", .{});
        counter_index = entry.key_ptr.*;
    }
    const counter = counter_index orelse return;
    const span = self.temp_span_by_counter.get(counter) orelse
        return lost(self, {}, "temp producer ID has no allocator span", .{});
    if (span.start != expected_span.start or span.end != expected_span.end)
        return lost(self, {}, "temp producer ID disagrees with its allocator span", .{});
    _ = self.temp_span_by_counter.remove(counter);
    _ = self.temp_symbol_ids_by_counter.remove(counter);
    _ = self.temp_producer_id_by_counter.remove(counter);
    _ = self.callback_temp_bindings_by_counter.remove(counter);
}

/// 사용자 선언 심볼 중 temp 패턴(`_`+letter[+digits]) 이름만 lazy 수집해 조회 (#4220).
/// 선언 없이 참조한 전역 이름도 임시 binding이 가리지 않도록 검사한다.
pub fn collidesWithUserSymbol(self: anytype, name: []const u8) !bool {
    if (self.temp_collision_set == null) {
        var set: std.StringHashMapUnmanaged(void) = .empty;
        errdefer set.deinit(self.allocator);
        for (self.symbols) |sym| {
            // Source names are IdentifierName syntax; synthetic names already
            // carry StringValues and must not be decoded a second time.
            const raw_name = self.ast.getText(sym.name);
            const sym_name = if ((sym.name.start & @import("../parser/ast.zig").Ast.STRING_TABLE_BIT) == 0 and
                std.mem.indexOfScalar(u8, raw_name, '\\') != null)
            blk: {
                if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
                const buffer = try self.name_arena.?.allocator().alloc(u8, raw_name.len);
                break :blk Scanner.decodeIdentifierEscapesInto(raw_name, buffer) orelse raw_name;
            } else raw_name;
            if (isTempLikeName(sym_name)) try set.put(self.allocator, sym_name, {});
        }
        self.temp_collision_set = set;
    }
    if (self.temp_collision_set.?.contains(name)) return true;
    if (self.unresolved_references) |unresolved| return unresolved.contains(name);
    // semantic 정보가 없는 경로에서는 전역 참조를 판별할 수 없으므로 소스에서
    // 식별자 경계를 확인한다. 속성/주석의 오탐은 이름을 하나 더 건너뛰게 할 뿐이다.
    return try nameAppearsInSource(self, name);
}

/// Late standalone output names are safe only when the exact output scope is
/// available and no enclosing scope exposes local spellings through eval/with.
pub fn canUseLateStandaloneOutputName(self: anytype, scope_id: ScopeId) bool {
    if (!self.semantic_edit_enabled or !self.options.defer_runtime_helper_name_resolution or
        self.options.emit_runtime_helper_imports or scope_id.isNone()) return false;
    return lateOutputNameScopeChainIsSafe(self, scope_id);
}

/// Bundled output names can be deferred to the linker when the generated local
/// has a stable semantic owner and no enclosing eval/with scope observes its
/// spelling. The exact binding and its output hint must then cross semantic
/// reanalysis together through a producer-owned NodeIndex.
pub fn canUseLateGraphOutputName(self: anytype, scope_id: ScopeId) bool {
    if (!self.semantic_edit_enabled or !self.options.emit_runtime_helper_imports or scope_id.isNone()) return false;
    return lateOutputNameScopeChainIsSafe(self, scope_id);
}

fn lateOutputNameScopeChainIsSafe(self: anytype, scope_id: ScopeId) bool {
    const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
    var scope = scope_id;
    var hops: usize = 0;
    while (!scope.isNone() and hops < scopes.len) : (hops += 1) {
        const raw = scope.toIndex();
        if (raw >= scopes.len or scopes[raw].blocksMangling()) return false;
        scope = scopes[raw].parent;
    }
    return scope.isNone();
}

/// Direct eval can observe generated bindings by local name. Reserve names
/// written inside strings or statically computable string expressions that
/// eval can parse as identifiers. This is intentionally conservative: a
/// matching token in an unrelated literal can only skip one candidate.
pub fn nameAppearsInDynamicEvalString(self: anytype, scope_id: ScopeId, name: []const u8) !bool {
    if (scope_id.isNone()) return false;
    const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
    var scope = scope_id;
    var hops: usize = 0;
    var has_direct_eval = false;
    while (!scope.isNone() and hops < scopes.len) : (hops += 1) {
        const raw = scope.toIndex();
        if (raw >= scopes.len) return true;
        if (scopes[raw].subtree_has_direct_eval) {
            has_direct_eval = true;
            break;
        }
        scope = scopes[raw].parent;
    }
    if (!has_direct_eval) return false;

    return try nameAppearsInAnySourceString(self, name);
}

fn nameAppearsInAnySourceString(self: anytype, name: []const u8) !bool {
    for (self.ast.nodes.items, 0..) |node, raw| {
        if (node.tag == .string_literal) {
            const literal = self.ast.getText(node.span);
            const decoded = string_escape.decodeJsStringLiteral(self.allocator, literal) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer self.allocator.free(decoded);
            if (try jsSourceContainsIdentifier(self.allocator, decoded, name)) return true;
        }

        switch (node.tag) {
            .template_literal, .binary_expression, .parenthesized_expression => {
                const idx: NodeIndex = @fromBackingInt(@intCast(raw));
                const static_source = try staticStringExpressionValue(self, idx, 0) orelse continue;
                defer self.allocator.free(static_source);
                if (try jsSourceContainsIdentifier(self.allocator, static_source, name)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn isDirectEvalCallee(ast: *const ast_mod.Ast, source: NodeIndex) bool {
    var idx = source;
    while (!idx.isNone() and @backingInt(idx) < ast.nodes.items.len) {
        const node = ast.getNode(idx);
        if (node.tag == .parenthesized_expression or ast_mod.Node.Tag.isTransparentTypeWrapper(node.tag)) {
            idx = node.data.unary.operand;
            continue;
        }
        if (node.tag != .identifier_reference) return false;
        const raw_name = ast.identifierNameText(node);
        if (std.mem.eql(u8, raw_name, "eval")) return true;
        if (std.mem.indexOfScalar(u8, raw_name, '\\') == null) return false;
        var decode_buffer: [64]u8 = undefined;
        const decoded = Scanner.decodeIdentifierEscapesInto(raw_name, &decode_buffer) orelse return false;
        return std.mem.eql(u8, decoded, "eval");
    }
    return false;
}

fn astContainsDirectEvalCall(self: anytype) bool {
    const extras = self.ast.extra_data.items;
    for (self.ast.nodes.items) |node| {
        if (node.tag != .call_expression) continue;
        const extra = node.data.extra;
        if (extra > extras.len or extras.len - extra < 4) return true;
        if ((extras[extra + 3] & ast_mod.CallFlags.optional_chain) != 0) continue;
        if (isDirectEvalCallee(self.ast, self.ast.readExtraNode(extra, 0))) return true;
    }
    return false;
}

/// A program-level generated binding is visible to direct eval in any source
/// descendant scope. Check each source scope that contains direct eval instead
/// of asking only the program scope, whose dynamic-scope flags may be lost by
/// later semantic-editor reanalysis.
pub fn nameAppearsInAnyDynamicEvalString(self: anytype, name: []const u8) !bool {
    const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
    var has_dynamic_eval_scope = false;
    for (scopes, 0..) |scope, raw| {
        if (!scope.subtree_has_direct_eval) continue;
        has_dynamic_eval_scope = true;
        const eval_scope: ScopeId = @fromBackingInt(@intCast(raw));
        if (try nameAppearsInDynamicEvalString(self, eval_scope, name)) return true;
    }
    // Some standalone transforms intentionally run without semantic scopes.
    // Keep their generated bindings safe by detecting direct eval from the AST
    // and applying the same conservative static-string scan.
    if (!has_dynamic_eval_scope and astContainsDirectEvalCall(self))
        return try nameAppearsInAnySourceString(self, name);
    return false;
}

/// Evaluate the string-producing subset without running user code: string
/// literals, string-only `+`, and templates with statically known strings.
/// Reserve statically visible eval tokens for a program-level generated
/// binding. This is output-name collision checking, never SymbolId recovery.
/// Keys use self.allocator; the caller owns the map backing allocator.
pub fn collectDynamicEvalReservedNames(self: anytype, names: *std.StringHashMapUnmanaged(void), map_allocator: std.mem.Allocator) !void {
    const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
    var has_eval = astContainsDirectEvalCall(self);
    for (scopes) |scope| if (scope.subtree_has_direct_eval) {
        has_eval = true;
        break;
    };
    if (!has_eval) return;
    for (self.ast.nodes.items, 0..) |node, raw| {
        switch (node.tag) {
            .string_literal, .template_literal, .binary_expression, .parenthesized_expression => {},
            else => continue,
        }
        try collectStaticCodeNames(self, @fromBackingInt(@as(u32, @intCast(raw))), names, map_allocator);
    }
}

/// The names that direct `eval` calls mention in code known at build time.
pub fn collectEvalCodeNames(self: anytype, names: *std.StringHashMapUnmanaged(void), map_allocator: std.mem.Allocator) !void {
    for (self.ast.nodes.items) |node| {
        if (!@import("static_class_capture.zig").isDirectEvalCall(self, node) or self.ast.readExtra(node.data.extra, 2) == 0) continue;
        try collectStaticCodeNames(self, self.ast.readExtraNode(self.ast.readExtra(node.data.extra, 1), 0), names, map_allocator);
    }
}

fn collectStaticCodeNames(self: anytype, expression: NodeIndex, names: *std.StringHashMapUnmanaged(void), map_allocator: std.mem.Allocator) !void {
    const source = try staticStringExpressionValue(self, expression, 0) orelse return;
    defer self.allocator.free(source);
    var scanner = try Scanner.init(self.allocator, source);
    defer scanner.deinit();
    while (true) {
        try scanner.next();
        const token = scanner.token;
        if (token.kind == .eof) break;
        if (token.kind != .identifier or token.span.end > source.len or token.span.start > token.span.end) continue;
        const raw_name = source[token.span.start..token.span.end];
        var decoded: [1024]u8 = undefined;
        const name = Scanner.decodeIdentifierEscapesInto(raw_name, &decoded) orelse raw_name;
        if (!names.contains(name)) try names.put(map_allocator, try self.allocator.dupe(u8, name), {});
    }
}

pub fn staticStringExpressionValue(self: anytype, idx: NodeIndex, depth: u8) !?[]u8 {
    if (idx.isNone() or depth >= 32) return null;
    const node = self.ast.getNode(idx);
    switch (node.tag) {
        .string_literal => return string_escape.decodeJsStringLiteral(self.allocator, self.ast.getText(node.span)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        },
        .parenthesized_expression => return staticStringExpressionValue(self, node.data.unary.operand, depth + 1),
        .template_literal => {
            if (node.data.list.len == 0) return string_escape.decodeJsStringLiteral(self.allocator, self.ast.getText(node.span)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };

            const list = node.data.list;
            const extras = self.ast.extra_data.items;
            if (list.start > extras.len or list.len > extras.len - list.start or list.len % 2 == 0) return null;
            var output: std.ArrayList(u8) = .empty;
            defer output.deinit(self.allocator);
            for (0..list.len) |part_idx| {
                const part_node_idx: NodeIndex = @fromBackingInt(@intCast(extras[list.start + part_idx]));
                const part_node = self.ast.getNode(part_node_idx);
                const part = if (part_idx % 2 == 0)
                    try decodeTemplateElementText(self, part_node, part_idx == 0, part_idx + 1 == list.len)
                else
                    try staticStringExpressionValue(self, part_node_idx, depth + 1);
                const text = part orelse return null;
                defer self.allocator.free(text);
                try output.appendSlice(self.allocator, text);
            }
            return try output.toOwnedSlice(self.allocator);
        },
        .binary_expression => {
            if (node.data.binary.flags != @as(u16, @backingInt(token_mod.Kind.plus))) return null;
            const left = try staticStringExpressionValue(self, node.data.binary.left, depth + 1) orelse return null;
            defer self.allocator.free(left);
            const right = try staticStringExpressionValue(self, node.data.binary.right, depth + 1) orelse return null;
            defer self.allocator.free(right);
            const output = try self.allocator.alloc(u8, left.len + right.len);
            @memcpy(output[0..left.len], left);
            @memcpy(output[left.len..], right);
            return output;
        },
        else => return null,
    }
}

fn decodeTemplateElementText(self: anytype, node: Node, is_first: bool, is_last: bool) !?[]u8 {
    if (node.tag != .template_element) return null;
    const span = node.span;
    if (span.start > span.end or span.end > self.ast.source.len) return null;
    const token = self.ast.source[span.start..span.end];
    const prefix_len: usize = 1;
    const suffix_len: usize = if (is_last) 1 else 2;
    const expected_prefix: u8 = if (is_first) '`' else '}';
    if (token.len < prefix_len + suffix_len or token[0] != expected_prefix) return null;
    if (is_last) {
        if (token[token.len - 1] != '`') return null;
    } else if (!std.mem.endsWith(u8, token, "${")) return null;

    const raw_text = token[prefix_len .. token.len - suffix_len];
    const quoted = try self.allocator.alloc(u8, raw_text.len + 2);
    defer self.allocator.free(quoted);
    quoted[0] = '`';
    @memcpy(quoted[1 .. raw_text.len + 1], raw_text);
    quoted[quoted.len - 1] = '`';
    return string_escape.decodeJsStringLiteral(self.allocator, quoted) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

fn jsSourceContainsIdentifier(allocator: std.mem.Allocator, source: []const u8, name: []const u8) !bool {
    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    while (true) {
        try scanner.next();
        const token = scanner.token;
        if (token.kind == .eof) return false;
        if (token.kind != .identifier or token.span.end > source.len or token.span.start > token.span.end) continue;
        if (cooked_name.eql(source[token.span.start..token.span.end], name)) return true;
    }
}

/// 소스의 식별자 StringValue가 `name`과 같은지 검사한다.
/// `\uXXXX`와 `\u{...}` escape를 포함한 이름도 같은 binding으로 취급해야
/// 합성 binding이 escaped source binding과 충돌하지 않는다.
pub fn nameAppearsInSource(self: anytype, name: []const u8) !bool {
    const source = self.ast.source;
    if (rawNameAppearsInSource(source, name)) return true;
    // The common path remains a byte scan. Lex when either side may contain an
    // escaped identifier spelling: the source can be canonical while the
    // candidate is escaped, or vice versa.
    if (std.mem.indexOf(u8, source, "\\u") == null and std.mem.indexOf(u8, name, "\\u") == null) return false;
    return try jsSourceContainsIdentifier(self.allocator, source, name);
}

test "nameAppearsInSource compares escaped identifier names in either spelling" {
    const TestHost = struct {
        allocator: std.mem.Allocator,
        ast: struct { source: []const u8 },
    };
    var host = TestHost{
        .allocator = std.testing.allocator,
        .ast = .{ .source = "const read2 = 1;" },
    };

    try std.testing.expect(try nameAppearsInSource(&host, "r\\u0065ad2"));
    try std.testing.expect(!try nameAppearsInSource(&host, "r\\u0065ad3"));

    host.ast.source = "const r\\u0065ad2 = 1;";
    try std.testing.expect(try nameAppearsInSource(&host, "read2"));
    try std.testing.expect(!try nameAppearsInSource(&host, "read3"));
}

test "names in use stay known after the string table moves" {
    const Ast = ast_mod.Ast;
    const Host = struct {
        allocator: std.mem.Allocator,
        ast: *Ast,
        symbols: []const symbol_mod.Symbol,
        unresolved_references: ?*const std.StringHashMapUnmanaged(void),
        name_arena: ?std.heap.ArenaAllocator = null,
        user_symbol_names: ?std.StringHashMapUnmanaged(void) = null,
    };
    const a = std.testing.allocator;
    var ast = Ast.init(a, "let value;");
    defer ast.deinit();
    const generated = try ast.addString("_default");
    const symbols = [_]symbol_mod.Symbol{.{ .name = generated, .scope_id = @fromBackingInt(0), .kind = .variable_const, .declaration_span = generated }};
    const unresolved: std.StringHashMapUnmanaged(void) = .empty;
    var host: Host = .{ .allocator = a, .ast = &ast, .symbols = &symbols, .unresolved_references = &unresolved };
    defer if (host.name_arena) |*arena| arena.deinit();
    defer if (host.user_symbol_names) |*names| names.deinit(a);

    try std.testing.expect(!try syntheticNameInUse(&host, "_other"));
    const before = ast.string_table.items.ptr;
    var filler: [32]u8 = undefined;
    for (0..4096) |i| _ = try ast.addString(try std.fmt.bufPrint(&filler, "filler_{d}", .{i}));
    try std.testing.expect(ast.string_table.items.ptr != before);
    try std.testing.expect(try syntheticNameInUse(&host, "_default"));
}

fn rawNameAppearsInSource(source: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, source, from, name)) |at| {
        from = at + 1;
        if (at > 0 and isIdentChar(source[at - 1])) continue;
        const end = at + name.len;
        if (end < source.len and isIdentChar(source[end])) continue;
        return true;
    }
    return false;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
}

fn isTempLikeName(name: []const u8) bool {
    if (name.len < 2) return false;
    if (name[0] != '_') return false;
    if (name[1] < 'a' or name[1] > 'z') return false;
    for (name[2..]) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

pub fn collidesWithPrivateField(self: anytype, name: []const u8) bool {
    var outward: usize = 0;
    while (self.privateScope(outward)) |scope| : (outward += 1) {
        for (scope.fields) |pf| {
            if (std.mem.eql(u8, pf.var_name, name)) return true;
        }
        for (scope.methods) |pm| {
            if (std.mem.eql(u8, pm.weakset_name, name)) return true;
            if (std.mem.eql(u8, pm.func_name, name)) return true;
        }
    }
    return false;
}

/// 임시 변수 identifier_reference 노드 생성.
/// node_span(원본 위치, sourcemap 용)과 span(string_table 이름)이 다를 수 있다 —
/// semantic 의 이름 해석은 ast.identifierNameText 가 string_ref 를 정본으로 읽는다 (#4218).
pub fn makeTempVarRef(self: anytype, span: Span, node_span: Span) !NodeIndex {
    return markSynthetic(self, try self.ast.addNode(.{
        .tag = .identifier_reference,
        .span = node_span,
        .data = .{ .string_ref = span },
    }));
}

/// Reuse an assignment-target identifier node as a value reference after a
/// lowering turns the target into a read. This changes an existing AST node;
/// it does not create a name or choose a symbol.
pub fn retagAssignmentTargetAsReference(self: anytype, idx: NodeIndex) void {
    if (idx.isNone()) return;
    const node = &self.ast.nodes.items[@backingInt(idx)];
    if (node.tag == .assignment_target_identifier) node.tag = .identifier_reference;
}

/// left 노드가 단순 식별자(부작용 없음)인지 판단.
pub fn isSimpleIdentifier(self: anytype, left_idx: NodeIndex) bool {
    const left_node = self.ast.getNode(left_idx);
    return left_node.tag == .identifier_reference;
}

/// transparent wrapper(괄호, TS as/satisfies/type_assertion/non_null/instantiation, Flow as/cast)
/// 를 재귀적으로 통과해서 안쪽 실제 노드 인덱스를 반환. 이 wrapper 들은 모두 의미상 noop 이라
/// `(super as any)` 처럼 super tag check 가 wrapper 에 막혀 raw super 가 emit 되는 패턴을 막기
/// 위함 (#2030, #2034). 모든 wrapper 는 `data.unary.operand` 로 안쪽 노드를 가짐.
/// idx 가 wrapper 가 아니면 그대로 반환. NodeIndex.none 도 그대로 반환.
pub fn unwrapTransparentWrappers(self: anytype, idx: NodeIndex) NodeIndex {
    return unwrapTransparentWrappersAst(self.ast, idx);
}

/// `*const Ast` 로 직접 받는 변형 — `self` 컨테이너 없이 호출 가능 (codegen plugin 등 #2420).
pub fn unwrapTransparentWrappersAst(ast: *const @import("../parser/ast.zig").Ast, idx: NodeIndex) NodeIndex {
    var cur = idx;
    while (true) {
        if (cur.isNone()) return cur;
        const node = ast.getNode(cur);
        // 단일 source: ast.Node.Tag.isTransparentWrapper (paren + type wrapper, #3129).
        if (@import("../parser/ast.zig").Node.Tag.isTransparentWrapper(node.tag)) {
            cur = node.data.unary.operand;
        } else return cur;
    }
}

/// member/call spine 을 따라가며 optional chain(`?.`)이 하나라도 있으면 true.
/// transparent **타입** 래퍼(as/satisfies/non-null/type-assertion/flow/instantiation)는 통과하지만
/// 괄호(parenthesized_expression)는 통과하지 않고 거기서 멈춘다 — 괄호는 이미 체인을 끊으므로
/// 그 안쪽 optional 은 바깥 괄호의 보존 여부와 무관하기 때문.
///
/// 용도: `(a?.b as T).c` / flow `(a?.b: T).c` 처럼 codegen 이 타입 래퍼를 벗기며 (래퍼가 감싼)
/// 괄호를 떼려 할 때, 그 괄호가 optional chain 을 *끊는* 의미를 갖는지 판정한다. true 면 괄호를
/// 유지해야 한다(안 그러면 `(a?.b).c`(nullish 면 `.c` 에서 throw)가 `a?.b.c`(short-circuit)로
/// 의미가 바뀌고, tagged template 은 `a?.b`x`` 라는 invalid 출력이 된다).
///
/// es2020.findOptionalChainBase 와 달리 mid-spine 타입 래퍼(`a?.b!.c` 의 `!`)를 통과한다 —
/// 그쪽은 lowering 용이라 타입 래퍼에서 멈춰 여기엔 부적합.
pub fn spineHasOptionalChainThroughTypeWrappers(ast: *const @import("../parser/ast.zig").Ast, idx: NodeIndex) bool {
    // 단일 구현 `ast.spineHasOptionalChain` 에 위임(codegen objectContinuesOptionalChain 과 공용).
    return ast_mod.spineHasOptionalChain(ast, idx);
}

/// transparent 타입 래퍼(TS as/satisfies/non-null/`<T>`, Flow as/colon-cast)를 벗기며 그 래퍼가
/// (흡수했거나 감싼) 괄호를 떼려 할 때, operand 가 단독으로 나와도 안전한지 판정한다.
/// codegen 은 paren-node 기반(명시적 괄호 노드만 출력, 연산자 우선순위로 재유도 안 함)이라
/// load-bearing 괄호를 떼면 의미가 바뀐다. 안전한 primary/postfix 면 false(괄호 제거 = babel 동형
/// 최소 출력), 아니면 true(보존). 괄호는 idempotent(우선순위만 높임)라 과보존은 항상 안전 →
/// "안전한 것만 화이트리스트, 모르는 건 보존" 방향. 선행 타입 래퍼는 통과해 실 operand 로 판정한다.
/// Flow colon-cast(괄호 흡수)·TS `<T>(expr)`(괄호 unwrap)·node_dispatch 의 `(X as T)` paren 핸들러 공용.
pub fn castOperandNeedsParen(ast: *const @import("../parser/ast.zig").Ast, operand: NodeIndex) bool {
    if (operand.isNone()) return false;
    // 선행 타입 래퍼 통과(`(a as U as T)` 의 a, `(X as T)` 의 X 까지) — whitelist 는 실 operand 기준.
    var op = operand;
    var guard: u32 = 0;
    while (guard < 100_000) : (guard += 1) {
        if (op.isNone()) return false;
        if (!ast_mod.Node.Tag.isTransparentTypeWrapper(ast.getNode(op).tag)) break;
        op = ast.getNode(op).data.unary.operand;
    }
    // optional chain 은 괄호가 체인을 *끊는* 의미 → 보존 (member/call optional, mid-spine `!` 포함).
    if (spineHasOptionalChainThroughTypeWrappers(ast, op)) return true;
    return switch (ast.getNode(op).tag) {
        // 단독으로 안전한 primary/postfix — 괄호 불필요(`(obj: T)`→`obj`, `(a.b: T).c`→`a.b.c`).
        // member/call 은 위 optional 체크가 false 였으니 non-optional → postfix 로 안전.
        // bigint 은 `n` 접미사가 리터럴을 끝내 `42n.x` 가 유효(numeric 과 달리 안전).
        .identifier_reference,
        .this_expression,
        .super_expression,
        .boolean_literal,
        .null_literal,
        .string_literal,
        .regexp_literal,
        .bigint_literal,
        .template_literal,
        .array_expression,
        .tagged_template_expression,
        .parenthesized_expression,
        .static_member_expression,
        .computed_member_expression,
        .private_field_expression,
        .call_expression,
        => false,
        // numeric_literal 제외: 정수 뒤 멤버(`(42: T).x` → `42.x`)가 float 로 오파싱돼 invalid
        // (codegen 이 number-then-dot 공백을 안 넣으므로 여기서 괄호 보존). 그 외(binary/logical/
        // conditional/assignment/sequence/arrow/function/class/object/unary/yield/await/new/update/
        // spread …)는 precedence·statement-start(`({x:1} as T).c`) 상 괄호가 필요할 수 있어 보존.
        else => true,
    };
}

/// `computed_property_key(ref)` 노드 생성. `ref` 는 임시 변수에 캡쳐된 key 를 읽는 참조다
/// (#1511, static field key memoization).
pub fn makeComputedKeyRef(self: anytype, ref: NodeIndex, span: Span) !NodeIndex {
    return self.ast.addNode(.{
        .tag = .computed_property_key,
        .span = span,
        .data = .{ .unary = .{ .operand = ref, .flags = 0 } },
    });
}

/// Legacy decorator calls execute after class evaluation. When the emitted
/// computed key already writes a generated temp, give the decorator call its
/// own read of that temp instead of reusing the key expression or AST node.
/// This preserves single evaluation and keeps each output reference attached
/// to its actual AST use.
pub fn makeLegacyDecoratorComputedKeyRef(self: anytype, key: NodeIndex) !?NodeIndex {
    if (key.isNone()) return null;
    const key_node = self.ast.getNode(key);
    if (key_node.tag != .computed_property_key) return null;

    const expression_idx = key_node.data.unary.operand;
    if (expression_idx.isNone()) return null;
    const expression = self.ast.getNode(expression_idx);
    const candidate_idx = if (expression.tag == .assignment_expression)
        expression.data.binary.left
    else
        expression_idx;
    if (candidate_idx.isNone()) return null;
    const candidate = self.ast.getNode(candidate_idx);
    if (candidate.tag != .identifier_reference and candidate.tag != .assignment_target_identifier) return null;

    const producer_id = producerTempSymbolIdAtRef(self, candidate_idx);
    const pending_producer_id = try self.pendingTempProducerIdForReference(candidate_idx);
    const is_known_temp = producer_id != null or pending_producer_id != null or
        hasTempAllocatorSpan(self, candidate.data.string_ref);
    if (!is_known_temp) return null;

    const read_ref = try makeTempVarRef(self, candidate.data.string_ref, candidate.span);
    if (self.semantic_edit_enabled) {
        if (self.current_scope.isNone())
            return giveUp(self, "legacy decorator computed key has no output reference scope", .{});
        const tracked = try trackKnownHoistedTempRefFromProducerReference(
            self,
            candidate_idx,
            read_ref,
            self.current_scope,
            .{ .read = true },
        );
        if (!tracked) return giveUp(self, "legacy decorator computed key lost its exact temp identity", .{});
    }
    return try self.ast.addNode(.{
        .tag = .computed_property_key,
        .span = key_node.span,
        .data = .{ .unary = .{ .operand = read_ref, .flags = key_node.data.unary.flags } },
    });
}

/// computed key 식을 `var _N = <expr>;` 으로 캡쳐하고, 그 자리에는 `[_N]` 참조를 둘 수 있게 한다.
/// 반환값: 변수 선언 statement + key 위치에 끼워넣을 computed_property_key.
/// 호출자는 `decl` 을 적절한 hoist 위치(class IIFE 위/accessor_key_memos)에 추가하고,
/// `computed_key` 를 method_definition / property_definition 의 key 로 사용한다.
pub const ComputedKeyMemo = struct {
    decl: NodeIndex,
    computed_key: NodeIndex,
    temp_span: Span,
    temp_producer_id: ?u64 = null,
    binding: NodeIndex,
    computed_ref: NodeIndex,
    value_ref: NodeIndex,
};
/// `field_key` 면 값을 `makeToPropertyKey` 로 감싼다 — 필드 정의는 생성자/클래스 뒤로 옮겨진다.
pub fn memoizeComputedKey(self: anytype, key_expr: NodeIndex, span: Span, field_key: bool) !ComputedKeyMemo {
    const temp_span = try makeTempVarSpan(self);
    const counter_index = self.temp_var_counter - 1;
    const temp_producer_id = self.temp_producer_id_by_counter.get(counter_index) orelse
        return giveUp(self, "computed-key memo has no allocator producer ID", .{});
    const temp_binding = try makeSyntheticBinding(self, temp_span);
    const visited = try self.visitNode(key_expr);
    const temp_init = if (field_key) try makeToPropertyKey(self, visited, span) else visited;
    const temp_decl = try makeDeclarator(self, temp_binding, temp_init, span);
    const computed_ref = try makeSyntheticRefFromSpan(self, temp_span);
    const computed_key = try makeComputedKeyRef(self, computed_ref, span);
    if (self.semantic_edit_enabled)
        try self.trackDeferredTempProducerReference(
            temp_producer_id,
            temp_span,
            computed_ref,
            self.current_scope,
            .{ .read = true },
        );
    consumeTempVarProducer(self, temp_producer_id, temp_span);
    return .{
        .decl = try makeVarDeclaration(self, &.{temp_decl}, .@"var", span),
        .computed_key = computed_key,
        .temp_span = temp_span,
        .temp_producer_id = temp_producer_id,
        .binding = temp_binding,
        .computed_ref = computed_ref,
        .value_ref = temp_init,
    };
}

/// 낮춘 class field 의 computed key 를 temp 에 담기 전에 `__toPropertyKey(key)` 로 한 번
/// 변환한다 (#5553). 필드는 생성자(`__publicField(this, _a, …)`)나 클래스 뒤 대입으로 옮겨져,
/// 원래 값을 담아 두면 인스턴스마다 다시 변환된다 — 스펙은 정의 때 각 key 를 평가한 직후
/// 한 번 변환한다. 문자열·숫자 리터럴은 변환해도 같으므로 그대로 둔다. assign 의미론
/// (`useDefineForClassFields: false`)은 `this[_a] = …` 대입이 인스턴스마다 key 를 변환하는
/// TypeScript 동작이라 tsc 처럼 원래 값을 담는다.
pub fn makeToPropertyKey(self: anytype, key: NodeIndex, span: Span) !NodeIndex {
    if (!self.options.use_define_for_class_fields) return key;
    return makePropertyKeyValue(self, key, span);
}

pub fn makePropertyKeyValue(self: anytype, key: NodeIndex, span: Span) !NodeIndex {
    if (isPlainPrimitive(self, key)) return key;
    self.runtime_helpers.to_property_key = true;
    const callee = try makeRuntimeHelperRef(self, "__toPropertyKey");
    const call = try makeCallExpr(self, callee, &.{key}, span);
    self.ast.extra_data.items[self.ast.getNode(call).data.extra + 3] = ast_mod.CallFlags.converts_key;
    return call;
}

/// Whether the value is a string, number, bigint, boolean, null or undefined, whatever runs.
pub fn isPlainPrimitive(self: anytype, index: NodeIndex) bool {
    if (index.isNone()) return false;
    const node = self.ast.getNode(index);
    return switch (node.tag) {
        .string_literal, .numeric_literal, .bigint_literal, .boolean_literal, .null_literal, .template_literal, .update_expression => true,
        .unary_expression => true,
        .binary_expression => true,
        .parenthesized_expression => isPlainPrimitive(self, node.data.unary.operand),
        .logical_expression => isPlainPrimitive(self, node.data.binary.left) and isPlainPrimitive(self, node.data.binary.right),
        .conditional_expression => isPlainPrimitive(self, node.data.ternary.b) and isPlainPrimitive(self, node.data.ternary.c),
        .identifier_reference => if (fixedSymbol(self, index)) |symbol| symbol.const_kind != .none else false,
        .static_member_expression => wellKnownSymbol(self, index) != null,
        else => false,
    };
}

/// `Symbol.iterator` and the others that every engine with symbols has. Returns "iterator".
pub fn wellKnownSymbol(self: anytype, index: NodeIndex) ?[]const u8 {
    const node = self.ast.getNode(index);
    if (node.tag != .static_member_expression or self.readU32(node.data.extra, 2) != 0) return null;
    const object = self.readNodeIdx(node.data.extra, 0);
    const property = self.readNodeIdx(node.data.extra, 1);
    if (object.isNone() or property.isNone() or !isSimpleIdentifier(self, object) or self.getSymbolIdAt(object) != null or
        !std.mem.eql(u8, self.ast.getText(self.ast.getNode(object).span), "Symbol")) return null;
    const name = self.ast.getText(self.ast.getNode(property).span);
    for ([_][]const u8{
        "asyncIterator", "hasInstance", "isConcatSpreadable", "iterator", "match",       "matchAll",
        "replace",       "search",      "species",            "split",    "toPrimitive", "toStringTag",
        "unscopables",
    }) |known| if (std.mem.eql(u8, name, known)) return known;
    return null;
}

/// Whether reading the value has no effect and always gives the same.
pub fn isFixed(self: anytype, index: NodeIndex) bool {
    return switch (self.ast.getNode(index).tag) {
        .string_literal, .numeric_literal, .bigint_literal, .boolean_literal, .null_literal, .this_expression => true,
        .identifier_reference => fixedSymbol(self, index) != null,
        else => false,
    };
}

/// The symbol of a name of this file that nothing assigns again.
fn fixedSymbol(self: anytype, index: NodeIndex) ?@import("../semantic/symbol.zig").Symbol {
    const id = self.getSymbolIdAt(index) orelse return null;
    if (id >= self.symbols.len) return null;
    const symbol = self.symbols[id];
    if (symbol.write_count != 0 or symbol.decl_flags.is_import) return null;
    return symbol;
}

/// Whether creating the value runs nothing and depends on nothing that other code can change.
pub fn isInert(self: anytype, index: NodeIndex) bool {
    return switch (self.ast.getNode(index).tag) {
        .function_expression, .arrow_function_expression => true,
        else => isFixed(self, index),
    };
}

/// 기존 method_definition 의 key 만 새 노드로 교체한 사본을 반환.
/// 나머지 extra slot (params/body/flags/deco_start/deco_len) 은 그대로 복사.
/// computed key memoization 결과를 method/accessor 에 끼워넣을 때 호출자 양쪽에서 공유.
pub fn replaceMethodDefinitionKey(self: anytype, method_idx: NodeIndex, new_key: NodeIndex) !NodeIndex {
    const method = self.ast.getNode(method_idx);
    const me = method.data.extra;
    const new_extra = try self.ast.addExtras(&.{
        @backingInt(new_key),
        self.ast.extra_data.items[me + ast_mod.MethodExtra.params],
        self.ast.extra_data.items[me + ast_mod.MethodExtra.body],
        self.ast.extra_data.items[me + ast_mod.MethodExtra.flags],
        self.ast.extra_data.items[me + ast_mod.MethodExtra.deco_start],
        self.ast.extra_data.items[me + ast_mod.MethodExtra.deco_len],
    });
    const copy = try self.ast.addNode(.{
        .tag = .method_definition,
        .span = method.span,
        .data = .{ .extra = new_extra },
    });
    try self.remapCopiedScopeOwner(method_idx, copy);
    return copy;
}

/// `typeof arguments === "undefined" ? void 0 : arguments`. A CommonJS file has
/// `arguments` at its top level, a module or a browser script does not.
pub fn makeProgramArguments(self: anytype) !NodeIndex {
    const typeof_extra = try self.ast.addExtras(&.{
        @backingInt(try makeGlobalRef(self, "arguments")),
        @backingInt(token_mod.Kind.kw_typeof),
    });
    const type_name = try self.ast.addNode(.{ .tag = .unary_expression, .span = Span.EMPTY, .data = .{ .extra = typeof_extra } });
    const undefined_text = try self.ast.addString("\"undefined\"");
    const undefined_name = try self.ast.addNode(.{ .tag = .string_literal, .span = undefined_text, .data = .{ .string_ref = undefined_text } });
    const absent = try self.ast.addNode(.{
        .tag = .binary_expression,
        .span = Span.EMPTY,
        .data = .{ .binary = .{ .left = type_name, .right = undefined_name, .flags = @backingInt(token_mod.Kind.eq3) } },
    });
    return self.ast.addNode(.{
        .tag = .conditional_expression,
        .span = Span.EMPTY,
        .data = .{ .ternary = .{ .a = absent, .b = try makeVoidZero(self, Span.EMPTY), .c = try makeGlobalRef(self, "arguments") } },
    });
}

/// `void 0` 노드를 새 AST에 생성.
pub fn makeVoidZero(self: anytype, span: Span) !NodeIndex {
    const zero_span = try self.ast.addString("0");
    const zero_node = try self.ast.addNode(.{
        .tag = .numeric_literal,
        .span = zero_span,
        .data = .{ .none = 0 },
    });
    const void_extra = try self.ast.addExtras(&.{
        @backingInt(zero_node),
        @backingInt(token_mod.Kind.kw_void),
    });
    return self.ast.addNode(.{
        .tag = .unary_expression,
        .span = span,
        .data = .{ .extra = void_extra },
    });
}

// (makeParenExpr 제거 #4042 PR8: emitParen 투명화 + IIFE auto-wrap 후 합성 paren 은
//  precedence 가 동일 재유도 — TSC byte-identical 로 확인. 합성 노드 자체가 불필요해짐.)

// ── 식별자 생성 (#4760 3단계) ──────────────────────────────────────────────
// 식별자를 만들 때 **무엇을 가리키는지**를 함수 이름으로 고른다. 사용자 변수를 가리키면
// 심볼이 필수라 `makeUserRef`(node_helpers)를 쓰고, 나머지는 심볼이 없다는 뜻을 이름에 담는다.
// 이름만 받는 `makeIdentifierRef`/`makeIdentifierRefFromSpan` 은 이 넷으로 옮긴 뒤 없앤다.

/// 속성 이름 — `o.call` 의 `call`, `{ v: … }` 의 `v`. 변수가 아니다.
pub fn makePropertyName(self: anytype, name: []const u8) !NodeIndex {
    return makeIdentifierRef(self, name);
}

/// 코드 안에 선언이 없는 전역·호스트 이름 — `Object`, `arguments`, `module`.
pub fn makeGlobalRef(self: anytype, name: []const u8) !NodeIndex {
    const node = try makeIdentifierRef(self, name);
    try self.markExplicitGlobalReference(node);
    return node;
}

/// 변환기가 만든 합성 변수 참조 — `_this`, `_state`, `_ret`. 사용자 심볼이 없다.
pub fn makeSyntheticRef(self: anytype, name: []const u8) !NodeIndex {
    const is_lexical_capture_alias = std.mem.eql(u8, name, "_this") or std.mem.eql(u8, name, "_arguments");
    const resolved = if (is_lexical_capture_alias and self.semantic_edit_enabled and
        self.capture_frame != 0 and !self.capture_scope.isNone())
        (try resolveScopedSyntheticOutputNameWithGraph(self, name, self.capture_scope)).name
    else
        try resolveSyntheticName(self, name);
    return markSynthetic(self, try makeIdentifierRef(self, resolved));
}

/// 이미 고유 이름을 확정한 생성자가 동일한 철자의 바인딩/참조를 만든다.
pub fn makeExactSyntheticRef(self: anytype, name: []const u8) !NodeIndex {
    return markSynthetic(self, try makeIdentifierRef(self, name));
}

/// Attach a private producer's exact identity and planned use scope at the
/// same time as its reference node. Later class assembly may claim the scope's
/// AST owner, but must not create the reference or guess its owner by spelling.
pub fn makePrivateExactSyntheticRefAtScope(self: anytype, name: []const u8, raw_symbol_id: ?u32, scope: ScopeId) !NodeIndex {
    if (!self.semantic_edit_enabled) return makeExactSyntheticRef(self, name);
    const symbol_id = raw_symbol_id orelse return giveUp(self, "generated private helper reference has no SymbolId", .{});
    try self.private_helper_symbol_ids.put(self.allocator, symbol_id, {});
    if (scope.isNone()) return giveUp(self, "generated private helper reference has no planned ScopeId", .{});
    const node = try makeExactSyntheticRef(self, name);
    try self.addSyntheticRefInScope(node, @fromBackingInt(@intCast(symbol_id)), scope, .{ .read = true });
    try self.trackExactOutputReference(node, symbol_id);
    return node;
}

/// An enclosing producer can place an already-built private fragment inside
/// a new function/switch. Move existing typed rows at that boundary; this is
/// not a Reference creator and never selects identities from identifier text.
pub fn relocatePrivateReferences(self: anytype, root: NodeIndex, output_scope: ScopeId) !void {
    if (!self.semantic_edit_enabled) return;
    const editor = &self.semantic_editor.?;
    const Work = struct { node: NodeIndex, scope: ScopeId };
    var stack: std.ArrayList(Work) = .empty;
    defer stack.deinit(self.allocator);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(self.allocator);
    try stack.append(self.allocator, .{ .node = root, .scope = output_scope });
    while (stack.pop()) |work| {
        if (work.node.isNone()) continue;
        const raw = @backingInt(work.node);
        const entry = try seen.getOrPut(self.allocator, raw);
        if (entry.found_existing) continue;
        const node = self.ast.getNode(work.node);
        const scope = self.outputOwnedScope(work.node) orelse work.scope;
        if (node.tag == .identifier_reference or node.tag == .assignment_target_identifier) {
            if (self.getSymbolIdAt(work.node)) |id| {
                if (self.private_helper_symbol_ids.contains(id)) {
                    const reference = (editor.referenceForNode(work.node) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return giveUp(self, "private reference scope lookup failed: {s}", .{@errorName(err)}),
                    }) orelse return giveUp(self, "private reference was not created by its producer", .{});
                    if (@backingInt(reference.symbol_id) != id)
                        return giveUp(self, "private reference changed its producer SymbolId", .{});
                    if (reference.scope_id != scope)
                        editor.moveReference(work.node, scope, reference.stmt_idx, reference.scope_stmt_idx) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => return giveUp(self, "private reference scope handoff failed: {s}", .{@errorName(err)}),
                        };
                }
            }
        }
        var children = @import("../parser/ast_walk.zig").children(self.ast, node);
        while (children.next()) |child| {
            // The value of a switch and the key of a method are read outside of the scope of their parent.
            const outside = @import("transformer/semantic_edit.zig").childSkipsOutputScope(self.ast, raw, @backingInt(child));
            try stack.append(self.allocator, .{ .node = child, .scope = if (outside) work.scope else scope });
        }
    }
}

pub fn makePrivateExactSyntheticRef(self: anytype, name: []const u8, raw_symbol_id: ?u32) !NodeIndex {
    return makePrivateExactSyntheticRefAtScope(self, name, raw_symbol_id, self.current_scope);
}

/// Create a write target for a producer-selected source binding while recording
/// its exact SymbolId and planned output ScopeId. The caller must reserve the
/// output scope before creating the enclosing AST owner, then bind that owner.
pub fn makeExactUserWriteTargetAtScope(
    self: anytype,
    symbol_id: symbol_mod.SymbolId,
    scope: ScopeId,
    node_span: Span,
) !NodeIndex {
    if (!self.semantic_edit_enabled)
        return giveUp(self, "exact user write target has no semantic editor", .{});
    const raw_symbol_id = @backingInt(symbol_id);
    const editor = self.semantic_editor orelse
        return giveUp(self, "exact user write target lost its semantic editor", .{});
    if (raw_symbol_id >= editor.symbols.items.len or scope.isNone() or
        scope.toIndex() >= editor.scopes.items.len)
        return giveUp(self, "exact user write target has an invalid SymbolId or ScopeId", .{});

    const symbol = editor.symbols.items[raw_symbol_id];
    if (symbol.scope_id.isNone() or symbol.scope_id.toIndex() >= editor.scopes.items.len)
        return giveUp(self, "exact user write target has no declaration ScopeId", .{});
    const name = if (symbol.synthetic_name.len > 0)
        symbol.synthetic_name
    else
        self.ast.getText(symbol.name);
    if (name.len == 0) return giveUp(self, "exact user write target has no binding spelling", .{});

    const name_span = try self.ast.addString(name);
    const target = try self.ast.addNode(.{
        .tag = .assignment_target_identifier,
        .span = node_span,
        .data = .{ .string_ref = name_span },
    });
    try self.addSyntheticRefInScope(target, symbol_id, scope, .{ .write = true });
    try self.trackExactOutputReferenceInScope(target, raw_symbol_id, scope);
    return target;
}

/// Reference the exact already-resolved spelling carried by a generated
/// binding handle. Unlike makeSyntheticRefFromSpan, this does not run name
/// collision resolution a second time.
pub fn makeExactSyntheticRefFromSpan(self: anytype, name_span: Span) !NodeIndex {
    return markSynthetic(self, try makeIdentifierRefFromSpan(self, name_span));
}

pub fn makeExactSyntheticBinding(self: anytype, name: []const u8) !NodeIndex {
    return markSynthetic(self, try makeBindingIdentifier(self, try self.ast.addString(name)));
}

/// Create a synthetic binding from the exact spelling already carried by its
/// references without running name collision resolution again.
pub fn makeExactSyntheticBindingFromSpan(self: anytype, name_span: Span) !NodeIndex {
    return markSynthetic(self, try makeBindingIdentifier(self, name_span));
}

/// Native classes may execute repeatedly in a block; private storage belongs
/// to each class evaluation. ES5 already owns it in its generated class IIFE.
pub fn privateStorageSymbolKind(self: anytype) symbol_mod.SymbolKind {
    return if (self.options.unsupported.class) .variable_var else .variable_let;
}

pub fn makePrivateStorageDeclaration(self: anytype, declarator: NodeIndex, span: Span) !NodeIndex {
    const declaration = try makeVarDeclaration(self, &.{declarator}, if (self.options.unsupported.class) .@"var" else .let, span);
    if (!self.options.unsupported.class)
        try self.ast.preserve_lexical_declaration_indices.append(self.allocator, @backingInt(declaration));
    return declaration;
}

pub const CapturedFunctionAssignment = struct { declaration: NodeIndex, assignment: NodeIndex };

/// Declare a captured extracted function before its class and assign the
/// closure after the class binding has a value.
pub fn buildCapturedFunctionAssignment(self: anytype, name: []const u8, value: NodeIndex, span: Span, binding_node: NodeIndex, raw_symbol_id: ?u32) !CapturedFunctionAssignment {
    if (self.semantic_edit_enabled and (binding_node.isNone() or raw_symbol_id == null))
        return giveUp(self, "captured private method assignment has no exact outer binding", .{});
    const binding = if (binding_node.isNone())
        try makeExactSyntheticBindingFromSpan(self, try self.ast.addString(name))
    else
        binding_node;
    const declaration = try makePrivateStorageDeclaration(self, try makeDeclarator(self, binding, .none, span), span);
    const target_span = try self.ast.addString(name);
    const target = try self.ast.addNode(.{
        .tag = .assignment_target_identifier,
        .span = target_span,
        .data = .{ .string_ref = target_span },
    });
    if (self.semantic_edit_enabled) {
        const symbol_id = raw_symbol_id.?;
        try self.private_helper_symbol_ids.put(self.allocator, symbol_id, {});
        const scope = self.semantic_editor.?.symbols.items[symbol_id].scope_id;
        try self.addSyntheticRefInScope(target, @fromBackingInt(@intCast(symbol_id)), scope, .{ .write = true });
        try self.trackExactOutputReference(target, symbol_id);
    }
    const assignment = try self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = span,
        .data = .{ .binary = .{ .left = target, .right = value, .flags = 0 } },
    });
    return .{ .declaration = declaration, .assignment = try makeExprStmt(self, assignment, span) };
}

/// 파일 전체에서 고유한 합성 함수 이름. 사용자 이름과 이전 생성 이름을 모두 피한다.
pub fn uniqueSyntheticName(self: anytype, prefix: []const u8, counter: *u32) ![]const u8 {
    if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
    const arena = self.name_arena.?.allocator();
    while (true) {
        counter.* += 1;
        const candidate = if (counter.* == 1)
            try arena.dupe(u8, prefix)
        else
            try std.fmt.allocPrint(arena, "{s}{d}", .{ prefix, counter.* });
        if (self.synthetic_taken.contains(candidate) or try syntheticNameInUse(self, candidate)) continue;
        try self.synthetic_taken.put(self.allocator, candidate, {});
        return candidate;
    }
}

/// Module-unique synthetic spelling that also avoids names visible to direct
/// eval in the scope where the generated binding will be observed.
pub fn uniqueSyntheticNameAvoidingDynamicEval(self: anytype, prefix: []const u8, counter: *u32, scope_id: ScopeId) ![]const u8 {
    if (scope_id.isNone()) return try uniqueSyntheticNameAvoidingAnyDynamicEval(self, prefix, counter);

    if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
    const arena = self.name_arena.?.allocator();
    while (true) {
        counter.* += 1;
        const candidate = if (counter.* == 1)
            try arena.dupe(u8, prefix)
        else
            try std.fmt.allocPrint(arena, "{s}{d}", .{ prefix, counter.* });
        if (self.synthetic_taken.contains(candidate) or
            try syntheticNameInUse(self, candidate) or
            self.synthetic_names.contains(candidate) or
            try nameAppearsInDynamicEvalString(self, scope_id, candidate)) continue;
        try self.synthetic_taken.put(self.allocator, candidate, {});
        return candidate;
    }
}

/// Module-unique synthetic spelling for a program-level generated binding that
/// can be observed by direct eval in any source scope.
pub fn uniqueSyntheticNameAvoidingAnyDynamicEval(self: anytype, prefix: []const u8, counter: *u32) ![]const u8 {
    if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
    const arena = self.name_arena.?.allocator();
    while (true) {
        counter.* += 1;
        const candidate = if (counter.* == 1)
            try arena.dupe(u8, prefix)
        else
            try std.fmt.allocPrint(arena, "{s}{d}", .{ prefix, counter.* });
        if (self.synthetic_taken.contains(candidate) or
            try syntheticNameInUse(self, candidate) or
            self.synthetic_names.contains(candidate) or
            try nameAppearsInAnyDynamicEvalString(self, candidate)) continue;
        try self.synthetic_taken.put(self.allocator, candidate, {});
        return candidate;
    }
}

/// Resolve a standalone runtime-helper local without changing bundler imports.
/// The helper preamble is emitted into the same top-level scope as the user's
/// file, so both a binding and an unresolved reference with this spelling must
/// reserve it. The preamble rewriter uses the same cached mapping.
pub fn resolveRuntimeHelperName(self: anytype, name: []const u8) ![]const u8 {
    if (self.options.emit_runtime_helper_imports) return name;
    const program_scope: ScopeId = if (self.parser_node_count > 0)
        if (self.scope_owner_map.get(self.parser_node_count - 1)) |raw|
            @fromBackingInt(@intCast(raw))
        else
            .none
    else
        .none;
    if (self.semantic_edit_enabled and self.options.defer_runtime_helper_name_resolution and
        (program_scope.isNone() or canUseLateStandaloneOutputName(self, program_scope))) return name;
    if (self.runtime_helper_aliases.get(name)) |resolved| return resolved;

    if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
    const arena = self.name_arena.?.allocator();
    const key = try arena.dupe(u8, name);
    const in_use = self.synthetic_taken.contains(name) or
        try syntheticNameInUse(self, name) or
        try nameAppearsInAnyDynamicEvalString(self, name);
    if (!in_use) {
        try self.runtime_helper_aliases.put(self.allocator, key, name);
        return name;
    }

    var counter: u32 = 1;
    const resolved = try uniqueSyntheticNameAvoidingAnyDynamicEval(self, name, &counter);
    try self.runtime_helper_aliases.put(self.allocator, key, resolved);
    return resolved;
}

/// 합성 식별자 노드로 기록한다(심볼 누락 검사기가 켜졌을 때만) — 그대로 돌려준다.
pub fn markSynthetic(self: anytype, node: NodeIndex) NodeIndex {
    if (self.synthetic_idents) |*set| set.put(self.allocator, @backingInt(node), {}) catch {};
    return node;
}

/// 합성 이름(`_this`·`_super`·`_loop`·`_ret`…)을 이 모듈에서 쓸 이름으로 정한다.
///
/// 변환기가 고정 이름으로 만드는 변수가 사용자 코드의 같은 이름과 겹치면 서로를 가린다 —
/// `const _this = 'x'; () => this` 를 es5 로 낮추면 `var _this = this` 가 사용자 `_this` 를 덮었고,
/// 사용자 `_super`·`_loop` 도 클래스·루프 낮추기를 깨뜨렸다. 소스에 같은 이름이 한 번이라도 나오면
/// `이름2`, `이름3`… 중 빈 이름을 쓴다. 결과는 모듈 단위로 기억해 같은 기본 이름을 쓰는 바인딩과
/// 참조가 늘 같은 이름이 되고, 서로 다른 합성 이름이 같은 결과로 겹치지 않게 한다. 결과는 사용 중이
/// 아닌 이름이라 해석한 이름을 다시 넣어도 그대로 나온다(span 으로 들고 다니다 생성 함수를 한 번 더 거치는 경로).
///
/// 제외: 임시 변수(`_a`, `_b2` — `makeTempVarSpan` 이 이미 비껴 가고 참조는 `makeTempVarRef` 로
/// 따로 만든다), 번들러와 이름으로 약속한 `_default`, 일반 합성 헬퍼 매개변수. `args` 는 이
/// 규칙의 예외로, 생성된 derived constructor rest parameter 의 사용자 이름 충돌을 확인한다.
pub fn resolveSyntheticName(self: anytype, name: []const u8) ![]const u8 {
    // The generated derived-class rest parameter is the one non-underscore
    // synthetic local that can be moved into a source lexical scope. Reserve
    // its spelling too, or `super(...args)` can shadow an outer `args` used by
    // a moved field initializer.
    const generated_rest_parameter = std.mem.eql(u8, name, "args");
    if (name.len < 2 or (name[0] != '_' and !generated_rest_parameter) or isTempLikeName(name) or std.mem.eql(u8, name, "_default")) return name;
    if (self.synthetic_names.get(name)) |r| return r;
    if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
    const arena = self.name_arena.?.allocator();
    // `name` 은 string_table 조각일 수 있다 — 다음 addString 전에 고정한다.
    const key = try arena.dupe(u8, name);
    var resolved: []const u8 = key;
    if (try syntheticNameInUse(self, key) or self.synthetic_taken.contains(key)) {
        var n: u32 = 2;
        while (true) : (n += 1) {
            const cand = try std.fmt.allocPrint(arena, "{s}{d}", .{ key, n });
            if (try syntheticNameInUse(self, cand) or self.synthetic_taken.contains(cand) or self.synthetic_names.contains(cand)) continue;
            resolved = cand;
            break;
        }
    }
    try self.synthetic_names.put(self.allocator, key, resolved);
    try self.synthetic_taken.put(self.allocator, resolved, {});
    return resolved;
}

/// Resolve a generated local while reserving identifiers exposed by direct
/// eval strings in its output scope. Generator state parameters are lowered
/// into the function body where those strings execute, so an eval-visible
/// spelling can shadow an otherwise unrelated global reference.
fn scopedSyntheticNameCacheKey(self: anytype, name: []const u8, scope_id: ScopeId) ![]const u8 {
    if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
    return try std.fmt.allocPrint(self.name_arena.?.allocator(), "{d}:{s}", .{ @backingInt(scope_id), name });
}

pub fn resolveSyntheticNameAvoidingDynamicEval(self: anytype, name: []const u8, scope_id: ScopeId) ![]const u8 {
    // A missing scope cannot constrain visibility to one owner. Conservatively
    // scan module-wide eval strings, but leave the choice in the base-name cache
    // so a caller can invalidate it before creating another generated owner.
    if (scope_id.isNone()) {
        const cache_key = try scopedSyntheticNameCacheKey(self, name, .none);
        _ = self.scoped_synthetic_names.remove(cache_key);
        const resolved = try resolveSyntheticNameAvoidingAnyDynamicEval(self, name);
        _ = self.scoped_synthetic_names.remove(cache_key);
        if (!std.mem.eql(u8, name, resolved)) {
            if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
            const key = try self.name_arena.?.allocator().dupe(u8, name);
            try self.synthetic_names.put(self.allocator, key, resolved);
        }
        return resolved;
    }

    const cache_key = try scopedSyntheticNameCacheKey(self, name, scope_id);
    if (self.scoped_synthetic_names.get(cache_key)) |cached| return cached;

    const resolved = try resolveSyntheticName(self, name);
    if (!try nameAppearsInDynamicEvalString(self, scope_id, resolved)) {
        try self.scoped_synthetic_names.put(self.allocator, cache_key, resolved);
        return resolved;
    }

    const arena = self.name_arena.?.allocator();
    var scoped_resolved: []const u8 = undefined;
    var suffix: u32 = 2;
    while (true) : (suffix += 1) {
        const candidate = try std.fmt.allocPrint(arena, "{s}{d}", .{ name, suffix });
        if (try syntheticNameInUse(self, candidate) or self.synthetic_taken.contains(candidate) or
            self.synthetic_names.contains(candidate) or
            try nameAppearsInDynamicEvalString(self, scope_id, candidate)) continue;
        scoped_resolved = candidate;
        break;
    }
    try self.scoped_synthetic_names.put(self.allocator, cache_key, scoped_resolved);
    try self.synthetic_taken.put(self.allocator, scoped_resolved, {});
    return scoped_resolved;
}

/// Resolve a generated local when its owner scope is unavailable. Direct eval
/// can still observe the binding through a closure, so reserve every statically
/// visible eval name in the module instead of falling back to spelling-only
/// collision checks.
pub fn resolveSyntheticNameAvoidingAnyDynamicEval(self: anytype, name: []const u8) ![]const u8 {
    const cache_key = try scopedSyntheticNameCacheKey(self, name, .none);
    if (self.scoped_synthetic_names.get(cache_key)) |cached| return cached;

    const resolved = try resolveSyntheticName(self, name);
    if (!try nameAppearsInAnyDynamicEvalString(self, resolved)) {
        try self.scoped_synthetic_names.put(self.allocator, cache_key, resolved);
        return resolved;
    }

    const arena = self.name_arena.?.allocator();
    var scoped_resolved: []const u8 = undefined;
    var suffix: u32 = 2;
    while (true) : (suffix += 1) {
        const candidate = try std.fmt.allocPrint(arena, "{s}{d}", .{ name, suffix });
        if (try syntheticNameInUse(self, candidate) or self.synthetic_taken.contains(candidate) or
            self.synthetic_names.contains(candidate) or
            try nameAppearsInAnyDynamicEvalString(self, candidate)) continue;
        scoped_resolved = candidate;
        break;
    }
    try self.scoped_synthetic_names.put(self.allocator, cache_key, scoped_resolved);
    try self.synthetic_taken.put(self.allocator, scoped_resolved, {});
    return scoped_resolved;
}

/// Resolve a generated name against direct-eval strings and update the shared
/// base-name cache when that check selects a scoped alias. Legacy synthetic
/// reference constructors receive only the base spelling, so they must see
/// the same choice as the producer that pre-resolved the binding.
pub fn resolveSyntheticNameAvoidingDynamicEvalAndRemember(
    self: anytype,
    name: []const u8,
    scope_id: ScopeId,
) ![]const u8 {
    const resolved = if (scope_id.isNone())
        try resolveSyntheticNameAvoidingAnyDynamicEval(self, name)
    else
        try resolveSyntheticNameAvoidingDynamicEval(self, name, scope_id);

    if (!std.mem.eql(u8, name, resolved)) {
        if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
        const key = try self.name_arena.?.allocator().dupe(u8, name);
        try self.synthetic_names.put(self.allocator, key, resolved);
    }
    return resolved;
}

/// Keep a stable internal spelling for a generated name whose exact SymbolId
/// will receive its emitted spelling in the standalone final-name pass.
///
/// The semantic editor keys bindings by spelling, so the staging spelling must
/// not equal a source binding's; otherwise the generated binding collides with
/// (or is attached to) the source symbol before the final-name pass (#5451).
/// A colliding base gets a collision-free staging spelling, and the final-name
/// pass starts again from the readable base recorded here.
pub fn deferSyntheticOutputName(self: anytype, name: []const u8) ![]const u8 {
    if (self.synthetic_names.get(name)) |resolved| {
        try self.synthetic_taken.put(self.allocator, resolved, {});
        try recordLateOutputNameBase(self, resolved, name);
        return resolved;
    }
    const staging = try resolveSyntheticName(self, name);
    try recordLateOutputNameBase(self, staging, name);
    return staging;
}

/// Defer a readable generated name after staging it through the full source
/// collision check, including temp-like spellings excluded by
/// `resolveSyntheticName`.
pub fn deferGeneratedOutputName(self: anytype, name: []const u8) ![]const u8 {
    if (self.synthetic_names.get(name)) |resolved| {
        try self.synthetic_taken.put(self.allocator, resolved, {});
        try recordLateOutputNameBase(self, resolved, name);
        return resolved;
    }
    const staging = try resolveGeneratedName(self, name);
    try recordLateOutputNameBase(self, staging, name);
    return staging;
}

/// Keep every late-name request in the registry, including collision-free
/// staging names. The standalone output pass uses this ledger to assert that
/// each deferred spelling is owned by an exact late-name SymbolId.
fn recordLateOutputNameBase(self: anytype, staging: []const u8, base_name: []const u8) !void {
    if (self.late_output_name_bases.get(staging)) |existing| {
        if (!std.mem.eql(u8, existing, base_name))
            return giveUp(self, "late output staging name was assigned conflicting output bases", .{});
        return;
    }
    if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
    const base = try self.name_arena.?.allocator().dupe(u8, base_name);
    try self.late_output_name_bases.put(self.allocator, staging, base);
}

pub const ScopedSyntheticOutputName = struct {
    name: []const u8,
    late: bool,
};

/// Share one collision decision between an exact generated reference and the
/// binding that is emitted later for its output scope.
pub fn resolveScopedSyntheticOutputName(self: anytype, name: []const u8, scope_id: ScopeId) !ScopedSyntheticOutputName {
    // A source collision only changes the staging spelling (see
    // `deferSyntheticOutputName`); the binding still takes the late path.
    const late = canUseLateStandaloneOutputName(self, scope_id);
    const resolved = if (late)
        try deferSyntheticOutputName(self, name)
    else
        try resolveSyntheticNameAvoidingDynamicEval(self, name, scope_id);
    return .{ .name = resolved, .late = late };
}

/// Allocate a distinct birth spelling without losing an eligible binding's
/// exact late-name role or its readable output base.
pub fn resolveDistinctScopedSyntheticOutputName(self: anytype, name: []const u8, scope_id: ScopeId) !ScopedSyntheticOutputName {
    var counter: u32 = 0;
    const staging = try uniqueSyntheticNameAvoidingDynamicEval(self, name, &counter, scope_id);
    const late = canUseLateStandaloneOutputName(self, scope_id);
    if (late) try recordLateOutputNameBase(self, staging, name);
    return .{ .name = staging, .late = late };
}

/// Resolve a capture spelling that may be assigned by either the standalone
/// final-name pass or the bundler's post-graph linker pass.
pub fn resolveScopedSyntheticOutputNameWithGraph(self: anytype, name: []const u8, scope_id: ScopeId) !ScopedSyntheticOutputName {
    const late = canUseLateStandaloneOutputName(self, scope_id) or
        canUseLateGraphOutputName(self, scope_id);
    const resolved = if (late)
        try deferSyntheticOutputName(self, name)
    else
        try resolveSyntheticNameAvoidingDynamicEval(self, name, scope_id);
    return .{ .name = resolved, .late = late };
}

/// Resolve a readable generated binding whose name can also look like a
/// transformer temp (for example `_c` or `_s`). Those names must still avoid
/// source bindings before the semantic editor registers their exact SymbolId.
pub fn resolveScopedGeneratedOutputName(self: anytype, name: []const u8, scope_id: ScopeId) !ScopedSyntheticOutputName {
    const late = canUseLateStandaloneOutputName(self, scope_id);
    const resolved = if (late)
        try deferGeneratedOutputName(self, name)
    else
        try resolveGeneratedNameAvoidingDynamicEval(self, name, scope_id);
    return .{ .name = resolved, .late = late };
}

/// Mark an exact generated binding for the standalone final-name pass.
pub fn markStandaloneLateSyntheticSymbol(self: anytype, symbol_id: symbol_mod.SymbolId, kind: symbol_mod.SyntheticKind) void {
    const editor = if (self.semantic_editor) |*existing| existing else return lost(self, {}, "late synthetic output name has no semantic editor", .{});
    const raw = @backingInt(symbol_id);
    if (raw >= editor.symbols.items.len) return lost(self, {}, "late synthetic output name has an invalid SymbolId", .{});
    editor.symbols.items[raw].synthetic_kind = kind;
}

/// Mark an exact generated binding for the bundler's post-graph output-name
/// resolver. The hint is carried through semantic reanalysis by its binding
/// NodeIndex, so linker naming never has to rediscover the producer by text.
pub fn markLateGraphSyntheticSymbol(
    self: anytype,
    symbol_id: symbol_mod.SymbolId,
    kind: symbol_mod.SyntheticKind,
    output_name_hint: []const u8,
) void {
    const editor = if (self.semantic_editor) |*existing| existing else return lost(self, {}, "late graph output name has no semantic editor", .{});
    const raw = @backingInt(symbol_id);
    if (raw >= editor.symbols.items.len) return lost(self, {}, "late graph output name has an invalid SymbolId", .{});
    if (output_name_hint.len == 0) return lost(self, {}, "late graph output name has an empty hint", .{});
    const symbol = &editor.symbols.items[raw];
    if (symbol.scope_id.isNone()) return lost(self, {}, "late graph output name has no owner scope", .{});
    if (symbol.synthetic_kind) |existing_kind| {
        if (existing_kind != kind) return lost(self, {}, "late graph output name has a conflicting SyntheticKind", .{});
    }
    if (symbol.output_name_hint.len > 0 and !std.mem.eql(u8, symbol.output_name_hint, output_name_hint))
        return lost(self, {}, "late graph output name has a conflicting hint", .{});
    symbol.synthetic_kind = kind;
    symbol.output_name_hint = output_name_hint;
}

/// Select the proper exact-ID marker for a scope that admitted late naming.
pub fn markScopedLateSyntheticSymbol(
    self: anytype,
    symbol_id: symbol_mod.SymbolId,
    scope_id: ScopeId,
    kind: symbol_mod.SyntheticKind,
    output_name_hint: []const u8,
) void {
    if (canUseLateGraphOutputName(self, scope_id)) {
        markLateGraphSyntheticSymbol(self, symbol_id, kind, output_name_hint);
    } else if (canUseLateStandaloneOutputName(self, scope_id)) {
        markStandaloneLateSyntheticSymbol(self, symbol_id, kind);
    } else {
        return lost(self, {}, "late synthetic output name lost its eligible scope", .{});
    }
}

/// Mark a generated temp for standalone SymbolId-based final naming when its
/// exact output scope permits renaming. Dynamic scopes keep their staging name.
pub fn markStandaloneLateSyntheticTemp(self: anytype, symbol_id: ?symbol_mod.SymbolId, scope_id: ScopeId) void {
    if (!canUseLateStandaloneOutputName(self, scope_id)) return;
    const id = symbol_id orelse return lost(self, {}, "late standalone temp has no exact SymbolId", .{});
    const editor = if (self.semantic_editor) |*existing| existing else return lost(self, {}, "late standalone temp has no semantic editor", .{});
    const raw = @backingInt(id);
    if (raw >= editor.symbols.items.len) return lost(self, {}, "late standalone temp has an invalid SymbolId", .{});
    if (editor.symbols.items[raw].synthetic_kind == null)
        editor.symbols.items[raw].synthetic_kind = .standalone_temp_binding;
}

/// Mark an exact standalone synthetic binding whose internal staging spelling
/// differs from its readable output-name base.
pub fn markStandaloneLateSyntheticOutputName(
    self: anytype,
    symbol_id: symbol_mod.SymbolId,
    expected_staging_name: []const u8,
    kind: symbol_mod.SyntheticKind,
    output_name_hint: []const u8,
) void {
    const editor = if (self.semantic_editor) |*existing| existing else return lost(self, {}, "late synthetic output name has no semantic editor", .{});
    const raw = @backingInt(symbol_id);
    if (raw >= editor.symbols.items.len) return lost(self, {}, "late synthetic output name has an invalid SymbolId", .{});
    const generated = &editor.symbols.items[raw];
    if (!std.mem.eql(u8, generated.synthetic_name, expected_staging_name))
        return lost(self, {}, "late synthetic output name lost its staging spelling", .{});
    generated.synthetic_kind = kind;
    generated.output_name_hint = output_name_hint;
}

/// Resolve a codegen-created binding whose readable base name is not one of the
/// underscore-prefixed transformer temps. Check the original source as well as
/// other generated names so a parser-lowered Flow component helper cannot
/// collide with a user binding of the same spelling.
pub fn resolveGeneratedName(self: anytype, name: []const u8) ![]const u8 {
    if (self.synthetic_names.get(name)) |r| return r;
    if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
    const arena = self.name_arena.?.allocator();
    // `name` 은 string_table 조각일 수 있다 — 다음 addString 전에 고정한다.
    const key = try arena.dupe(u8, name);
    var resolved: []const u8 = key;
    if (try nameAppearsInSource(self, key) or self.synthetic_taken.contains(key)) {
        var n: u32 = 2;
        while (true) : (n += 1) {
            const cand = try std.fmt.allocPrint(arena, "{s}{d}", .{ key, n });
            if (try nameAppearsInSource(self, cand) or self.synthetic_taken.contains(cand) or self.synthetic_names.contains(cand)) continue;
            resolved = cand;
            break;
        }
    }
    try self.synthetic_names.put(self.allocator, key, resolved);
    try self.synthetic_taken.put(self.allocator, resolved, {});
    return resolved;
}

/// Resolve a readable generated binding while also reserving statically
/// visible names in direct-eval strings. Unlike `resolveSyntheticName`, this
/// path deliberately does not exempt temp-like names such as `_c` and `_s`.
pub fn resolveGeneratedNameAvoidingDynamicEval(self: anytype, name: []const u8, scope_id: ScopeId) ![]const u8 {
    if (scope_id.isNone()) return try resolveGeneratedNameAvoidingAnyDynamicEval(self, name);

    const cache_key = try scopedSyntheticNameCacheKey(self, name, scope_id);
    if (self.scoped_generated_names.get(cache_key)) |cached| return cached;

    // Reuse the module-wide preferred spelling only when it is also safe in
    // this output scope. A stricter scope may need a different suffix, but
    // that must not rewrite the spelling already selected for another scope.
    if (self.synthetic_names.get(name)) |cached| {
        if (!try nameAppearsInDynamicEvalString(self, scope_id, cached)) {
            try self.scoped_generated_names.put(self.allocator, cache_key, cached);
            return cached;
        }
    }

    if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
    const arena = self.name_arena.?.allocator();
    const key = try arena.dupe(u8, name);
    var resolved = key;
    var suffix: usize = 2;
    while (true) {
        if (!(try nameAppearsInSource(self, resolved)) and
            !self.synthetic_taken.contains(resolved) and
            !self.synthetic_names.contains(resolved) and
            !(try nameAppearsInDynamicEvalString(self, scope_id, resolved))) break;
        resolved = try std.fmt.allocPrint(arena, "{s}{d}", .{ name, suffix });
        suffix += 1;
    }

    if (!self.synthetic_names.contains(name))
        try self.synthetic_names.put(self.allocator, key, resolved);
    try self.synthetic_taken.put(self.allocator, resolved, {});
    try self.scoped_generated_names.put(self.allocator, cache_key, resolved);
    return resolved;
}

/// Resolve a generated local when its owner scope is unavailable. Since a
/// generated program binding can be observed by eval in any source scope,
/// reserve all statically visible eval names before sharing the spelling with
/// later binding and reference producers.
pub fn resolveGeneratedNameAvoidingAnyDynamicEval(self: anytype, name: []const u8) ![]const u8 {
    const resolved = try resolveGeneratedName(self, name);
    if (!try nameAppearsInAnyDynamicEvalString(self, resolved)) return resolved;

    if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
    const arena = self.name_arena.?.allocator();
    var suffix: usize = 2;
    while (true) : (suffix += 1) {
        const candidate = try std.fmt.allocPrint(arena, "{s}{d}", .{ name, suffix });
        if (try nameAppearsInSource(self, candidate) or self.synthetic_taken.contains(candidate) or
            self.synthetic_names.contains(candidate) or
            try nameAppearsInAnyDynamicEvalString(self, candidate)) continue;

        const key = try arena.dupe(u8, name);
        try self.synthetic_names.put(self.allocator, key, candidate);
        try self.synthetic_taken.put(self.allocator, candidate, {});
        return candidate;
    }
}

/// 사용자 코드가 `name` 을 변수로 쓰는지 — 선언한 바인딩(분석기 심볼)이나 선언 없이 참조한 전역.
/// 속성 이름(`obj._state`)·주석은 가리지 않으므로 세지 않는다. 분석 결과가 없는 경로(심볼 없음)는
/// 소스 텍스트로 보수적으로 판정한다.
/// Text of `span` that stays valid while nodes are being added: generated names live in a table
/// that moves when it grows.
pub fn stableText(self: anytype, span: Span) ![]const u8 {
    const text = self.ast.getText(span);
    if (span.start & ast_mod.Ast.STRING_TABLE_BIT == 0) return text;
    if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
    return self.name_arena.?.allocator().dupe(u8, text);
}

fn syntheticNameInUse(self: anytype, name: []const u8) !bool {
    if (self.symbols.len == 0) return try nameAppearsInSource(self, name);
    if (self.unresolved_references) |u| {
        if (u.contains(name)) return true;
    } else if (try nameAppearsInSource(self, name)) return true;
    if (self.user_symbol_names == null) {
        var set: std.StringHashMapUnmanaged(void) = .empty;
        errdefer set.deinit(self.allocator);
        if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
        const name_allocator = self.name_arena.?.allocator();
        for (self.symbols) |sym| {
            const raw_name = self.ast.getText(sym.name);
            const normalized_name = if (std.mem.indexOfScalar(u8, raw_name, '\\') != null) blk: {
                const decode_buffer = try name_allocator.alloc(u8, raw_name.len);
                break :blk Scanner.decodeIdentifierEscapesInto(raw_name, decode_buffer) orelse raw_name;
            } else try stableText(self, sym.name);
            try set.put(self.allocator, normalized_name, {});
        }
        self.user_symbol_names = set;
    }
    return self.user_symbol_names.?.contains(name);
}

/// span 판 — 이름이 바뀌면 새 span 을 돌려준다.
fn resolveSyntheticSpan(self: anytype, name_span: Span) !Span {
    const text = self.ast.getText(name_span);
    const is_lexical_capture_alias = std.mem.eql(u8, text, "_this") or std.mem.eql(u8, text, "_arguments");
    const resolved = if (is_lexical_capture_alias and self.semantic_edit_enabled and
        self.capture_frame != 0 and !self.capture_scope.isNone())
        (try resolveScopedSyntheticOutputNameWithGraph(self, text, self.capture_scope)).name
    else
        try resolveSyntheticName(self, text);
    if (std.mem.eql(u8, resolved, self.ast.getText(name_span))) return name_span;
    return self.ast.addString(resolved);
}

/// `makeSyntheticRef` 의 span 판 (이미 addString 한 이름).
pub fn makeSyntheticRefFromSpan(self: anytype, name_span: Span) !NodeIndex {
    return markSynthetic(self, try makeIdentifierRefFromSpan(self, try resolveSyntheticSpan(self, name_span)));
}

/// `makePropertyName` 의 span 판.
pub fn makePropertyNameFromSpan(self: anytype, name_span: Span) !NodeIndex {
    return makeIdentifierRefFromSpan(self, name_span);
}

/// `makeGlobalRef` 의 span 판.
pub fn makeGlobalRefFromSpan(self: anytype, name_span: Span) !NodeIndex {
    const node = try makeIdentifierRefFromSpan(self, name_span);
    try self.markExplicitGlobalReference(node);
    return node;
}

/// 이름 문자열로 identifier_reference 노드 생성. 가리키는 대상을 드러내는 위 함수들로만
/// 부른다 — 이름만 받아서는 사용자 변수 심볼을 빠뜨려도 드러나지 않는다 (#4760).
fn makeIdentifierRef(self: anytype, name: []const u8) !NodeIndex {
    const name_span = try self.ast.addString(name);
    return self.ast.addNode(.{
        .tag = .identifier_reference,
        .span = name_span,
        .data = .{ .string_ref = name_span },
    });
}

/// #1621 / #1752: runtime helper (`__extends`, `__classCallCheck` 등) 용
/// identifier_reference. `self.options.minify_whitespace` 가 true 면 preamble 과
/// 동일한 축약 이름(`$eX`, `$cC` 등) 으로 emit. 그렇지 않으면 원본 이름 그대로.
///
/// 일반 identifier (`Math`, `writable`, `value` 등) 에는 절대 쓰지 말 것 — 이 함수는
/// `runtime_helper_names.helperName` 화이트리스트에 등록된 이름만 처리한다. 등록되지
/// 않은 이름을 넘기면 minify 모드에서도 원본 그대로 반환 → 동작은 정상이지만 축약 효과 없음.
///
/// transformer → bundler 역의존을 피하기 위해 `bundler/domain/emission/runtime/runtime_helpers.zig` 가 아니라
/// 공용 모듈 `../runtime_helper_names.zig` 를 import 한다.
/// A private-member mapping stores its class name as a slice; a generated name
/// lives in the AST string table, which later `addString` calls may move.
/// Read the spelling from the binding node at the point of use.
pub fn freshClassNameText(self: anytype, stored: []const u8, node: NodeIndex) []const u8 {
    if (node.isNone()) return stored;
    const n = self.ast.getNode(node);
    return switch (n.tag) {
        .binding_identifier, .identifier_reference => self.ast.getText(n.data.string_ref),
        else => stored,
    };
}

pub fn makeRuntimeHelperRef(self: anytype, base_name: []const u8) !NodeIndex {
    if (self.semantic_edit_enabled) {
        if (self.runtime_helper_symbol_ids.get(base_name)) |symbol_id| {
            const editor = self.semantic_editor orelse return giveUp(self, "runtime helper SymbolId has no semantic editor", .{});
            const raw_id = @backingInt(symbol_id);
            if (raw_id >= editor.symbols.items.len)
                return giveUp(self, "runtime helper SymbolId is out of range", .{});
            // Once the first callsite has selected the helper identity, later
            // callsites reuse its exact spelling and graph edge. Name resolution
            // is only needed to reserve the first callsite's SymbolId.
            const idx = try makeExactSyntheticRefFromSpan(self, editor.symbols.items[raw_id].name);
            try self.markRuntimeHelperRef(idx);
            try self.trackRuntimeHelperRefWithId(idx, symbol_id);
            return idx;
        }
    }

    const names = @import("../runtime_helper_names.zig");
    const local_name = names.helperName(base_name, self.options.minify_whitespace);
    const resolved = try resolveRuntimeHelperName(self, local_name);
    const idx = markSynthetic(self, try makeIdentifierRef(self, resolved));
    // #2869 helper call site 를 marker 에 등록 → resync analyzer 가 user scope 가 아니라
    // helper_scope_map 으로 격리해 binding. user 가 동일 이름 local 을 선언해도 helper
    // 호출이 user binding 으로 잘못 resolve 되지 않는다.
    try self.markRuntimeHelperRef(idx);
    if (try self.trackRuntimeHelperRef(idx, resolved)) |symbol_id| {
        if (self.runtime_helper_symbol_ids.get(base_name)) |existing| {
            if (existing != symbol_id)
                return giveUp(self, "runtime helper {s} changed SymbolId within one transform", .{base_name});
        } else {
            if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
            const stable_base = try self.name_arena.?.allocator().dupe(u8, base_name);
            try self.runtime_helper_symbol_ids.put(self.allocator, stable_base, symbol_id);
        }
    }
    return idx;
}

/// default initializer가 함수 body로 내려간 뒤에도 parameter/destructuring
/// binding의 TDZ read를 보존한다. `tdz_names`에 들어 있는 이름의
/// identifier_reference를 `__tdz("name")` 호출로 치환한다.
pub fn rewriteTDZReferences(self: anytype, root: NodeIndex, tdz_names: []const Span) !void {
    if (root.isNone() or tdz_names.len == 0) return;
    try rewriteTDZReferencesInner(self, root, tdz_names);
}

fn rewriteTDZReferencesInner(self: anytype, idx: NodeIndex, tdz_names: []const Span) !void {
    if (idx.isNone()) return;
    const raw_i = @backingInt(idx);
    if (raw_i >= self.ast.nodes.items.len) return;

    const node = self.ast.nodes.items[raw_i];
    switch (node.tag) {
        .identifier_reference => {
            if (tdzNameMatch(self, node.data.string_ref, tdz_names)) |name_span| {
                const call = try makeTDZCall(self, name_span, node.span);
                // This source read is replaced by a name-based runtime TDZ
                // check. Do not leave its old parameter SymbolId on the new
                // call expression after the output binding moves to the body
                // function scope.
                try self.removeSemanticReference(idx);
                self.ast.nodes.items[raw_i] = self.ast.getNode(call);
            }
            return;
        },
        .assignment_expression => {
            const target = node.data.binary.left;
            const target_node = self.ast.getNode(target);
            if (target_node.tag == .assignment_target_identifier or target_node.tag == .identifier_reference) {
                if (tdzNameMatch(self, target_node.data.string_ref, tdz_names)) |name_span| {
                    // `x = f()` calls `f` before it fails, `x += f()` reads `x` first.
                    const right = node.data.binary.right;
                    try rewriteTDZReferencesInner(self, right, tdz_names);
                    const call = try makeTDZCall(self, name_span, target_node.span);
                    try self.removeSemanticReference(target);
                    const plain = node.data.binary.flags == @backingInt(token_mod.Kind.eq);
                    const steps = try self.ast.addNodeList(if (plain) &.{ right, call } else &.{ call, right });
                    self.ast.nodes.items[raw_i] = .{ .tag = .sequence_expression, .span = node.span, .data = .{ .list = steps } };
                    return;
                }
            }
        },
        .update_expression => {
            const target = self.ast.readExtraNode(node.data.extra, 0);
            const target_node = self.ast.getNode(target);
            if (target_node.tag == .assignment_target_identifier or target_node.tag == .identifier_reference) {
                if (tdzNameMatch(self, target_node.data.string_ref, tdz_names)) |name_span| {
                    const call = try makeTDZCall(self, name_span, node.span);
                    try self.removeSemanticReference(target);
                    self.ast.nodes.items[raw_i] = self.ast.getNode(call);
                    return;
                }
            }
        },
        // default initializer 평가 중에는 nested function/class body가 실행되지 않는다.
        .function_expression,
        .function_declaration,
        .function,
        .arrow_function_expression,
        .class_expression,
        .class_declaration,
        => return,
        else => {},
    }

    switch (node.tag) {
        .object_property => {
            const left = node.data.binary.left;
            const right = node.data.binary.right;
            if (!left.isNone()) {
                const left_node = self.ast.getNode(left);
                if (left_node.tag == .computed_property_key) {
                    try rewriteTDZReferencesInner(self, left, tdz_names);
                }
            }
            if (!right.isNone()) {
                if (@backingInt(right) == @backingInt(left)) {
                    const right_node = self.ast.getNode(right);
                    if (right_node.tag == .identifier_reference) {
                        if (tdzNameMatch(self, right_node.data.string_ref, tdz_names)) |name_span| {
                            const call = try makeTDZCall(self, name_span, right_node.span);
                            try self.removeSemanticReference(right);
                            self.ast.nodes.items[raw_i].data.binary.right = call;
                        }
                    }
                } else {
                    try rewriteTDZReferencesInner(self, right, tdz_names);
                }
            }
            return;
        },
        .static_member_expression, .private_field_expression => {
            try rewriteTDZReferencesInner(self, @fromBackingInt(@intCast(self.ast.extra_data.items[node.data.extra])), tdz_names);
            return;
        },
        else => {},
    }

    switch (Node.Tag.dataKind(node.tag)) {
        .leaf => {},
        .unary => try rewriteTDZReferencesInner(self, node.data.unary.operand, tdz_names),
        .binary => {
            try rewriteTDZReferencesInner(self, node.data.binary.left, tdz_names);
            try rewriteTDZReferencesInner(self, node.data.binary.right, tdz_names);
        },
        .ternary => {
            try rewriteTDZReferencesInner(self, node.data.ternary.a, tdz_names);
            try rewriteTDZReferencesInner(self, node.data.ternary.b, tdz_names);
            try rewriteTDZReferencesInner(self, node.data.ternary.c, tdz_names);
        },
        .list => {
            // realloc-safe — TDZ name 매칭 시 makeTDZCall → makeStaticMember → addExtras 가
            // extra_data 를 grow 시켜 캡처된 slice invalid (#2426).
            var iter = self.ast.iterateExtraList(node.data.list);
            while (iter.next()) |child| try rewriteTDZReferencesInner(self, child, tdz_names);
        },
        .extra => {
            const e = node.data.extra;
            for (Node.Tag.extraChildOffsets(node.tag)) |offset| {
                try rewriteTDZReferencesInner(self, self.ast.readExtraNode(e, offset), tdz_names);
            }
            for (Node.Tag.extraListOffsets(node.tag)) |pair| {
                const start = self.ast.readExtra(e, pair[0]);
                const len = self.ast.readExtra(e, pair[1]);
                var iter = self.ast.iterateExtraList(.{ .start = start, .len = len });
                while (iter.next()) |child| try rewriteTDZReferencesInner(self, child, tdz_names);
            }
        },
    }
}

fn tdzNameMatch(self: anytype, ref_span: Span, tdz_names: []const Span) ?Span {
    const ref_text = self.ast.getText(ref_span);
    for (tdz_names) |name_span| {
        if (std.mem.eql(u8, ref_text, self.ast.getText(name_span))) return name_span;
    }
    return null;
}

fn makeTDZCall(self: anytype, name_span: Span, span: Span) !NodeIndex {
    self.runtime_helpers.tdz = true;

    const name = self.ast.getText(name_span);
    const quoted = try std.fmt.allocPrint(self.allocator, "\"{s}\"", .{name});
    defer self.allocator.free(quoted);
    const str_span = try self.ast.addString(quoted);
    const str = try self.ast.addNode(.{
        .tag = .string_literal,
        .span = str_span,
        .data = .{ .string_ref = str_span },
    });

    const callee = try makeRuntimeHelperRef(self, "__tdz");
    return makeCallExpr(self, callee, &.{str}, span);
}

/// Span으로 identifier_reference 노드 생성 (이미 addString된 span 사용).
pub fn makeIdentifierRefFromSpan(self: anytype, name_span: Span) !NodeIndex {
    return self.ast.addNode(.{
        .tag = .identifier_reference,
        .span = name_span,
        .data = .{ .string_ref = name_span },
    });
}

/// obj.prop static member expression 생성.
/// extra = [object, property, flags=0]
pub fn makeStaticMember(self: anytype, obj: NodeIndex, prop: NodeIndex, span: Span) !NodeIndex {
    const me = try self.ast.addExtras(&.{ @backingInt(obj), @backingInt(prop), 0 });
    return self.ast.addNode(.{
        .tag = .static_member_expression,
        .span = span,
        .data = .{ .extra = me },
    });
}

/// obj[prop] computed member expression 생성.
/// 문자열 키("aria-busy")나 숫자 키처럼 dot notation이 불가능한 경우 사용.
/// extra = [object, property, flags=0]
pub fn makeComputedMember(self: anytype, obj: NodeIndex, prop: NodeIndex, span: Span) !NodeIndex {
    const me = try self.ast.addExtras(&.{ @backingInt(obj), @backingInt(prop), 0 });
    return self.ast.addNode(.{
        .tag = .computed_member_expression,
        .span = span,
        .data = .{ .extra = me },
    });
}

/// 프로퍼티 키의 타입에 따라 static(dot) 또는 computed(bracket) member expression 생성.
/// string_literal, numeric_literal → bracket notation (_ref["aria-busy"], _ref[0])
/// 그 외 (identifier 등) → dot notation (_ref.key)
pub fn makeMemberFromKey(self: anytype, obj: NodeIndex, prop: NodeIndex, key_tag: ast_mod.Node.Tag, span: Span) !NodeIndex {
    return switch (key_tag) {
        .string_literal, .numeric_literal, .computed_property_key => makeComputedMember(self, obj, prop, span),
        else => makeStaticMember(self, obj, prop, span),
    };
}

/// ast의 key_idx로부터 obj.key 또는 obj[key] member expression 생성.
/// computed_property_key → 내부 표현식을 unwrap하여 bracket notation.
/// string_literal, numeric_literal → bracket notation.
/// 그 외 (identifier) → dot notation (symbol 전파 없음 — 프로퍼티 이름은 리네이밍 대상이 아님).
pub fn makeMemberFromKeyIdx(self: anytype, obj: NodeIndex, key_idx: NodeIndex, span: Span) !NodeIndex {
    const key_node = self.ast.getNode(key_idx);
    if (key_node.tag == .computed_property_key) {
        const inner = try self.visitNode(key_node.data.unary.operand);
        return makeComputedMember(self, obj, inner, span);
    }
    if (key_node.tag == .string_literal or key_node.tag == .numeric_literal or key_node.tag == .bigint_literal) {
        // Literal keys must remain literal AST nodes. Converting a quoted Flow
        // component prop such as `'data-value' as value` into an identifier
        // reference makes semantic re-analysis treat the property name as a
        // source variable and can invalidate the retained graph. Numeric/bigint
        // keys also have non-string_ref data variants; copying all three kinds
        // preserves their original spelling and computed-member semantics.
        const literal_key = try self.ast.addNode(.{
            .tag = key_node.tag,
            .span = key_node.span,
            .data = key_node.data,
        });
        return makeComputedMember(self, obj, literal_key, span);
    }
    // 프로퍼티 키는 문자열 이름이므로 visitNode(symbol 전파) 대신 span만 복사.
    // destructuring { polyfillGlobal: renamed } → _ref.polyfillGlobal 에서
    // linker가 polyfillGlobal → polyfillGlobal$4 로 잘못 리네이밍하는 것을 방지.
    const new_key = try makePropertyNameFromSpan(self, key_node.data.string_ref);
    return makeMemberFromKey(self, obj, new_key, key_node.tag, span);
}

/// callee(args...) call expression 생성.
/// extra = [callee, args_start, args_len, flags=0]
pub fn makeCallExpr(self: anytype, callee: NodeIndex, args: []const NodeIndex, span: Span) !NodeIndex {
    const args_list = try self.ast.addNodeList(args);
    const call_extra = try self.ast.addExtras(&.{
        @backingInt(callee), args_list.start, args_list.len, 0,
    });
    return self.ast.addNode(.{
        .tag = .call_expression,
        .span = span,
        .data = .{ .extra = call_extra },
    });
}

/// assignment target reference 보존용 구성 요소.
///
/// `obj[key] ||= rhs` 같은 compound/logical assignment는 좌변이 단순 값이 아니라
/// JS Reference(receiver + key)다. receiver/key를 read/write 양쪽에서 새로 평가하면
/// `getObj().x ||= y`가 `getObj()`를 두 번 호출한다. 이 구조체는 read/value/write가
/// 같은 receiver/key 평가 결과를 공유하도록 미리 준비한 member expression 묶음이다.
pub const AssignmentTargetRef = struct {
    read: NodeIndex,
    value: NodeIndex,
    write: NodeIndex,
    temps: [2]?AssignmentTempRefs = .{ null, null },
    references: [2]?AssignmentReferenceCopies = .{ null, null },
};

const AssignmentTempRefs = struct {
    identity: TempIdentityCapture,
    first_write: NodeIndex,
    value_read: NodeIndex,
    write_read: NodeIndex,
};

const AssignmentReferenceCopies = struct {
    source: NodeIndex,
    value_read: NodeIndex,
    write_read: NodeIndex,
};

/// prepareAssignmentTargetRef가 만든 후보 중 실제 출력에 사용된 임시 변수와 원본 참조만 등록한다.
/// read는 모든 호출자가 쓰고, value/write는 lowering별로 다르다.
pub fn trackAssignmentTargetRefs(self: anytype, target: AssignmentTargetRef, use_value: bool, use_write: bool) !void {
    for (target.temps) |maybe_temp| {
        const temp = maybe_temp orelse continue;
        if (temp.identity.symbol_id) |symbol_id| {
            if (use_value)
                try self.addSyntheticRefInScope(temp.value_read, symbol_id, temp.identity.reference_scope, .{ .read = true });
            if (use_write)
                try self.addSyntheticRefInScope(temp.write_read, symbol_id, temp.identity.reference_scope, .{ .read = true });
        } else {
            try trackDeferredTempIdentityReference(self, temp.identity, temp.first_write, self.current_scope, .{ .write = true });
            if (use_value)
                try trackDeferredTempIdentityReference(self, temp.identity, temp.value_read, self.current_scope, .{ .read = true });
            if (use_write)
                try trackDeferredTempIdentityReference(self, temp.identity, temp.write_read, self.current_scope, .{ .read = true });
        }
    }
    for (target.references) |maybe_reference| {
        const reference = maybe_reference orelse continue;
        if (use_value) try self.duplicateUserReference(reference.source, reference.value_read);
        if (use_write) try self.duplicateUserReference(reference.source, reference.write_read);
    }
}

/// assignment target의 Reference를 1회 평가 형태로 준비.
/// 지원 대상: `x` (identifier), `obj.x`, `obj[key]`.
/// 그 외 target (private field 등) 이면 null을 반환한다.
pub fn prepareAssignmentTargetRef(
    self: anytype,
    left_idx: NodeIndex,
    span: Span,
) !?AssignmentTargetRef {
    if (left_idx.isNone()) return null;
    // `(zz) ??= 1` and `(zz as T) **= 2` assign to the name inside.
    const target_idx = unwrapTransparentWrappers(self, left_idx);
    const left = self.ast.getNode(target_idx);
    switch (left.tag) {
        .identifier_reference, .assignment_target_identifier => {
            const visited = try self.visitNode(target_idx);
            switch (self.ast.getNode(visited).tag) {
                .identifier_reference, .assignment_target_identifier => return .{
                    .read = visited,
                    .value = try cloneNode(self, visited),
                    .write = try cloneNode(self, visited),
                },
                // A class writing its own name goes through a member. A flat copy
                // would share the object node, so build each access separately.
                else => return .{
                    .read = visited,
                    .value = try self.visitNode(target_idx),
                    .write = try self.visitNode(target_idx),
                },
            }
        },
        .static_member_expression, .computed_member_expression => {},
        else => return null,
    }

    const e = left.data.extra;
    const old_obj = self.readNodeIdx(e, 0);
    const old_prop = self.readNodeIdx(e, 1);
    const flags = self.readU32(e, 2);

    const obj = try makeSingleEvalExpr(self, old_obj, span, true);
    const prop = if (left.tag == .computed_member_expression)
        try makeSingleEvalExpr(self, old_prop, span, false)
    else
        try makeStaticPropRef(self, old_prop);

    return .{
        .read = try makeMemberWithFlags(self, left.tag, obj.read, prop.read, flags, left.span),
        .value = try makeMemberWithFlags(self, left.tag, obj.value, prop.value, flags, left.span),
        .write = try makeMemberWithFlags(self, left.tag, obj.write, prop.write, flags, left.span),
        .temps = .{ obj.temp, prop.temp },
        .references = .{ obj.references, prop.references },
    };
}

const SingleEvalExpr = struct {
    read: NodeIndex,
    value: NodeIndex,
    write: NodeIndex,
    temp: ?AssignmentTempRefs = null,
    references: ?AssignmentReferenceCopies = null,
};

fn makeSingleEvalExpr(
    self: anytype,
    old_idx: NodeIndex,
    span: Span,
    simple_identifier_is_reusable: bool,
) !SingleEvalExpr {
    const old = self.ast.getNode(old_idx);
    if (old.tag == .super_expression) {
        const visited = try self.visitNode(old_idx);
        return .{
            .read = visited,
            .value = try cloneNode(self, visited),
            .write = try cloneNode(self, visited),
        };
    }

    const visited = try self.visitNode(old_idx);
    // Visiting can turn the name into an expression, such as a check that it is initialized.
    // That is evaluated once, like any other object.
    if (simple_identifier_is_reusable and old.tag == .identifier_reference and self.ast.getNode(visited).tag == .identifier_reference) {
        const value_read = try cloneNode(self, visited);
        const write_read = try cloneNode(self, visited);
        return .{
            .read = visited,
            .value = value_read,
            .write = write_read,
            .references = .{ .source = visited, .value_read = value_read, .write_read = write_read },
        };
    }

    const identity = try reserveTrackedTempIdentity(self, span);
    const temp_span = identity.span;
    const temp_lhs = try makeTempVarRef(self, temp_span, span);
    const assign = try self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = span,
        .data = .{ .binary = .{
            .left = temp_lhs,
            .right = visited,
            .flags = @backingInt(token_mod.Kind.eq),
        } },
    });
    const value_ref = try makeTempVarRef(self, temp_span, span);
    const write_ref = try makeTempVarRef(self, temp_span, span);
    if (identity.symbol_id) |symbol_id|
        try self.addSyntheticRefInScope(temp_lhs, symbol_id, identity.reference_scope, .{ .write = true });
    return .{
        // 합성 paren 제거(#4042 PR8): assign 을 직접 둔다 — 첫 사용 자리(member object/
        // binary-left 등)의 precedence 가 `(temp = value)` 괄호를 재유도한다.
        .read = assign,
        .value = value_ref,
        .write = write_ref,
        .temp = .{
            .identity = identity,
            .first_write = temp_lhs,
            .value_read = value_ref,
            .write_read = write_ref,
        },
    };
}

fn makeStaticPropRef(self: anytype, old_prop: NodeIndex) !SingleEvalExpr {
    const prop = try self.visitNode(old_prop);
    return .{
        .read = prop,
        .value = try cloneNode(self, prop),
        .write = try cloneNode(self, prop),
    };
}

/// AST 노드를 복제하고 symbol_id 도 전파한다.
/// rename 대상이 되는 identifier reference 등을 안전하게 두 번 사용해야 할 때 쓴다.
pub fn cloneNode(self: anytype, idx: NodeIndex) !NodeIndex {
    const cloned = try self.ast.addNode(self.ast.getNode(idx));
    try self.copySymbolId(idx, cloned);
    return cloned;
}

/// `import * as ns` is an object that never changes.
pub fn isNamespaceImport(self: anytype, index: NodeIndex) bool {
    const flags = importFlags(self, index) orelse return false;
    return flags.is_namespace_import;
}

/// Gives a read of an imported name as a value a node of its own. In `ns.f(await x)` and `ns?.f`
/// the member expression of the source still holds the first one, and a namespace that is read
/// only as the object of members gets no object in a bundle.
pub fn detachImport(self: anytype, value: NodeIndex) !NodeIndex {
    if (@backingInt(value) >= self.parser_node_count or importFlags(self, value) == null) return value;
    const copy = try cloneNode(self, value);
    return if (try self.replaceUserReferenceWithCopy(value, copy)) copy else value;
}

fn importFlags(self: anytype, index: NodeIndex) ?symbol_mod.DeclFlags {
    if (index.isNone() or !isSimpleIdentifier(self, index)) return null;
    const id = self.getSymbolIdAt(index) orelse return null;
    if (id >= self.symbols.len or !self.symbols[id].decl_flags.is_import) return null;
    return self.symbols[id].decl_flags;
}

/// 임시 변수에 값을 묶어두고, 그 후 같은 값을 참조 가능한 ref 를 만들 수 있게 한다.
/// `span` 은 `makeTempVarRef(self, span, ...)` 로 추가 ref 생성 시 그대로 넘긴다.
/// `paren_assign` 은 첫 사용 자리에 그대로 두면 된다 — `(temp = value)` 형태.
pub const TempCapture = struct {
    span: Span,
    paren_assign: NodeIndex,
    symbol_id: ?symbol_mod.SymbolId = null,
    reference_scope: ScopeId = .none,
    /// Exact allocator slot that produced this capture, when it has one.
    temp_counter_index: ?u32 = null,
    /// Stable producer identity that survives counter restoration and reuse.
    temp_producer_id: ?u64 = null,
};

/// Reserve a generated temp identity before its first reference is emitted.
/// Use this when a lowering has several consumers instead of one capture
/// assignment; the allocator slot keeps the eventual hoisted var on this ID.
pub const NativeParameterThisCapture = struct {
    identity: TempIdentityCapture,
    frame: u32,
    needs_this_before: bool,
};

/// A direct anonymous arrow value in a native parameter's object property.
/// If the arrow needs a capture factory, the factory call would otherwise
/// erase the property's NamedEvaluation name.
pub const NativeParameterPropertyCaptureContext = struct {
    source: NodeIndex,
    static_name: ?Span,
    computed_key: bool,
    capture_created: bool = false,
};

pub const TempIdentityCapture = struct {
    span: Span,
    symbol_id: ?symbol_mod.SymbolId = null,
    reference_scope: ScopeId = .none,
    /// Exact var owner selected by the producer. This can differ from the
    /// lexical scope of its references when a state-machine callback is still
    /// being assembled.
    owner_scope: ScopeId = .none,
    /// Stable allocator identity for deferred references whose output binding
    /// is not known when this handle is created.
    temp_producer_id: ?u64 = null,
};

/// Keep a deferred reference attached to the allocator producer carried by
/// its reservation. Deferred identity handles must never recover this link
/// from a generated name or source span.
pub fn trackDeferredTempIdentityReference(
    self: anytype,
    capture: TempIdentityCapture,
    node: NodeIndex,
    scope: ScopeId,
    flags: @import("../semantic/mod.zig").ReferenceFlags,
) !void {
    if (!self.semantic_edit_enabled) return;
    const producer_id = capture.temp_producer_id orelse
        return giveUp(self, "deferred temp identity has no stable producer ID", .{});
    try self.trackCapturedTempReference(producer_id, capture.span, node, scope, flags);
}

pub fn reserveTrackedTempIdentity(self: anytype, declaration_span: Span) !TempIdentityCapture {
    const temp_span = try makeTempVarSpan(self);
    const counter_index = self.temp_var_counter - 1;
    const identity = try self.reserveSyntheticTempIdentityForReference(
        temp_span,
        declaration_span,
        self.current_scope,
    );
    if (identity) |exact| {
        try self.temp_symbol_ids_by_counter.put(self.allocator, counter_index, @backingInt(exact.symbol_id));
        try self.recordTempProducerSymbolId(self.temp_producer_id_by_counter.get(counter_index), exact.symbol_id);
    }
    return .{
        .span = temp_span,
        .symbol_id = if (identity) |exact| exact.symbol_id else null,
        .reference_scope = if (identity) |exact| exact.reference_scope else .none,
        .owner_scope = if (identity) |exact| exact.reference_scope else .none,
        .temp_producer_id = self.temp_producer_id_by_counter.get(counter_index),
    };
}

/// Reserve an assignment temp against a known final var owner while retaining
/// the source lexical scope for references emitted during state-machine
/// collection. The exact producer ID then travels through the counter slot to
/// the callback binding and is relocated with its references after assembly.
pub fn reserveTrackedTempIdentityInOutputScope(
    self: anytype,
    declaration_span: Span,
    output_scope: ScopeId,
    reference_scope: ScopeId,
) !TempIdentityCapture {
    const temp_span = try makeTempVarSpan(self);
    const counter_index = self.temp_var_counter - 1;
    if (!self.semantic_edit_enabled) return .{
        .span = temp_span,
        .owner_scope = output_scope,
        .temp_producer_id = self.temp_producer_id_by_counter.get(counter_index),
    };
    if (output_scope.isNone() or reference_scope.isNone())
        return giveUp(self, "state-machine temp producer has no exact owner or reference scope", .{});
    const symbol_id = (try self.reserveSyntheticTempSymbolInScope(
        temp_span,
        declaration_span,
        output_scope,
    )) orelse return giveUp(self, "state-machine temp producer did not reserve a SymbolId", .{});
    try self.temp_symbol_ids_by_counter.put(self.allocator, counter_index, @backingInt(symbol_id));
    try self.recordTempProducerSymbolId(self.temp_producer_id_by_counter.get(counter_index), symbol_id);
    return .{
        .span = temp_span,
        .symbol_id = symbol_id,
        .reference_scope = reference_scope,
        .owner_scope = output_scope,
        .temp_producer_id = self.temp_producer_id_by_counter.get(counter_index),
    };
}

pub fn captureToTemp(self: anytype, value: NodeIndex, span: Span) !TempCapture {
    const temp_span = try makeTempVarSpan(self);
    const counter_index = self.temp_var_counter - 1;
    const temp_lhs = try makeTempVarRef(self, temp_span, span);
    const assign = try makeAssignExpr(self, temp_lhs, value, span, @backingInt(token_mod.Kind.eq));
    return .{
        .span = temp_span,
        // 합성 paren 제거(#4042 PR8): bare assign — 첫 사용 자리의 precedence 가 괄호 재유도.
        .paren_assign = assign,
        .temp_counter_index = counter_index,
        .temp_producer_id = self.temp_producer_id_by_counter.get(counter_index),
    };
}

/// Capture a value in a temp whose semantic output scope is already known.
/// Reserve its SymbolId before creating the assignment reference, attach that
/// reference directly, and retain the ID by allocator slot for the later var
/// hoist. Deferred owners keep the existing pending-reference handoff.
pub fn captureToTempWithIdentity(self: anytype, value: NodeIndex, span: Span) !TempCapture {
    const temp_span = try makeTempVarSpan(self);
    const counter_index = self.temp_var_counter - 1;
    const temp_producer_id = self.temp_producer_id_by_counter.get(counter_index) orelse
        return giveUp(self, "captured temp has no stable producer identity", .{});
    const identity = try self.reserveSyntheticTempIdentityForReference(
        temp_span,
        span,
        self.current_scope,
    );
    const temp_lhs = try makeTempVarRef(self, temp_span, span);
    const assign = try makeAssignExpr(self, temp_lhs, value, span, @backingInt(token_mod.Kind.eq));
    if (identity) |exact| {
        try self.addSyntheticRefInScope(temp_lhs, exact.symbol_id, exact.reference_scope, .{ .write = true });
        try self.temp_symbol_ids_by_counter.put(self.allocator, counter_index, @backingInt(exact.symbol_id));
        const producer = try self.temp_symbols_by_producer_id.getOrPut(self.allocator, temp_producer_id);
        if (producer.found_existing and producer.value_ptr.* != @backingInt(exact.symbol_id))
            return giveUp(self, "captured temp producer changed its exact SymbolId", .{});
        producer.value_ptr.* = @backingInt(exact.symbol_id);
    }
    return .{
        .span = temp_span,
        .paren_assign = assign,
        .symbol_id = if (identity) |exact| exact.symbol_id else null,
        .reference_scope = if (identity) |exact| exact.reference_scope else .none,
        .temp_counter_index = counter_index,
        .temp_producer_id = temp_producer_id,
    };
}

/// Use when a lowering creates a temp whose references will not be revisited by
/// the transformer. Known owners retain the producer ID; deferred owners keep
/// the pending-reference handoff. Callers that manage references themselves
/// can continue to use captureToTemp.
pub fn captureToTrackedTemp(self: anytype, value: NodeIndex, span: Span) !TempCapture {
    const captured = try captureToTempWithIdentity(self, value, span);
    if (captured.symbol_id == null) {
        const assignment = self.ast.getNode(captured.paren_assign);
        const producer_id = captured.temp_producer_id orelse
            return giveUp(self, "captured temp has no stable producer identity", .{});
        try self.trackCapturedTempReference(producer_id, captured.span, assignment.data.binary.left, self.current_scope, .{ .write = true });
    }
    return captured;
}

/// A receiver a lowering reads more than once (`__classPrivateMethodGet(o, …)
/// .call(o)`): `this` is repeated, anything else runs once into a temp
/// (`(_a = f(), …_a…)`), so it is neither re-evaluated nor one AST node with
/// two parents (#5726).
pub const OnceReceiver = struct {
    temp: ?TempCapture,

    pub fn init(self: anytype, receiver: NodeIndex, span: Span) !OnceReceiver {
        if (self.ast.getNode(receiver).tag == .this_expression) return .{ .temp = null };
        return .{ .temp = try captureToTrackedTemp(self, receiver, span) };
    }

    pub fn use(receiver: OnceReceiver, self: anytype, span: Span) !NodeIndex {
        const temp = receiver.temp orelse return makeThisExpr(self, span);
        return makeCapturedTempRef(self, temp, span, .{ .read = true });
    }

    /// `(_a = receiver, expr)`: the capture runs before every use.
    pub fn wrap(receiver: OnceReceiver, self: anytype, expr: NodeIndex, span: Span) !NodeIndex {
        const temp = receiver.temp orelse return expr;
        return self.ast.addNode(.{
            .tag = .sequence_expression,
            .span = span,
            .data = .{ .list = try self.ast.addNodeList(&.{ temp.paren_assign, expr }) },
        });
    }
};

/// Create another reference from the producer-owned temp handle. Known owners
/// use the exact SymbolId captured at creation; deferred owners keep the
/// producer ID until their binding scope becomes available.
pub fn makeCapturedTempRef(
    self: anytype,
    capture: TempCapture,
    node_span: Span,
    flags: @import("../semantic/mod.zig").ReferenceFlags,
) !NodeIndex {
    const ref = try makeTempVarRef(self, capture.span, node_span);
    if (capture.symbol_id) |symbol_id| {
        if (capture.reference_scope.isNone())
            return giveUp(self, "captured temp SymbolId has no reference scope", .{});
        try self.addSyntheticRefInScope(ref, symbol_id, capture.reference_scope, flags);
    } else {
        if (capture.temp_producer_id) |producer_id| {
            try self.trackCapturedTempReference(producer_id, capture.span, ref, self.current_scope, flags);
        } else if (self.semantic_edit_enabled) {
            return giveUp(self, "captured temp reference has no stable producer identity", .{});
        }
    }
    return ref;
}

/// Create a read/write from a temp reservation without looking up its generated
/// spelling again. Deferred owners retain the allocator producer ID.
pub fn makeTempRefFromIdentity(
    self: anytype,
    capture: TempIdentityCapture,
    node_span: Span,
    flags: @import("../semantic/mod.zig").ReferenceFlags,
) !NodeIndex {
    const ref = try makeTempVarRef(self, capture.span, node_span);
    if (capture.symbol_id) |symbol_id| {
        if (capture.reference_scope.isNone())
            return giveUp(self, "reserved temp SymbolId has no reference scope", .{});
        try self.addSyntheticRefInScope(ref, symbol_id, capture.reference_scope, flags);
    } else {
        try trackDeferredTempIdentityReference(self, capture, ref, self.current_scope, flags);
    }
    return ref;
}

/// `callee(receiver, ...args)` 호출 노드를 만든다 — 기존 args extra-list 를 ArrayList 로
/// 복사하지 않고 receiver 1 개만 prepend 해서 새 NodeList 를 만든다.
/// `args` 는 같은 `extra_data` 를 가리키므로 미리 capacity 를 확보한 뒤 append 한다.
pub fn makeCallExprPrepend(
    self: anytype,
    callee: NodeIndex,
    receiver: NodeIndex,
    args: NodeList,
    span: Span,
) !NodeIndex {
    const new_len: u32 = args.len + 1;
    const start: u32 = @intCast(self.ast.extra_data.items.len);
    try self.ast.extra_data.ensureUnusedCapacity(self.allocator, new_len);
    self.ast.extra_data.appendAssumeCapacity(@backingInt(receiver));
    var i: u32 = 0;
    while (i < args.len) : (i += 1) {
        self.ast.extra_data.appendAssumeCapacity(self.ast.extra_data.items[args.start + i]);
    }
    const call_extra = try self.ast.addExtras(&.{ @backingInt(callee), start, new_len, 0 });
    return self.ast.addNode(.{
        .tag = .call_expression,
        .span = span,
        .data = .{ .extra = call_extra },
    });
}

fn makeMemberWithFlags(
    self: anytype,
    tag: ast_mod.Node.Tag,
    obj: NodeIndex,
    prop: NodeIndex,
    flags: u32,
    span: Span,
) !NodeIndex {
    const extra = try self.ast.addExtras(&.{ @backingInt(obj), @backingInt(prop), flags });
    return self.ast.addNode(.{ .tag = tag, .span = span, .data = .{ .extra = extra } });
}

/// u32 값으로 numeric_literal 노드 생성.
pub fn makeNumericLiteral(self: anytype, value: u32) !NodeIndex {
    var buf: [16]u8 = undefined;
    const str = std.fmt.bufPrint(&buf, "{d}", .{value}) catch "0";
    const num_span = try self.ast.addString(str);
    return self.ast.addNode(.{
        .tag = .numeric_literal,
        .span = num_span,
        .data = .{ .none = 0 },
    });
}

/// Object.defineProperty 두번째 인자 (key) 생성: computed_property_key 면 inner 를 visit,
/// 아니면 식별자/literal span 을 `"name"` 으로 감싼 string_literal. class accessor + object
/// literal computed accessor 양쪽에서 공용 (#1524).
pub fn buildDefinePropertyKeyArg(self: anytype, key_idx: NodeIndex) !NodeIndex {
    const key_node = self.ast.getNode(key_idx);
    if (key_node.tag == .computed_property_key) {
        return self.visitNode(key_node.data.unary.operand);
    }
    if (key_node.tag == .string_literal) {
        // string literal key 는 이미 quote 포함이라 buildQuotedKeyLiteral 로 감싸면 이중 quote.
        // visitNode 경로가 quote 보존 + unicode_brace_escape 같은 ES5 lower 까지 동시 처리.
        return self.visitNode(key_idx);
    }
    if (key_node.tag == .numeric_literal or key_node.tag == .bigint_literal) {
        // #4241: numeric/bigint key 는 노드 그대로 — defineProperty(proto, 1e3, …)
        // 가 ToPropertyKey 로 "1000"/"10" 정규화. 따옴표로 감싸면 "1e3"/"10n" ≠
        // "1000"/"10" (silent 오동작) 이고, data 가 `.none` variant 라 위험.
        return self.ast.addNode(.{
            .tag = key_node.tag,
            .span = key_node.span,
            .data = key_node.data,
        });
    }
    return buildQuotedKeyLiteral(self, key_node.span);
}

/// 식별자/numeric/string literal key node 의 span 을 `"name"` 형태 string_literal 로 감쌈.
/// heap alloc 경유로 긴 key name truncation 회피. (#1510 item4)
pub fn buildQuotedKeyLiteral(self: anytype, key_span: Span) !NodeIndex {
    const key_text_raw = self.ast.getText(key_span);
    // #4229: 합성 노드는 visit 미경유라 identifier 의 \u{...} brace escape 가
    // es5 산출물에 잔존(ES2015 문법 SyntaxError) — #4214 동형으로 직접 lowering.
    const unicode_escape_lower = @import("unicode_escape_lower.zig");
    const lowered: ?[]u8 = if (self.options.unsupported.unicode_brace_escape)
        try unicode_escape_lower.lowerContent(self.allocator, key_text_raw)
    else
        null;
    defer if (lowered) |l| self.allocator.free(l);
    const key_text = lowered orelse key_text_raw;
    const quoted = try self.allocator.alloc(u8, key_text.len + 2);
    defer self.allocator.free(quoted);
    quoted[0] = '"';
    @memcpy(quoted[1 .. 1 + key_text.len], key_text);
    quoted[1 + key_text.len] = '"';
    const quoted_span = try self.ast.addString(quoted);
    return self.ast.addNode(.{
        .tag = .string_literal,
        .span = quoted_span,
        .data = .{ .string_ref = quoted_span },
    });
}

/// `Object.defineProperty(target, key_arg, descriptor)` call_expression 생성.
/// obj_span / dp_span 은 caller 가 pre-cache — hot loop 에서 addString 반복 방지.
pub fn buildObjectDefinePropertyCall(
    self: anytype,
    obj_span: Span,
    dp_span: Span,
    target: NodeIndex,
    key_arg: NodeIndex,
    descriptor: NodeIndex,
    span: Span,
) !NodeIndex {
    const obj_ref = try makeGlobalRefFromSpan(self, obj_span);
    const dp_prop = try makePropertyNameFromSpan(self, dp_span);
    const callee = try makeStaticMember(self, obj_ref, dp_prop, span);
    return makeCallExpr(self, callee, &.{ target, key_arg, descriptor }, span);
}

/// 문자열 리터럴 노드를 새 AST에 생성. text는 따옴표 포함 (예: "\"hello\"").
pub fn buildStringNode(self: anytype, text: []const u8, _: Span) !NodeIndex {
    const str_span = try self.ast.addString(text);
    return self.ast.addNode(.{
        .tag = .string_literal,
        .span = str_span,
        .data = .{ .string_ref = str_span },
    });
}

/// `base == null` 노드를 새 AST에 생성.
pub fn makeEqNull(self: anytype, base: NodeIndex, span: Span) !NodeIndex {
    return makeNullCompare(self, base, span, .eq2);
}

/// `base != null` 노드를 새 AST에 생성.
pub fn makeNeqNull(self: anytype, base: NodeIndex, span: Span) !NodeIndex {
    return makeNullCompare(self, base, span, .neq);
}

/// `null` 리터럴 노드.
pub fn makeNullLiteral(self: anytype) !NodeIndex {
    const null_span = try self.ast.addString("null");
    return self.ast.addNode(.{
        .tag = .null_literal,
        .span = null_span,
        .data = .{ .none = 0 },
    });
}

fn makeNullCompare(self: anytype, base: NodeIndex, span: Span, op: token_mod.Kind) !NodeIndex {
    const null_node = try makeNullLiteral(self);
    return self.ast.addNode(.{
        .tag = .binary_expression,
        .span = span,
        .data = .{ .binary = .{
            .left = base,
            .right = null_node,
            .flags = @backingInt(op),
        } },
    });
}

/// Whether an operand can never be a BigInt. `Math.pow` then computes `**`, and
/// a BigInt on the other side is a TypeError in both.
fn isNeverBigInt(self: anytype, operand: NodeIndex) bool {
    var index = operand;
    while (!index.isNone()) {
        const node = self.ast.getNode(index);
        switch (node.tag) {
            .numeric_literal, .string_literal, .boolean_literal, .null_literal, .template_literal => return true,
            .parenthesized_expression => index = node.data.unary.operand,
            .unary_expression => switch (@as(token_mod.Kind, @fromBackingInt(@as(u8, @truncate(self.ast.readExtra(node.data.extra, 1)))))) {
                .plus, .bang, .kw_typeof, .kw_void, .kw_delete => return true,
                .minus, .tilde => index = self.ast.readExtraNode(node.data.extra, 0),
                else => return false,
            },
            // A lowered `x ** 2` inside a larger power.
            .call_expression => {
                const callee = self.ast.readExtraNode(node.data.extra, 0);
                if (callee.isNone() or self.ast.getNode(callee).tag != .static_member_expression) return false;
                const object = self.ast.readExtraNode(self.ast.getNode(callee).data.extra, 0);
                const member = self.ast.readExtraNode(self.ast.getNode(callee).data.extra, 1);
                return self.ast.getNode(object).tag == .identifier_reference and self.getSymbolIdAt(object) == null and
                    std.mem.eql(u8, self.ast.getText(self.ast.getNode(object).data.string_ref), "Math") and
                    std.mem.eql(u8, self.ast.getText(self.ast.getNode(member).data.string_ref), "pow");
            },
            else => return false,
        }
    }
    return false;
}

/// `**` lowering을 위한 `Math.pow(left, right)` 호출을 생성한다. BigInt 일 수 있으면
/// `__pow(Math, left, right)` 를 부르고, 동적 스코프에서 안전하지 않으면 방문된 피연산자로
/// 원래 연산자를 보존한다. `**` lowering(es2016) 및 `**=` private field compound 경로에서 공용.
pub fn makeMathPowCall(self: anytype, left: NodeIndex, right: NodeIndex, span: Span) !NodeIndex {
    if (rootBlocksNameMangling(self)) {
        // Any helper binding emitted for this lowering becomes observable to direct
        // eval, and a free Math reference can resolve to a source binding. Preserve
        // the original operator instead of changing either dynamic-scope behavior.
        self.used_unsupported_exponentiation = true;
        return self.ast.addNode(.{
            .tag = .binary_expression,
            .span = span,
            .data = .{ .binary = .{
                .left = left,
                .right = right,
                .flags = @backingInt(token_mod.Kind.star2),
            } },
        });
    }
    const math_ref = try makeGlobalRef(self, "Math");
    if (!isNeverBigInt(self, left) and !isNeverBigInt(self, right)) {
        self.runtime_helpers.pow = true;
        return makeCallExpr(self, try makeRuntimeHelperRef(self, "__pow"), &.{ math_ref, left, right }, span);
    }
    const pow_ref = try makePropertyName(self, "pow");
    const callee = try makeStaticMember(self, math_ref, pow_ref, span);
    const args = try self.ast.addNodeList(&.{ left, right });
    const call_extra = try self.ast.addExtras(&.{
        @backingInt(callee), args.start, args.len, 0,
    });
    return self.ast.addNode(.{
        .tag = .call_expression,
        .span = span,
        .data = .{ .extra = call_extra },
    });
}

fn rootBlocksNameMangling(self: anytype) bool {
    const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
    return scopes.len > 0 and scopes[0].blocksMangling();
}

/// boolean literal 노드 생성. codegen(node_dispatch) 와 DCE 가 boolean_literal
/// 을 `.data` flag 가 아니라 **span 텍스트**로 읽으므로, span 은 반드시 실제
/// "true"/"false" 문자열을 가리켜야 한다 (addString). 이 footgun 을 호출처에
/// 노출하지 않도록 여기서 addString 까지 묶는다.
pub fn makeBoolLiteral(self: anytype, val: bool) !NodeIndex {
    const s = try self.ast.addString(if (val) "true" else "false");
    return self.ast.addNode(.{
        .tag = .boolean_literal,
        .span = s,
        .data = .{ .none = if (val) 1 else 0 },
    });
}

/// 변환기가 만든 합성 바인딩 — `_a`, `_this`, `_loop`, 헬퍼 매개변수. 사용자 심볼이 없다 (#4760).
/// 사용자 변수 바인딩을 다시 만들 때는 `makeUserBinding`(심볼 전달)을 쓴다.
pub fn makeSyntheticBinding(self: anytype, name_span: Span) !NodeIndex {
    return markSynthetic(self, try makeBindingIdentifier(self, try resolveSyntheticSpan(self, name_span)));
}

/// `makeSyntheticRef` 계열의 노드 위치 지정판 — 이름(`name_span`)과 다른 소스 위치(`node_span`)를
/// 노드에 달아야 할 때(소스맵 위치 보존). 이름만 다른 위치를 가리키고 의미는 같다.
pub fn makeSyntheticRefAt(self: anytype, name_span: Span, node_span: Span) !NodeIndex {
    return markSynthetic(self, try identifierRefNode(self, try resolveSyntheticSpan(self, name_span), node_span));
}

/// Create a reference at a source location using a spelling that was already
/// resolved and reserved by the synthetic-name allocator.
pub fn makeExactSyntheticRefAt(self: anytype, name_span: Span, node_span: Span) !NodeIndex {
    return markSynthetic(self, try identifierRefNode(self, name_span, node_span));
}

pub fn makeGlobalRefAt(self: anytype, name_span: Span, node_span: Span) !NodeIndex {
    const node = try identifierRefNode(self, name_span, node_span);
    try self.markExplicitGlobalReference(node);
    return node;
}

pub fn makePropertyNameAt(self: anytype, name_span: Span, node_span: Span) !NodeIndex {
    return identifierRefNode(self, name_span, node_span);
}

/// JSX 속성 이름(`_css0={…}` 의 `_css0`) — 변수가 아니다.
pub fn makeJsxAttributeName(self: anytype, name_span: Span) !NodeIndex {
    return jsxIdentifierNode(self, name_span);
}

/// 변환기가 만든 **합성 컴포넌트 변수**를 가리키는 JSX 태그. 바인딩과 같은 이름이 되도록
/// `resolveSyntheticName` 을 거친다. (사용자 컴포넌트를 가리키는 태그는 원본 노드를 옮긴다.)
pub fn makeSyntheticJsxTag(self: anytype, name_span: Span) !NodeIndex {
    return markSynthetic(self, try jsxIdentifierNode(self, try resolveSyntheticSpan(self, name_span)));
}

fn jsxIdentifierNode(self: anytype, name_span: Span) !NodeIndex {
    return self.ast.addNode(.{
        .tag = .jsx_identifier,
        .span = name_span,
        .data = .{ .string_ref = name_span },
    });
}

/// identifier_reference 노드 한 개. 위의 분류된 생성 함수만 부른다 — 트랜스포머의 다른 곳에서
/// 이 태그로 노드를 직접 만들면 CI 감사(`scripts/audit-identifier-constructors.mjs`)가 막는다.
pub fn identifierRefNode(self: anytype, name_span: Span, node_span: Span) !NodeIndex {
    return self.ast.addNode(.{
        .tag = .identifier_reference,
        .span = node_span,
        .data = .{ .string_ref = name_span },
    });
}

/// binding_identifier 노드 생성 (변수 바인딩용).
/// span은 이미 addString된 이름 span.
pub fn makeBindingIdentifier(self: anytype, name_span: Span) !NodeIndex {
    return self.ast.addNode(.{
        .tag = .binding_identifier,
        .span = name_span,
        .data = .{ .string_ref = name_span },
    });
}

/// variable_declarator 노드 생성 (binding + optional init).
/// extra = [binding, type_annotation(none), init]
pub fn makeDeclarator(self: anytype, binding: NodeIndex, init: NodeIndex, span: Span) !NodeIndex {
    const de = try self.ast.addExtras(&.{
        @backingInt(binding), @backingInt(NodeIndex.none), @backingInt(init),
    });
    return self.ast.addNode(.{
        .tag = .variable_declarator,
        .span = span,
        .data = .{ .extra = de },
    });
}

/// variable_declaration 노드 생성 (var/let/const/using/await_using 키워드, declarators 배열).
pub fn makeVarDeclaration(self: anytype, declarators: []const NodeIndex, kind: VariableDeclarationKind, span: Span) !NodeIndex {
    const decl_list = try self.ast.addNodeList(declarators);
    const var_extra = try self.ast.addExtras(&.{ @backingInt(kind), decl_list.start, decl_list.len });
    return self.ast.addNode(.{
        .tag = .variable_declaration,
        .span = span,
        .data = .{ .extra = var_extra },
    });
}

/// expression을 expression_statement로 감싸기.
pub fn makeExprStmt(self: anytype, expr: NodeIndex, span: Span) !NodeIndex {
    return self.ast.addNode(.{
        .tag = .expression_statement,
        .span = span,
        .data = .{ .unary = .{ .operand = expr, .flags = 0 } },
    });
}

/// `this` keyword expression 노드 생성.
pub fn makeThisExpr(self: anytype, span: Span) !NodeIndex {
    return self.ast.addNode(.{
        .tag = .this_expression,
        .span = span,
        .data = .{ .none = 0 },
    });
}

/// `this.constructor` static member expression 노드 생성. ES2015 class lowering
/// 의 `new.target` 평가식 (`lowerNewTarget`) 과 ES5 derived constructor 의
/// `_newTarget` 캡쳐(`buildDefaultSuperConstructor`/`postProcessDerivedConstructorBody`)
/// 양쪽 공용.
pub fn makeThisDotConstructor(self: anytype, span: Span) !NodeIndex {
    const this_node = try makeThisExpr(self, span);
    const ctor_ref = try makePropertyName(self, "constructor");
    return makeStaticMember(self, this_node, ctor_ref, span);
}

/// `left <op>= right` assignment expression 노드 생성. `flags` 는 op kind
/// (`Kind.eq` = `=`, `Kind.plus_eq` = `+=`, ...). 0 = transformer-synthesized plain `=`.
pub fn makeAssignExpr(self: anytype, left: NodeIndex, right: NodeIndex, span: Span, flags: u16) !NodeIndex {
    return self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = span,
        .data = .{ .binary = .{ .left = left, .right = right, .flags = flags } },
    });
}

/// `left <op>= right;` assignment statement 노드 생성 (assignment_expression + expression_statement).
pub fn makeAssignStmt(self: anytype, left: NodeIndex, right: NodeIndex, span: Span, flags: u16) !NodeIndex {
    const expr = try makeAssignExpr(self, left, right, span, flags);
    return makeExprStmt(self, expr, span);
}

/// `!operand` unary expression 노드 생성.
pub fn makeUnaryNot(self: anytype, operand: NodeIndex, span: Span) !NodeIndex {
    const extra = try self.ast.addExtras(&.{
        @backingInt(operand),
        @backingInt(token_mod.Kind.bang),
    });
    return self.ast.addNode(.{
        .tag = .unary_expression,
        .span = span,
        .data = .{ .extra = extra },
    });
}

/// `await <operand>` 표현식 노드 생성. flags 는 항상 0 — await 는 yield 와 달리 delegate 형태가
/// 없음. yield* 같은 변형이 await 측에는 존재하지 않아 시그니처에서 flags 를 노출하지 않는다.
pub fn makeAwaitExpression(self: anytype, operand: NodeIndex, span: Span) !NodeIndex {
    return self.ast.addNode(.{
        .tag = .await_expression,
        .span = span,
        .data = .{ .unary = .{ .operand = operand, .flags = 0 } },
    });
}

/// `yield <operand>` 표현식 노드 생성 (delegate 아닌 일반 yield). flags bit 0 = yield* delegate
/// 인데 현 호출자들 모두 flags=0 이라 인자에서 제외. delegate 가 필요해지면 별도 헬퍼 추가.
pub fn makeYieldExpression(self: anytype, operand: NodeIndex, span: Span) !NodeIndex {
    return self.ast.addNode(.{
        .tag = .yield_expression,
        .span = span,
        .data = .{ .unary = .{ .operand = operand, .flags = 0 } },
    });
}

/// for-of / for-await-of 의 left 를 loop body 에 prepend 할 statement 로 변환.
///
/// - `variable_declaration` (const/let/var) → `var <binding> = elem;` (kind 는 항상 `.var` 로 강등)
///   TDZ 의미는 잃지만 for-of / for-await head 가 TDZ 를 기대하는 경우는 실전에 없음.
/// - Destructuring pattern (`[a, b]` / `{a, b}`) → 임시 변수 + element/prop 접근 declarator 로 전개.
///   `var [a, b] = elem` 이 ES5 `var` 에서 문법 오류이므로 `var _t = elem, a = _t[0], b = _t[1]` 형태로 전개.
/// - `array_assignment_target` / `object_assignment_target` → `lowerDestructuringAssignment` 로 sequence expr 생성 후 expression_statement 로 감쌈.
/// - 그 외 (단순 identifier 등) → `<left> = elem;` expression_statement.
///
/// 그래머상 불가능한 방어 케이스 (left=none, list_len=0, first 가 declarator 가 아님 등) 에서도
/// 항상 유효한 statement 를 반환 (`elem;`).
pub fn buildForOfLoopVarAssign(self: anytype, left: NodeIndex, elem: NodeIndex, span: Span) !NodeIndex {
    if (left.isNone()) return makeExprStmt(self, elem, span);
    const left_node = self.ast.getNode(left);

    if (left_node.tag == .variable_declaration) {
        const le = left_node.data.extra;
        const list_start = self.readU32(le, 1);
        const list_len = self.readU32(le, 2);
        if (list_len == 0) return makeExprStmt(self, elem, span);

        const first_decl_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[list_start]));
        const first_decl = self.ast.getNode(first_decl_idx);
        if (first_decl.tag != .variable_declarator) return makeExprStmt(self, elem, span);

        const binding_idx: NodeIndex = self.readNodeIdx(first_decl.data.extra, 0);
        if (binding_idx.isNone()) return makeExprStmt(self, elem, span);
        const binding_node = self.ast.getNode(binding_idx);

        // 타겟이 `let`/`const` 를 알면 원래 종류를 그대로 쓴다 (#4722). 루프 본문 블록 안의
        // lexical 선언은 **반복마다 새 바인딩**이라, 본문의 클로저가 각 반복 값을 캡처한다.
        // `var` 로 내리면 바인딩이 하나로 합쳐져 클로저가 전부 마지막 값을 본다
        // (for-await 는 es2015~es2017 에서도 이 헬퍼로 낮아진다). 이 경우 구조분해도
        // 네이티브라 패턴을 그대로 둔다. `let`/`const` 를 모르는 타겟(es5)은 아래 기존 경로.
        const orig_kind = self.ast.variableDeclarationKind(left_node);
        if (!self.options.unsupported.block_scoping and orig_kind.isLexical()) {
            const new_binding = try self.visitNode(binding_idx);
            const declarator = try makeDeclarator(self, new_binding, elem, span);
            return makeVarDeclaration(self, &.{declarator}, orig_kind, span);
        }

        if (binding_node.tag == .array_pattern or binding_node.tag == .object_pattern) {
            // Destructuring pattern — 임시 변수 _t 도입 후 패턴을 declarator 로 전개
            const temp_span = try makeTempVarSpan(self);
            const temp_counter_index = self.temp_var_counter - 1;
            const temp_producer_id = self.temp_producer_id_by_counter.get(temp_counter_index) orelse
                return giveUp(self, "for-of destructuring temp has no allocator producer ID", .{});
            const temp = try self.createSyntheticTempBinding(
                temp_span,
                span,
                if (self.current_scope.isNone()) null else self.current_scope,
            );
            if (self.semantic_edit_enabled and !self.current_scope.isNone() and temp.symbol_id == null)
                return giveUp(self, "known-owner for-of destructuring temp did not receive a SymbolId", .{});
            const temp_identity = TempIdentityCapture{
                .span = temp.name_span,
                .symbol_id = temp.symbol_id,
                .reference_scope = if (temp.symbol_id != null) self.current_scope else .none,
                .temp_producer_id = temp_producer_id,
            };
            const es2015_destruct = @import("es2015_destructuring.zig").ES2015Destructuring(@TypeOf(self.*));
            const temp_init = if (binding_node.tag == .array_pattern)
                try es2015_destruct.buildArrayRead(self, elem, binding_node, span)
            else
                elem;
            const temp_decl = try makeDeclarator(self, temp.node, temp_init, span);

            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);
            try self.scratch.append(self.allocator, temp_decl);

            try es2015_destruct.emitPatternDeclaratorsWithIdentity(self, binding_node, temp_identity, span, .@"var");
            if (temp.symbol_id == null)
                try self.bindSyntheticTempWithProducerIdentityInScope(
                    temp.node,
                    temp.name_span,
                    span,
                    .variable_var,
                    self.current_scope,
                    temp_producer_id,
                );

            return makeVarDeclaration(self, self.scratch.items[scratch_top..], .@"var", span);
        }

        const binding_name = try self.visitNode(binding_idx);
        const declarator = try makeDeclarator(self, binding_name, elem, span);
        return makeVarDeclaration(self, &.{declarator}, .@"var", span);
    } else if (left_node.tag == .array_assignment_target or left_node.tag == .object_assignment_target) {
        // Assignment destructuring: `for ([a,b] of ...)` → _t = elem; a = _t[0]; ...
        // 기존 lowerDestructuringAssignment 경로(sequence expression) 재사용.
        const assign = try self.ast.addNode(.{
            .tag = .assignment_expression,
            .span = span,
            .data = .{ .binary = .{ .left = left, .right = elem, .flags = 0 } },
        });
        const es2015_destruct = @import("es2015_destructuring.zig").ES2015Destructuring(@TypeOf(self.*));
        const lowered_seq = try es2015_destruct.lowerDestructuringAssignment(self, self.ast.getNode(assign), false);
        return makeExprStmt(self, lowered_seq, span);
    } else {
        const new_left = try self.visitNode(left);
        const assign = try self.ast.addNode(.{
            .tag = .assignment_expression,
            .span = span,
            .data = .{ .binary = .{ .left = new_left, .right = elem, .flags = 0 } },
        });
        return makeExprStmt(self, assign, span);
    }
}

// ============================================================
// Object spread lowering 공용 헬퍼
// ============================================================

/// Object.assign(arg0, arg1, ...) 호출 노드를 생성.
/// es2018, jsx_lowering 등에서 공용.
pub fn makeObjectAssignCall(self: anytype, args: []const NodeIndex, span: Span) !NodeIndex {
    const obj_ref = try makeGlobalRef(self, "Object");
    const assign_ref = try makePropertyName(self, "assign");
    const callee = try makeStaticMember(self, obj_ref, assign_ref, span);
    return makeCallExpr(self, callee, args, span);
}

/// Lower already-visited properties while completing each spread copy before
/// evaluating the next property group. A flat Object.assign argument list would
/// evaluate later values (including await operands) before copying earlier
/// spread getters. The first spread always copies into a fresh target, even
/// when its operand itself happens to be an object literal.
fn copySpreadValues(self: anytype, target: NodeIndex, source: NodeIndex, span: Span) !NodeIndex {
    self.spread_values_used = true;
    return makeCallExpr(self, try makeRuntimeHelperRef(self, "__spreadValues"), &.{ target, source }, span);
}

/// The same with the accessors and the prototype of `group`.
fn copyObjectPropertyGroup(self: anytype, target: NodeIndex, group: NodeIndex, span: Span) !NodeIndex {
    self.spread_props_used = true;
    return makeCallExpr(self, try makeRuntimeHelperRef(self, "__spreadProps"), &.{ target, group }, span);
}

/// Whether the property is more than a value: an accessor or `__proto__: value`.
fn definesMoreThanValue(self: anytype, property: Node) !bool {
    switch (property.tag) {
        .object_property => {
            if (property.data.binary.right.isNone()) return false;
            const name = try self.ast.directStaticKeyName(self.allocator, property.data.binary.left) orelse return false;
            defer self.allocator.free(name);
            return std.mem.eql(u8, name, "__proto__");
        },
        .method_definition => return self.readU32(property.data.extra, ast_mod.MethodExtra.flags) & (ast_mod.MethodFlags.is_getter | ast_mod.MethodFlags.is_setter) != 0,
        else => return true,
    }
}

const IdentityObjectGroupFinalizer = struct {
    pub fn finalize(_: @This(), _: anytype, group: NodeIndex) std.mem.Allocator.Error!NodeIndex {
        return group;
    }
};

pub fn lowerObjectSpreadProps(self: anytype, properties: []const NodeIndex, span: Span) !NodeIndex {
    return lowerObjectSpreadPropsWithFinalizer(self, properties, span, IdentityObjectGroupFinalizer{});
}

/// Complete each non-spread group through the caller's source-owned context.
/// Both ordinary and suspension lowering share this exact grouping/copy order.
pub fn lowerObjectSpreadPropsWithFinalizer(self: anytype, properties: []const NodeIndex, span: Span, finalizer: anytype) !NodeIndex {
    // Child builders can relocate scratch; retain indices rather than a slice
    // into the caller's live scratch frame.
    const owned_props = try self.allocator.dupe(NodeIndex, properties);
    defer self.allocator.free(owned_props);
    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);

    var result: NodeIndex = .none;
    for (owned_props) |prop_idx| {
        const prop = self.ast.getNode(prop_idx);
        const spreads = prop.tag == .spread_element;
        // After a spread, an accessor must meet what is defined before it. Collapsing
        // `x: 0, get x(){}` into one literal loses the intervening data definition that
        // clears an older setter (computed keys can alias in exactly the same way).
        const alone = !spreads and !result.isNone() and try definesMoreThanValue(self, prop);
        if (!spreads and !alone) {
            try self.scratch.append(self.allocator, prop_idx);
            continue;
        }

        if (self.scratch.items.len > scratch_top) {
            const literal = try makeObjectLiteral(self, self.scratch.items[scratch_top..], span);
            const group = try finalizer.finalize(self, literal);
            self.scratch.shrinkRetainingCapacity(scratch_top);
            result = if (result.isNone()) group else try copySpreadValues(self, result, group, span);
        }
        if (alone) {
            const group = try finalizer.finalize(self, try makeObjectLiteral(self, &.{prop_idx}, span));
            result = try copyObjectPropertyGroup(self, result, group, span);
            continue;
        }
        if (result.isNone()) result = try makeObjectLiteral(self, &.{}, span);
        result = try copySpreadValues(self, result, prop.data.unary.operand, span);
    }

    if (self.scratch.items.len > scratch_top) {
        const literal = try makeObjectLiteral(self, self.scratch.items[scratch_top..], span);
        const group = try finalizer.finalize(self, literal);
        result = if (result.isNone()) group else try copySpreadValues(self, result, group, span);
    }
    return if (result.isNone()) makeObjectLiteral(self, &.{}, span) else result;
}

/// 프로퍼티 배열로 object_expression 생성 (spread 없는 단순 객체).
fn makeObjectLiteral(self: anytype, props: []const NodeIndex, span: Span) !NodeIndex {
    const list = try self.ast.addNodeList(props);
    return self.ast.addNode(.{
        .tag = .object_expression,
        .span = span,
        .data = .{ .list = list },
    });
}

// ============================================================
// Private Method 공용 헬퍼
// ============================================================

/// Compare two private identifier spellings by their IdentifierName StringValue.
/// The `#` marker is part of the AST text but not part of the identifier value.
pub fn privateNamesEqual(a: []const u8, b: []const u8) bool {
    if (a.len < 2 or b.len < 2 or a[0] != '#' or b[0] != '#') return false;
    return Scanner.identifierNamesEqual(a[1..], b[1..]);
}

pub const PrivateMethodNames = struct {
    ws_name: []const u8,
    fn_name: []const u8,
};

/// Private field/method downlevel artifacts (`#x` -> `_x`) are emitted as
/// ordinary `var`/`function` bindings in the surrounding transform scope. They
/// must therefore avoid user bindings/references and artifacts emitted by
/// earlier class transforms. Babel's scope.generateUidIdentifier follows the
/// same invariant; without it, a class `#y` can shadow an existing `_y`
/// function used inside the constructor.
pub const PrivateNameAllocator = struct {
    allocator: std.mem.Allocator,
    /// Identifier StringValues, so escaped and unescaped spellings reserve the same name.
    reserved: std.StringHashMapUnmanaged(void) = .empty,
    method_weaksets: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// The names that the transformer gave to other generated bindings, see `initFor`.
    shared: ?struct {
        taken: *std.StringHashMapUnmanaged(void),
        map: std.mem.Allocator,
        text: std.mem.Allocator,
        ast: *const ast_mod.Ast,
        /// Variables for the keys of a class are made between its private names.
        temps: *const std.ArrayList(Span),
        first_temp: usize,
    } = null,

    /// The names also stay clear of generated bindings that follow: `#loop` is stored in
    /// `_loop`, which is the name of an extracted loop body as well.
    pub fn initFor(transformer: anytype) !PrivateNameAllocator {
        var self = try init(transformer.allocator, transformer.ast);
        if (transformer.name_arena == null) transformer.name_arena = std.heap.ArenaAllocator.init(transformer.allocator);
        self.shared = .{
            .taken = &transformer.synthetic_taken,
            .map = transformer.allocator,
            .text = transformer.name_arena.?.allocator(),
            .ast = transformer.ast,
            .temps = &transformer.generated_temp_spans,
            .first_temp = transformer.generated_temp_spans.items.len,
        };
        return self;
    }

    pub fn init(allocator: std.mem.Allocator, ast: *const ast_mod.Ast) !PrivateNameAllocator {
        var self = PrivateNameAllocator{
            .allocator = allocator,
            .reserved = .empty,
            .method_weaksets = .empty,
        };
        errdefer self.deinit();

        // Fixed captures emitted by class/arrow lowering. Reserving them here
        // keeps private helpers out of later transformer-generated bindings.
        try self.reserveExisting("_this");
        try self.reserveExisting("_arguments");

        try self.collectExistingIdentifierNames(ast);
        return self;
    }

    pub fn deinit(self: *PrivateNameAllocator) void {
        var keys = self.reserved.keyIterator();
        while (keys.next()) |key| {
            self.allocator.free(key.*);
        }
        self.reserved.deinit(self.allocator);
        self.method_weaksets.deinit(self.allocator);
    }

    fn collectExistingIdentifierNames(self: *PrivateNameAllocator, ast: *const ast_mod.Ast) !void {
        for (ast.nodes.items) |node| {
            switch (node.tag) {
                .identifier_reference,
                .binding_identifier,
                .assignment_target_identifier,
                => try self.reserveExisting(ast.getText(node.data.string_ref)),
                else => {},
            }
        }
    }

    fn reserveExisting(self: *PrivateNameAllocator, name: []const u8) !void {
        const canonical = try self.ownedIdentifierStringValue(name);
        if (self.reserved.contains(canonical)) {
            self.allocator.free(canonical);
            return;
        }
        errdefer self.allocator.free(canonical);
        try self.reserved.put(self.allocator, canonical, {});
    }

    fn reserveGenerated(self: *PrivateNameAllocator, name: []const u8) !void {
        try self.reserveExisting(name);
        if (self.shared) |shared| if (!shared.taken.contains(name))
            try shared.taken.put(shared.map, try shared.text.dupe(u8, name), {});
    }

    fn ownedIdentifierStringValue(self: *PrivateNameAllocator, name: []const u8) ![]const u8 {
        if (std.mem.indexOfScalar(u8, name, '\\') == null) return try self.allocator.dupe(u8, name);
        const decoded = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, name);
        if (decoded.ptr == name.ptr) return try self.allocator.dupe(u8, name);
        return decoded;
    }

    fn isIdentifierStringValueReserved(self: *PrivateNameAllocator, name: []const u8) !bool {
        if (self.shared) |shared| for (shared.temps.items[@min(shared.first_temp, shared.temps.items.len)..]) |span| {
            if (std.mem.eql(u8, shared.ast.getText(span), name)) return true;
        };
        if (std.mem.indexOfScalar(u8, name, '\\') == null) return self.reserved.contains(name);
        const decoded = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, name);
        defer if (decoded.ptr != name.ptr) self.allocator.free(decoded);
        return self.reserved.contains(decoded);
    }

    fn existingMethodWeakSet(self: *const PrivateNameAllocator, orig_name: []const u8) ?[]const u8 {
        if (self.method_weaksets.get(orig_name)) |existing| return existing;
        var entries = self.method_weaksets.iterator();
        while (entries.next()) |entry| {
            if (privateNamesEqual(entry.key_ptr.*, orig_name)) return entry.value_ptr.*;
        }
        return null;
    }

    pub fn makeUniqueName(self: *PrivateNameAllocator, base: []const u8) ![]u8 {
        var candidate = try self.allocator.dupe(u8, base);
        const base_reserved = self.isIdentifierStringValueReserved(candidate) catch |err| {
            self.allocator.free(candidate);
            return err;
        };
        if (!base_reserved) {
            self.reserveGenerated(candidate) catch |err| {
                self.allocator.free(candidate);
                return err;
            };
            return candidate;
        }
        self.allocator.free(candidate);

        var suffix: usize = 2;
        while (true) : (suffix += 1) {
            candidate = try std.fmt.allocPrint(self.allocator, "{s}{d}", .{ base, suffix });
            const candidate_reserved = self.isIdentifierStringValueReserved(candidate) catch |err| {
                self.allocator.free(candidate);
                return err;
            };
            if (!candidate_reserved) {
                self.reserveGenerated(candidate) catch |err| {
                    self.allocator.free(candidate);
                    return err;
                };
                return candidate;
            }
            self.allocator.free(candidate);
        }
    }

    /// "#bar" -> "_bar", with collision avoidance (`_bar2`, `_bar3`, ...).
    pub fn makePrivateVarName(self: *PrivateNameAllocator, orig_name: []const u8) ![]u8 {
        const bare_raw = orig_name[1..]; // preserve the private mapping's source spelling
        const bare = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, bare_raw);
        defer if (bare.ptr != bare_raw.ptr) self.allocator.free(bare);
        var suffix: usize = 0;
        while (true) : (suffix += 1) {
            const candidate = if (suffix == 0)
                try std.fmt.allocPrint(self.allocator, "_{s}", .{bare})
            else
                try std.fmt.allocPrint(self.allocator, "_{s}{d}", .{ bare, suffix + 1 });

            const candidate_reserved = self.isIdentifierStringValueReserved(candidate) catch |err| {
                self.allocator.free(candidate);
                return err;
            };
            if (!candidate_reserved) {
                self.reserveGenerated(candidate) catch |err| {
                    self.allocator.free(candidate);
                    return err;
                };
                return candidate;
            }
            self.allocator.free(candidate);
        }
    }

    /// kind 별 suffix: method -> "_fn", getter -> "_get", setter -> "_set" (#1523).
    /// Getter/setter pairs share the same WeakSet text but receive separately
    /// owned slices because ClassifiedMembers deinit frees each mapping entry.
    pub fn makePrivateMethodNames(self: *PrivateNameAllocator, orig_name: []const u8, kind: PrivateMethodKind) !PrivateMethodNames {
        const weakset_name = if (self.existingMethodWeakSet(orig_name)) |existing|
            try self.allocator.dupe(u8, existing)
        else blk: {
            const generated = try self.makePrivateVarName(orig_name);
            errdefer self.allocator.free(generated);
            try self.method_weaksets.put(self.allocator, orig_name, generated);
            break :blk generated;
        };
        errdefer self.allocator.free(weakset_name);

        const suffix: []const u8 = switch (kind) {
            .method => "_fn",
            .getter => "_get",
            .setter => "_set",
        };
        const fn_base = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ weakset_name, suffix });
        defer self.allocator.free(fn_base);
        const fn_name = try self.makeUniqueName(fn_base);
        return .{ .ws_name = weakset_name, .fn_name = fn_name };
    }
};

/// "#bar" → "_bar" (allocator 소유). private field WeakMap/descriptor 변수명으로 사용.
pub fn makePrivateVarName(allocator: std.mem.Allocator, orig_name: []const u8) ![]u8 {
    const bare = orig_name[1..]; // # 제거
    const buf = try allocator.alloc(u8, 1 + bare.len);
    buf[0] = '_';
    @memcpy(buf[1..], bare);
    return buf;
}

/// kind 별 suffix: method → "_fn", getter → "_get", setter → "_set" (#1523).
/// "#x" + .getter → { ws_name="_x", fn_name="_x_get" }
pub fn makePrivateMethodNames(allocator: std.mem.Allocator, orig_name: []const u8, kind: PrivateMethodKind) !PrivateMethodNames {
    const ws_name = try makePrivateVarName(allocator, orig_name);
    const bare = orig_name[1..];
    const suffix: []const u8 = switch (kind) {
        .method => "_fn",
        .getter => "_get",
        .setter => "_set",
    };
    const fn_name = try allocator.alloc(u8, 1 + bare.len + suffix.len);
    fn_name[0] = '_';
    @memcpy(fn_name[1 .. 1 + bare.len], bare);
    @memcpy(fn_name[1 + bare.len ..], suffix);
    return .{ .ws_name = ws_name, .fn_name = fn_name };
}

/// private method 종류. kind 비트(`(method_flags >> 1) & 0x03`) 와 1:1 (#1523).
pub const PrivateMethodKind = enum(u8) {
    method = 0,
    getter = 1,
    setter = 2,
};

/// MethodFlags 의 is_getter(bit 1) / is_setter(bit 2) 를 PrivateMethodKind 로 추출.
/// getter+setter 동시 set 은 parser invariant 상 불가 → debug assert.
pub fn privateMethodKindFromFlags(method_flags: u32) PrivateMethodKind {
    const bits = (method_flags >> 1) & 0x03;
    std.debug.assert(bits <= 2);
    return @fromBackingInt(@intCast(@as(u8, @intCast(bits))));
}

/// var _name = new Constructor(); 선언 생성. (WeakMap, WeakSet 등)
pub fn buildWeakCollectionDecl(self: anytype, constructor_name: []const u8, var_name: []const u8, span: Span, binding_node: NodeIndex) !NodeIndex {
    const ctor_ref = try makeGlobalRef(self, constructor_name);
    const empty_args = try self.ast.addNodeList(&.{});
    const new_extra = try self.ast.addExtras(&.{
        @backingInt(ctor_ref), empty_args.start, empty_args.len, 0,
    });
    const new_expr = try self.ast.addNode(.{
        .tag = .new_expression,
        .span = span,
        .data = .{ .extra = new_extra },
    });
    const binding = if (binding_node.isNone()) try makeExactSyntheticBinding(self, var_name) else binding_node;
    const declarator = try makeDeclarator(self, binding, new_expr, span);
    return makePrivateStorageDeclaration(self, declarator, span);
}

/// static 초기값·static 블록·static private 초기값을 **클래스 밖으로 옮겨** 방문할 때의 문맥.
///
/// 옮긴 코드 안(화살표 포함, 일반 함수·메서드·중첩 클래스 제외)의 `this` 는 클래스, `super` 는
/// 부모 클래스(static)다. 그대로 두면 `this` 는 바깥(보통 undefined), `super` 는 문법 오류가 된다.
/// 예전엔 이 설정이 경로마다 따로 있어서 일부 경로가 `this` 치환이나 `super` 강제 낮추기를 빠뜨렸다
/// (#4801: public static 필드, static private 필드). 옮기는 경로는 모두 이 한 쌍을 쓴다.
///
/// `class_name_span` 이 null 이면(이름을 붙일 수 없는 문맥) `this` 는 치환하지 않고 `super` 만 낮춘다.
pub const StaticInitSnapshot = struct {
    capture_context_depth: usize,
    static_block_class_name: ?Span,
    this_depth: u32,
    super_is_static: bool,
    super_static_receiver: ?Span,
    super_in_extracted_fn: bool,
    static_field_initializer_depth: u32,
};

pub fn enterStaticInitContext(self: anytype, class_name_span: ?Span) !StaticInitSnapshot {
    const snap = StaticInitSnapshot{
        .capture_context_depth = self.static_class_contexts.items.len,
        .static_block_class_name = self.static_block_class_name,
        .this_depth = self.this_depth,
        .super_is_static = self.current_super_is_static,
        .super_static_receiver = self.current_super_static_receiver,
        .super_in_extracted_fn = self.current_super_in_extracted_fn,
        .static_field_initializer_depth = self.static_field_initializer_depth,
    };
    try @import("static_class_capture.zig").pushContext(self, class_name_span);
    self.static_block_class_name = class_name_span;
    self.this_depth = 0;
    self.current_super_is_static = true;
    if (class_name_span) |s| self.current_super_static_receiver = s;
    self.current_super_in_extracted_fn = true;
    self.static_field_initializer_depth += 1;
    return snap;
}

pub fn leaveStaticInitContext(self: anytype, snap: StaticInitSnapshot) void {
    self.static_class_contexts.shrinkRetainingCapacity(snap.capture_context_depth);
    self.static_block_class_name = snap.static_block_class_name;
    self.this_depth = snap.this_depth;
    self.current_super_is_static = snap.super_is_static;
    self.current_super_static_receiver = snap.super_static_receiver;
    self.current_super_in_extracted_fn = snap.super_in_extracted_fn;
    self.static_field_initializer_depth = snap.static_field_initializer_depth;
}

/// 함수 경계를 진입할 때 arrow this/arguments 캡처 상태를 저장하고 0/false 로 초기화.
/// `visitFunction` 을 거치지 않는 lowering 경로(async state-machine, class method 직접 lowering,
/// standalone func 추출 등)가 같은 함수 스코프 의미를 갖도록 하기 위함.
pub const ArrowEnvSnapshot = struct {
    arrow_this_depth: u32,
    needs_this_var: bool,
    needs_arguments_var: bool,
    super_call_this_alias: bool,
    capture: CaptureFrameSnapshot,
};

pub const CaptureFrameSnapshot = struct {
    /// Frame that was active before this boundary, restored by popCaptureFrame.
    frame: u32,
    /// New frame owned by the function being visited.
    active_frame: u32,
    scope: @import("../semantic/scope.zig").ScopeId,
    outermost_arrow_scope: @import("../semantic/scope.zig").ScopeId,
    native_parameter_arrow_capture: ?TempIdentityCapture,
    native_parameter_arrow_this_capture: ?NativeParameterThisCapture,
    native_parameter_arrow_arguments_capture: ?TempIdentityCapture,
    native_parameter_this_snapshot_allowed: bool,
    native_parameter_property_capture_context: ?NativeParameterPropertyCaptureContext,
};

pub fn pushCaptureFrame(self: anytype) CaptureFrameSnapshot {
    const snap = CaptureFrameSnapshot{
        .frame = self.capture_frame,
        .active_frame = self.next_capture_frame,
        .scope = self.capture_scope,
        .outermost_arrow_scope = self.outermost_lowered_arrow_scope,
        .native_parameter_arrow_capture = self.native_parameter_arrow_capture,
        .native_parameter_arrow_this_capture = self.native_parameter_arrow_this_capture,
        .native_parameter_arrow_arguments_capture = self.native_parameter_arrow_arguments_capture,
        .native_parameter_this_snapshot_allowed = self.native_parameter_this_snapshot_allowed,
        .native_parameter_property_capture_context = self.native_parameter_property_capture_context,
    };
    self.capture_frame = self.next_capture_frame;
    self.next_capture_frame += 1;
    self.capture_scope = self.current_scope;
    self.outermost_lowered_arrow_scope = .none;
    self.native_parameter_arrow_capture = null;
    self.native_parameter_arrow_this_capture = null;
    self.native_parameter_arrow_arguments_capture = null;
    self.native_parameter_this_snapshot_allowed = true;
    self.native_parameter_property_capture_context = null;
    return snap;
}

pub fn popCaptureFrame(self: anytype, snap: CaptureFrameSnapshot) void {
    self.capture_frame = snap.frame;
    self.capture_scope = snap.scope;
    self.outermost_lowered_arrow_scope = snap.outermost_arrow_scope;
    self.native_parameter_arrow_capture = snap.native_parameter_arrow_capture;
    self.native_parameter_arrow_this_capture = snap.native_parameter_arrow_this_capture;
    self.native_parameter_arrow_arguments_capture = snap.native_parameter_arrow_arguments_capture;
    self.native_parameter_this_snapshot_allowed = snap.native_parameter_this_snapshot_allowed;
    self.native_parameter_property_capture_context = snap.native_parameter_property_capture_context;
}

pub fn pushArrowEnv(self: anytype) ArrowEnvSnapshot {
    const snap = ArrowEnvSnapshot{
        .arrow_this_depth = self.arrow_this_depth,
        .needs_this_var = self.needs_this_var,
        .needs_arguments_var = self.needs_arguments_var,
        .super_call_this_alias = self.super_call_this_alias,
        .capture = pushCaptureFrame(self),
    };
    self.arrow_this_depth = 0;
    self.needs_this_var = false;
    self.needs_arguments_var = false;
    self.super_call_this_alias = false;
    return snap;
}

pub fn popArrowEnv(self: anytype, snap: ArrowEnvSnapshot) void {
    popCaptureFrame(self, snap.capture);
    self.arrow_this_depth = snap.arrow_this_depth;
    self.needs_this_var = snap.needs_this_var;
    self.needs_arguments_var = snap.needs_arguments_var;
    self.super_call_this_alias = snap.super_call_this_alias;
}

/// Lexical `this`, `arguments`, and `new.target` aliases for the current
/// function frame. Capture declarations are registered when they are emitted.
pub fn fillThisArgumentsCaptures(self: anytype, buf: *[3]NodeIndex, span: Span) !usize {
    var count: usize = 0;
    if (self.needs_this_var) {
        const this_init = try self.ast.addNode(.{
            .tag = .this_expression,
            .span = span,
            .data = .{ .none = 0 },
        });
        buf[count] = try self.buildVarDecl("_this", this_init, span);
        try self.bindLexicalCapture(buf[count], .this_value);
        count += 1;
    }
    if (self.needs_arguments_var or @import("live_arguments.zig").owesDeclaration(self)) {
        buf[count] = try makeArgumentsCaptureDeclaration(self, span);
        count += 1;
    }
    if (self.hasLexicalCapture(self.capture_frame, .new_target_value)) {
        const capture = try buildNewTargetCapture(self, span);
        if (!capture.isNone()) {
            buf[count] = capture;
            count += 1;
        }
    }
    return count;
}

/// Declare the `this` and `arguments` that lowered top-level arrows captured.
pub fn captureProgramValues(self: anytype, root: NodeIndex, span: Span) !NodeIndex {
    var reads_this = false;
    var reads_arguments = false;
    for (self.capture_refs.items) |capture| {
        if (capture.frame != self.program_capture_frame) continue;
        switch (capture.kind) {
            .this_value => reads_this = true,
            .arguments_value => reads_arguments = true,
            .new_target_value => {},
        }
    }
    if (!reads_this and !reads_arguments) return root;
    const program = self.programScope();
    const previous = .{ self.capture_frame, self.capture_scope, self.current_scope };
    self.capture_frame = self.program_capture_frame;
    self.capture_scope = program;
    self.current_scope = program;
    defer self.capture_frame, self.capture_scope, self.current_scope = previous;
    var declarations: [2]NodeIndex = undefined;
    var count: usize = 0;
    if (reads_this) {
        declarations[count] = try self.buildVarDecl("_this", try makeThisExpr(self, span), span);
        try self.bindLexicalCapture(declarations[count], .this_value);
        count += 1;
    }
    if (reads_arguments) {
        declarations[count] = try makeArgumentsCaptureDeclaration(self, span);
        count += 1;
    }
    return self.prependStatementsToBody(root, declarations[0..count]);
}

pub fn makeArgumentsCaptureDeclaration(self: anytype, span: Span) !NodeIndex {
    if (try @import("live_arguments.zig").makeDeclaration(self, span)) |declaration| return declaration;
    const initializer = try self.makeCapturedArgumentsInit();
    const declaration = try self.buildVarDecl("_arguments", initializer, span);
    try self.bindLexicalCapture(declaration, .arguments_value);
    return declaration;
}

pub fn buildNewTargetCapture(self: anytype, span: Span) !NodeIndex {
    if (self.capture_frame != 0) if (self.active_derived_constructor_new_target) |new_target| {
        if (new_target.capture_frame == self.capture_frame) {
            if (self.semantic_edit_enabled) {
                const symbol = new_target.symbol_id orelse return giveUp(self, "derived constructor _newTarget has no SymbolId", .{});
                try self.bindLexicalCaptureToExistingSymbol(.new_target_value, symbol);
            }
            return .none;
        }
    };

    var initializer_span = span;
    for (self.lexical_capture_uses.items) |use| {
        if (use.frame == self.capture_frame and use.kind == .new_target_value) {
            initializer_span = use.span;
            break;
        }
    }
    const new_target = if (self.options.unsupported.new_target)
        try self.lowerNewTarget(initializer_span)
    else
        try self.ast.addNode(.{
            .tag = .meta_property,
            .span = initializer_span,
            .data = .{ .none = 1 },
        });
    const output_name = try resolveScopedSyntheticOutputNameWithGraph(self, "_newTarget", self.capture_scope);
    const binding = try makeExactSyntheticBinding(self, output_name.name);
    const declaration = try makeVarDeclaration(
        self,
        &.{try makeDeclarator(self, binding, new_target, span)},
        .@"var",
        span,
    );
    try self.bindLexicalCaptureWithSyntheticKind(
        declaration,
        .new_target_value,
        if (output_name.late) .new_target_capture_binding else null,
    );
    return declaration;
}

/// Record the capture declarations that a default-parameter initializer can
/// read. The ordinary body may need additional captures, but only these must
/// execute before Pass 2's lowered default checks.
pub fn recordParameterCaptures(self: anytype, captures: []NodeIndex, needs_this: bool, needs_arguments: bool, needs_new_target: bool) !void {
    try recordParameterCapturesWithPresence(self, captures, .{
        self.needs_this_var,
        self.needs_arguments_var,
        self.hasLexicalCapture(self.capture_frame, .new_target_value),
    }, .{ needs_this, needs_arguments, needs_new_target });
}

/// Captures are emitted in this/arguments/new.target order, including captures
/// used only by the body. Partition the actual declarations so parameter reads
/// precede the lowered defaults and body-only captures remain after them.
/// Derived constructors omit the this declaration until after super().
pub fn recordParameterCapturesWithPresence(self: anytype, captures: []NodeIndex, present: [3]bool, required: [3]bool) !void {
    if (!required[0] and !required[1] and !required[2]) return;
    var parameter: [3]NodeIndex = undefined;
    var body: [3]NodeIndex = undefined;
    var parameter_len: usize = 0;
    var body_len: usize = 0;
    var index: usize = 0;
    for (present, required) |exists, needed| {
        std.debug.assert(!needed or exists);
        if (!exists) continue;
        std.debug.assert(index < captures.len);
        const capture = captures[index];
        index += 1;
        if (needed) {
            try self.parameter_capture_statements.put(self.allocator, @backingInt(capture), {});
            parameter[parameter_len] = capture;
            parameter_len += 1;
        } else {
            body[body_len] = capture;
            body_len += 1;
        }
    }
    std.debug.assert(index == captures.len);
    @memcpy(captures[0..parameter_len], parameter[0..parameter_len]);
    @memcpy(captures[parameter_len..], body[0..body_len]);
}

fn reparentExtractedFunctionScope(self: anytype, owner: NodeIndex) !void {
    if (!self.semantic_edit_enabled) return;
    const function_scope = self.outputOwnedScope(owner) orelse
        return giveUp(self, "extracted function has no exact output ScopeId", .{});
    const function_parent = self.outputScopeParent(function_scope);
    const parameter_scope = if (isParameterEnvironmentScope(self, function_parent)) function_parent else ScopeId.none;
    const class_scope = if (parameter_scope.isNone()) function_parent else self.outputScopeParent(parameter_scope);
    if (class_scope.isNone()) return giveUp(self, "extracted class method has no class scope", .{});
    const output_scope = self.outputScopeParent(class_scope);
    if (output_scope.isNone()) return giveUp(self, "extracted class method has no emitted parent scope", .{});
    if (parameter_scope.isNone()) {
        if (function_parent != output_scope) try self.reparentGeneratedScope(function_scope, output_scope);
    } else if (self.outputScopeParent(parameter_scope) != output_scope) {
        try self.reparentGeneratedScope(parameter_scope, output_scope);
    }
}

/// method_definition → standalone function declaration으로 추출.
/// private generator method (`*#name`) / async method 를 `_name_fn` 으로 꺼낼 때
/// method flags(is_async, is_generator)를 function flags로 옮겨 호이스팅한다.
/// 이 매핑이 없으면 `function* _fn` 을 잃어 `yield` 가 일반 함수에 노출돼 SyntaxError (#1564).
///
/// #3680: 추출된 함수 body 는 class lexical context 밖이라 raw `super` 키워드가
/// SyntaxError. params/body visit 동안 `current_super_in_extracted_fn` 을 켜서
/// `super.x` 등을 `__superGet(Parent.prototype, "x", this)` 로 lowering 한다.
/// nested class body 진입 시 visitClass 가 다시 false 로 reset.
pub fn buildStandaloneFunc(
    self: anytype,
    name: []const u8,
    method_idx: NodeIndex,
    source_owner: NodeIndex,
    span: Span,
    binding_node: NodeIndex,
    expected_symbol_id: ?u32,
) !NodeIndex {
    if (self.semantic_edit_enabled) {
        if (binding_node.isNone())
            return giveUp(self, "extracted private function has no producer binding NodeIndex", .{});
        const actual_symbol_id = self.getSymbolIdAt(binding_node) orelse
            return giveUp(self, "extracted private function binding has no producer SymbolId", .{});
        if (expected_symbol_id == null or expected_symbol_id.? != actual_symbol_id)
            return giveUp(self, "extracted private function binding SymbolId does not match its mapping", .{});
    }

    const method_node = self.ast.getNode(method_idx);
    const params_list_old = self.ast.functionParamsList(method_node);
    const params_start = params_list_old.start;
    const params_len = params_list_old.len;
    const body_idx: NodeIndex = @fromBackingInt(@intCast(self.readU32(method_node.data.extra, ast_mod.MethodExtra.body)));
    const method_flags = self.readU32(method_node.data.extra, ast_mod.MethodExtra.flags);

    const saved_scope = self.current_scope;
    if (self.semantic_edit_enabled and !source_owner.isNone()) {
        self.current_scope = self.originalFunctionScope(source_owner);
    }
    defer self.current_scope = saved_scope;

    const arrow_env = pushArrowEnv(self);
    defer popArrowEnv(self, arrow_env);
    const saved_extracted_body = self.in_extracted_fn_body;
    self.in_extracted_fn_body = false;
    defer self.in_extracted_fn_body = saved_extracted_body;

    const saved_temp_counter = self.temp_var_counter;

    // #3680: standalone fn body visit 동안 super property lowering 강제
    const saved_super_in_extracted_fn = self.current_super_in_extracted_fn;
    self.current_super_in_extracted_fn = true;
    defer self.current_super_in_extracted_fn = saved_super_in_extracted_fn;
    // #3680-F3 (post-review V3): static private method 의 super 는 instance form 이 아닌
    // static form (`Base.x.call(this)`) 으로 lowering 되어야 한다. method flags 에서
    // static-ness 를 읽어 current_super_is_static 도 동기.
    // V3 fix: outer scope 의 is_static=true (예: outer static private field init / static method)
    // 가 inner non-static method 로 leak 되지 않도록 *unconditional clamp* — 항상 method 의
    // 실제 static-ness 로 set (이전: static 일 때만 true set, instance 일 때 outer 값 그대로 유지).
    const saved_super_is_static = self.current_super_is_static;
    self.current_super_is_static = (method_flags & ast_mod.MethodFlags.is_static) != 0;
    defer self.current_super_is_static = saved_super_is_static;
    // V2/V5/V6 후속 fix: 이전 F2 의 'Object' span hijack 은 제거. buildSuperBaseRef 가
    // current_super_class=null 인 경우 spec home object [[Prototype]] (Object.prototype /
    // Function.prototype) 으로 fallback 하도록 super_props.zig 에서 처리. 여기선 super_class 를
    // 그대로 두고 (null 인 채로 needsSuperLowering 통과) lowering pipeline 가 알아서 처리.

    const fn_flags = ast_mod.methodFlagsToFunctionFlags(method_flags);
    const is_async = (fn_flags & ast_mod.FunctionFlags.is_async) != 0;
    const is_generator = (fn_flags & ast_mod.FunctionFlags.is_generator) != 0;
    const needs_lowering = (is_async and is_generator and self.options.unsupported.async_generator) or
        (is_async and self.options.unsupported.async_await) or
        (is_generator and self.options.unsupported.generator);
    if (needs_lowering) {
        const name_span = try self.ast.addString(name);
        const name_node = if (binding_node.isNone()) try makeExactSyntheticBindingFromSpan(self, name_span) else binding_node;
        const params_node = self.readNodeIdx(method_node.data.extra, ast_mod.MethodExtra.params);
        const none = @backingInt(NodeIndex.none);
        const synth_extra = try self.ast.addExtras(&.{
            @backingInt(name_node), @backingInt(params_node), @backingInt(body_idx), fn_flags, none,
        });
        const synth = try self.ast.addNode(.{
            .tag = .function_declaration,
            .span = span,
            .data = .{ .extra = synth_extra },
        });
        const saved_owner = self.synthetic_function_source_owner;
        const saved_node = self.synthetic_function_node;
        self.synthetic_function_source_owner = source_owner;
        self.synthetic_function_node = synth;
        defer {
            self.synthetic_function_source_owner = saved_owner;
            self.synthetic_function_node = saved_node;
        }
        const lowered = try self.visitNode(synth);
        try self.remapCopiedScopeOwner(source_owner, lowered);
        try reparentExtractedFunctionScope(self, lowered);
        return lowered;
    }

    const param_capture_use_start = self.lexical_capture_uses.items.len;
    const old_params_node = self.readNodeIdx(method_node.data.extra, ast_mod.MethodExtra.params);
    const new_params = blk: {
        const saved_parameter_scope = self.current_scope;
        defer self.current_scope = saved_parameter_scope;
        if (self.outputOwnedScope(old_params_node)) |parameter_scope| self.current_scope = parameter_scope;
        break :blk try self.visitParameterList(.{ .start = params_start, .len = params_len });
    };
    const param_needs_this = self.needs_this_var;
    const param_needs_arguments = self.needs_arguments_var;
    const param_needs_new_target = self.hasLexicalCaptureSince(param_capture_use_start, arrow_env.capture.active_frame, .new_target_value);

    var new_body = try self.visitNode(body_idx);
    const needs_new_target_capture = self.hasLexicalCapture(arrow_env.capture.active_frame, .new_target_value);
    if (!new_body.isNone() and
        ((self.options.unsupported.arrow and (self.needs_this_var or self.needs_arguments_var)) or needs_new_target_capture))
    {
        var capture_stmts: [3]NodeIndex = undefined;
        const capture_count = try fillThisArgumentsCaptures(self, &capture_stmts, span);
        try recordParameterCaptures(self, capture_stmts[0..capture_count], param_needs_this, param_needs_arguments, param_needs_new_target);
        new_body = try self.prependStatementsToBody(new_body, capture_stmts[0..capture_count]);
    }
    if (self.temp_var_counter > saved_temp_counter and !new_body.isNone()) {
        new_body = try self.hoistTempVarsInOriginalFunction(new_body, saved_temp_counter, span);
    }
    self.temp_var_counter = saved_temp_counter;

    const name_span = try self.ast.addString(name);
    const name_node = if (binding_node.isNone()) try makeExactSyntheticBindingFromSpan(self, name_span) else binding_node;

    const none = @backingInt(NodeIndex.none);
    const new_params_node = try self.ast.addFormalParameters(new_params, span);
    try self.remapCopiedScopeOwner(old_params_node, new_params_node);
    const func_extra = try self.ast.addExtras(&.{
        @backingInt(name_node),
        @backingInt(new_params_node),
        @backingInt(new_body),
        fn_flags,
        none,
    });
    const result = try self.ast.addNode(.{
        .tag = .function_declaration,
        .span = span,
        .data = .{ .extra = func_extra },
    });
    try self.remapCopiedScopeOwner(source_owner, result);
    try reparentExtractedFunctionScope(self, result);
    return result;
}

/// __classPrivateMethodInit(this, _set) expression_statement 생성.
pub fn buildPrivateMethodInit(self: anytype, ws_name: []const u8, raw_symbol_id: ?u32, span: Span) !NodeIndex {
    self.runtime_helpers.class_private_method_init = true;
    const callee = try makeRuntimeHelperRef(self, "__classPrivateMethodInit");
    const this_node = try self.ast.addNode(.{
        .tag = .this_expression,
        .span = span,
        .data = .{ .none = 0 },
    });
    const ws_ref = try makePrivateExactSyntheticRef(self, ws_name, raw_symbol_id);
    const call = try makeCallExpr(self, callee, &.{ this_node, ws_ref }, span);
    return makeExprStmt(self, call, span);
}

// ============================================================
// Async/Generator 공용 헬퍼
// ============================================================

/// expr을 body로 하는 function expression 생성: function() { return expr; }
pub fn wrapInFunction(self: anytype, expr: NodeIndex, span: Span) !NodeIndex {
    const ret = try self.ast.addNode(.{
        .tag = .return_statement,
        .span = span,
        .data = .{ .unary = .{ .operand = expr, .flags = 0 } },
    });
    const body_list = try self.ast.addNodeList(&.{ret});
    const body_block = try self.ast.addNode(.{
        .tag = .block_statement,
        .span = span,
        .data = .{ .list = body_list },
    });
    const empty_params = try self.ast.addNodeList(&.{});
    const empty_params_node = try self.ast.addFormalParameters(empty_params, span);
    const func_extra = try self.ast.addExtras(&.{
        @backingInt(NodeIndex.none),
        @backingInt(empty_params_node),
        @backingInt(body_block),
        0,
        @backingInt(NodeIndex.none),
    });
    return self.ast.addNode(.{
        .tag = .function_expression,
        .span = span,
        .data = .{ .extra = func_extra },
    });
}

/// body를 감싸는 generator function expression 생성: function*() { ...body... }
pub fn buildGeneratorWrapper(self: anytype, body: NodeIndex, span: Span) !NodeIndex {
    const empty_params = try self.ast.addNodeList(&.{});
    const empty_params_node = try self.ast.addFormalParameters(empty_params, span);
    const gen_extra = try self.ast.addExtras(&.{
        @backingInt(NodeIndex.none),
        @backingInt(empty_params_node),
        @backingInt(body),
        ast_mod.FunctionFlags.is_generator,
        @backingInt(NodeIndex.none),
    });
    return self.ast.addNode(.{
        .tag = .function_expression,
        .span = span,
        .data = .{ .extra = gen_extra },
    });
}

/// __async(gen).call(this) — this 바인딩 보존.
pub fn buildAsyncHelperCall(self: anytype, gen_func: NodeIndex, span: Span) !NodeIndex {
    self.runtime_helpers.async_helper = true;
    const async_ref = try makeRuntimeHelperRef(self, "__async");
    const inner_call = try makeCallExpr(self, async_ref, &.{gen_func}, span);
    const call_prop = try makePropertyName(self, "call");
    const member = try makeStaticMember(self, inner_call, call_prop, span);
    return makeCallExpr(self, member, &.{try makeThisExpr(self, span)}, span);
}
