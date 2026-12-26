//! Super call and super property helpers for ES2015 class lowering.

const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const ast_mod = @import("../../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const token_mod = @import("../../lexer/token.zig");
const Span = token_mod.Span;
const ReferenceFlags = @import("../../semantic/symbol.zig").ReferenceFlags;
const SymbolId = @import("../../semantic/symbol.zig").SymbolId;
const es_helpers = @import("../es_helpers.zig");
const assign_ops = @import("assign_ops.zig");
const constructors_mod = @import("constructors.zig");

const compoundAssignBaseOp = assign_ops.compoundAssignBaseOp;

pub fn SuperProps(comptime Transformer: type) type {
    return struct {
        const constructors = constructors_mod.Constructors(Transformer);

        const SuperTemp = struct {
            name_span: Span,
            binding: ?Transformer.SyntheticBinding,
            callback_binding: NodeIndex = .none,
        };

        fn beginSuperTemp(
            self: *Transformer,
            name_span: Span,
            declaration_span: Span,
            producer_symbol_id: ?SymbolId,
            temp_counter_index: u32,
        ) Transformer.Error!SuperTemp {
            const allocated_span = self.temp_span_by_counter.get(temp_counter_index) orelse
                return giveUp(self, "super temp has no allocator span", .{});
            if (allocated_span.start != name_span.start or allocated_span.end != name_span.end)
                return giveUp(self, "super temp disagrees with its allocator slot", .{});
            const temp_producer_id = self.temp_producer_id_by_counter.get(temp_counter_index) orelse
                return giveUp(self, "super temp has no allocator producer ID", .{});
            const binding = if (self.semantic_edit_enabled and self.state_machine_depth == 0) blk: {
                const owner_scope = @import("../class_strict_context.zig").temporaryScope(self);
                const symbol_id = producer_symbol_id orelse
                    (try self.reserveSyntheticTempSymbolForProducerInScope(
                        temp_producer_id,
                        name_span,
                        declaration_span,
                        owner_scope,
                    )) orelse return giveUp(self, "super temp producer did not reserve a SymbolId", .{});
                try self.recordTempProducerSymbolId(temp_producer_id, symbol_id);
                const slot_id = try self.temp_symbol_ids_by_counter.getOrPut(self.allocator, temp_counter_index);
                if (slot_id.found_existing and slot_id.value_ptr.* != @backingInt(symbol_id))
                    return giveUp(self, "super temp allocator slot changed SymbolId", .{});
                slot_id.value_ptr.* = @backingInt(symbol_id);
                break :blk try self.createSyntheticTempBindingWithIdentity(name_span, owner_scope, symbol_id);
            } else null;
            const callback_binding = if (self.semantic_edit_enabled and self.state_machine_depth > 0)
                try es_helpers.makeExactSyntheticBindingFromSpan(self, name_span)
            else
                .none;
            if (!callback_binding.isNone())
                try self.registerGeneratedCallbackTempBinding(temp_counter_index, callback_binding);
            return .{
                .name_span = name_span,
                .binding = binding,
                .callback_binding = callback_binding,
            };
        }

        fn registerSuperTempRef(self: *Transformer, temp: SuperTemp, ref: NodeIndex, flags: ReferenceFlags) Transformer.Error!void {
            if (!self.semantic_edit_enabled) return;
            if (temp.binding) |binding| {
                const symbol_id = binding.symbol_id orelse return giveUp(self, "computed super temp has no exact SymbolId", .{});
                try self.addSyntheticRefInScope(ref, symbol_id, self.current_scope, flags);
            } else if (!temp.callback_binding.isNone()) {
                try self.trackGeneratedCallbackTempReference(temp.callback_binding, ref, self.current_scope, flags);
            } else {
                // State-machine callback scope is created after this expression is
                // lowered only when semantic editing is disabled. Preserve the
                // legacy spelling-based lowering for that isolated path.
                try self.trackHoistedTempRefInScope(temp.name_span, ref, self.current_scope, flags);
            }
        }

        fn makeSuperTempRef(self: *Transformer, temp: SuperTemp, node_span: Span, flags: ReferenceFlags) Transformer.Error!NodeIndex {
            const ref = if (temp.binding) |binding|
                try es_helpers.makeExactSyntheticRefAt(self, binding.name_span, node_span)
            else if (!temp.callback_binding.isNone())
                try es_helpers.makeExactSyntheticRefAt(self, temp.name_span, node_span)
            else
                try es_helpers.makeTempVarRef(self, temp.name_span, node_span);
            try registerSuperTempRef(self, temp, ref, flags);
            return ref;
        }

        fn makeThisAliasRef(self: *Transformer) Transformer.Error!NodeIndex {
            return makeThisAliasRefWithFlags(self, .{ .read = true });
        }

        fn makeThisAliasRefWithFlags(self: *Transformer, flags: @import("../../semantic/symbol.zig").ReferenceFlags) Transformer.Error!NodeIndex {
            const ref = try es_helpers.makeSyntheticRef(self, "_this");
            if (flags.write) self.ast.nodes.items[@backingInt(ref)].tag = .assignment_target_identifier;
            if (self.semantic_edit_enabled and self.capture_frame != 0) {
                try self.trackLexicalCaptureRefWithFlags(ref, .none, .this_value, flags);
                if (self.active_derived_constructor_new_target) |owner| {
                    if (owner.capture_frame == self.capture_frame) {
                        const id = owner.this_symbol_id orelse return giveUp(self, "lowered super has no reserved this SID", .{});
                        if (self.getSymbolIdAt(ref) != @as(u32, @backingInt(id))) return giveUp(self, "reserved super capture lost its exact SID", .{});
                    }
                }
            }
            return ref;
        }

        /// transparent wrapper(괄호, TS as 등) 안쪽이 super_expression 인지 검사 (#2030).
        /// wrapper-unwrap 자체는 `es_helpers.unwrapTransparentWrappers` 가 담당.
        fn isSuperUnwrapped(self: *Transformer, idx: NodeIndex) bool {
            const inner = es_helpers.unwrapTransparentWrappers(self, idx);
            if (inner.isNone()) return false;
            return self.ast.getNode(inner).tag == .super_expression;
        }

        /// call_expression의 callee가 super_expression인지 확인.
        pub fn isSuperCall(self: *Transformer, node: Node) bool {
            const extras = self.ast.extra_data.items;
            const e = node.data.extra;
            if (e >= extras.len) return false;
            const callee: NodeIndex = @fromBackingInt(@intCast(extras[e]));
            return isSuperUnwrapped(self, callee);
        }

        /// super(args) → __callSuper(_super, [args], _newTarget)
        /// Reflect.construct를 사용하여 네이티브 클래스 extends도 지원.
        /// _newTarget 은 derived constructor body 시작에 캡쳐된 `this.constructor` —
        /// arrow 안의 super() 도 closure 로 동일 값을 보존하고, multi-level chain
        /// 에서도 항상 top-level NewTarget 을 가리켜 prototype propagation 이 정확하다.
        /// super() 호출 후 this → _this 별칭을 활성화하여
        /// __callSuper가 반환하는 새 객체를 올바르게 참조.
        /// call_expression: extra = [callee, args_start, args_len, flags]
        pub fn lowerSuperCall(self: *Transformer, source_call: NodeIndex, node: Node) Transformer.Error!NodeIndex {
            const super_class_span = self.current_super_class orelse return self.visitCallExpression(.none, node);
            const e = node.data.extra;
            const args_start = self.readU32(e, 1);
            const args_len = self.readU32(e, 2);
            const span = node.span;

            const callee = try es_helpers.makeRuntimeHelperRef(self, "__callSuper");

            const parent_ref = try self.makeCurrentClassSuperRef(super_class_span, self.current_super_class_old_idx, self.current_scope);
            const new_target_ref = if (self.active_derived_constructor_new_target) |new_target| blk: {
                const ref = try es_helpers.makeExactSyntheticRefFromSpan(self, new_target.name_span);
                try self.addSyntheticRefInScope(ref, new_target.symbol_id, self.current_scope, .{ .read = true });
                break :blk ref;
            } else try es_helpers.makeSyntheticRef(self, "_newTarget");
            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);

            {
                var i_loop: u32 = 0;
                while (i_loop < args_len) : (i_loop += 1) {
                    const raw_idx = self.ast.extra_data.items[args_start + i_loop];
                    const new_arg = try self.visitNode(@fromBackingInt(@intCast(raw_idx)));
                    if (!new_arg.isNone()) {
                        try self.scratch.append(self.allocator, new_arg);
                    }
                }
            }

            const elems = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            const args_array = try self.ast.addNode(.{
                .tag = .array_expression,
                .span = span,
                .data = .{ .list = elems },
            });

            const call = try es_helpers.makeCallExpr(self, callee, &.{ parent_ref, args_array, new_target_ref }, span);
            if (source_call == self.only_super_call and self.semantic_edit_enabled) if (self.active_derived_constructor_new_target) |owner| {
                const target = try makeThisAliasRefWithFlags(self, .{ .write = true });
                const assignment = try self.ast.addNode(.{
                    .tag = .assignment_expression,
                    .span = span,
                    .data = .{ .binary = .{ .left = target, .right = call, .flags = 0 } },
                });
                try self.generated_super_call_assignments.put(self.allocator, @backingInt(assignment), .{
                    .source_call = source_call,
                    .constructor_frame = self.capture_frame,
                    .constructor_scope = owner.owner_scope,
                    .use_scope = self.current_scope,
                    .target_symbol = owner.this_symbol_id,
                    .callee_symbol = if (self.getSymbolIdAt(callee)) |id| @fromBackingInt(id) else null,
                    .native = false,
                });
                self.super_call_this_alias = true;
                self.runtime_helpers.call_super = true;
                return assignment;
            };
            // Construct first, then inspect the live constructor binding. A
            // parent constructor may re-enter the same deferred super closure.
            const result = try es_helpers.captureToTrackedTemp(self, call, span);
            const result_read = try es_helpers.makeCapturedTempRef(self, result, span, .{ .read = true });

            // _this = __callSuper(_super, [args], _newTarget)
            // 대입식으로 반환하여 super()가 if/else 등 어디에 있든 동작.
            // var _this / var _newTarget 선언과 return 검사는 postProcessDerivedConstructorBody에서 추가.
            const this_ref = try makeThisAliasRefWithFlags(self, .{ .write = true });
            const raw_assign = try self.ast.addNode(.{
                .tag = .assignment_expression,
                .span = span,
                .data = .{ .binary = .{ .left = this_ref, .right = result_read, .flags = 0 } },
            });
            const marker: Transformer.GeneratedSuperCall = if (self.active_derived_constructor_new_target) |owner| .{
                .source_call = source_call,
                .constructor_frame = self.capture_frame,
                .constructor_scope = owner.owner_scope,
                .use_scope = self.current_scope,
                .target_symbol = owner.this_symbol_id,
                .callee_symbol = if (self.getSymbolIdAt(callee)) |id| @fromBackingInt(id) else null,
                .result_assignment = result.paren_assign,
                .result_symbol = result.symbol_id,
                .pending_result_producer_id = if (result.symbol_id == null) result.temp_producer_id orelse 0 else 0,
                .result_scope = if (result.symbol_id) |id| self.semantic_editor.?.symbols.items[@backingInt(id)].scope_id else .none,
                .native = false,
            } else legacy: {
                if (self.semantic_edit_enabled) return giveUp(self, "lowered super lost its constructor owner", .{});
                break :legacy .{ .constructor_frame = 0, .constructor_scope = .none, .use_scope = .none, .target_symbol = null, .result_assignment = result.paren_assign, .native = false };
            };
            const assert_uninit = try es_helpers.makeRuntimeHelperRef(self, "__assertThisUninitialized");
            const current_this = try makeThisAliasRef(self);
            const assert_call = try es_helpers.makeCallExpr(self, assert_uninit, &.{current_this}, span);

            const seq_list = try self.ast.addNodeList(&.{ result.paren_assign, assert_call, raw_assign });
            const seq = try self.ast.addNode(.{
                .tag = .sequence_expression,
                .span = span,
                .data = .{ .list = seq_list },
            });
            var published = marker;
            published.evaluation_sequence = seq;
            published.check_symbol = if (self.getSymbolIdAt(assert_uninit)) |id| @fromBackingInt(id) else null;
            try self.generated_super_call_assignments.put(self.allocator, @backingInt(raw_assign), published);

            self.super_call_this_alias = true;
            self.runtime_helpers.call_super = true;
            self.runtime_helpers.derived_constructor = true;

            return seq;
        }

        /// call_expression의 callee가 super.method (static_member_expression + super) 인지 확인.
        pub fn isSuperMethodCall(self: *Transformer, node: Node) bool {
            const extras = self.ast.extra_data.items;
            const e = node.data.extra;
            if (e >= extras.len) return false;
            const raw_callee: NodeIndex = @fromBackingInt(@intCast(extras[e]));
            const callee = es_helpers.unwrapTransparentWrappers(self, raw_callee);
            if (callee.isNone()) return false;
            const callee_node = self.ast.getNode(callee);
            if (callee_node.tag != .static_member_expression) return false;
            const me = callee_node.data.extra;
            if (me >= extras.len) return false;
            const obj: NodeIndex = @fromBackingInt(@intCast(extras[me]));
            return isSuperUnwrapped(self, obj);
        }

        /// super.method(args) → Parent.prototype.method.call(this, args)
        /// static method 안에서는 Parent.method.call(this, args)
        /// V2/V5: non-derived class (current_super_class=null) 도 lowering — buildSuperBaseRef 가
        /// Object.prototype / Function.prototype 으로 fallback.
        pub fn lowerSuperMethodCall(self: *Transformer, node: Node) Transformer.Error!NodeIndex {
            const e = node.data.extra;
            const raw_callee_idx: NodeIndex = self.readNodeIdx(e, 0);
            const callee_idx = es_helpers.unwrapTransparentWrappers(self, raw_callee_idx);
            const args_start = self.readU32(e, 1);
            const args_len = self.readU32(e, 2);
            const span = node.span;

            // callee = super.method → 메서드 이름 추출
            const callee_node = self.ast.getNode(callee_idx);
            const ce = callee_node.data.extra;
            const method_prop_idx: NodeIndex = self.readNodeIdx(ce, 1);

            // Parent.prototype.method 또는 static Parent.method
            const method_member = if (@import("../retained_field_arrow.zig").activeSuper(self))
                try buildSuperPropGet(self, try makeStaticSuperPropArg(self, method_prop_idx), span)
            else member: {
                const super_base = try buildSuperBaseRef(self, span);
                var new_method_prop = try self.visitNode(method_prop_idx);
                // #4229: identifier escape (\u{6d} 등) 는 합성 member 에 verbatim
                // 잔존하면 es5 산출물에 ES2015 문법 — canonical(디코드) identifier 로.
                {
                    const mp = self.ast.getNode(new_method_prop);
                    if (mp.tag == .identifier_reference) {
                        const raw = self.ast.getText(mp.data.string_ref);
                        if (std.mem.indexOfScalar(u8, raw, '\\') != null) {
                            const group_name = @import("../../regexp/group_name.zig");
                            var decoded: std.ArrayList(u8) = .empty;
                            defer decoded.deinit(self.allocator);
                            try group_name.appendCanonical(self.allocator, &decoded, raw);
                            const dec_span = try self.ast.addString(decoded.items);
                            new_method_prop = try es_helpers.makePropertyNameFromSpan(self, dec_span);
                        }
                    }
                }
                break :member try es_helpers.makeStaticMember(self, super_base, new_method_prop, span);
            };

            const call_callee = try makeCallMember(self, node, method_member, span);

            // args: [this, ...original_args]
            const this_node = try buildSuperReceiver(self, span);

            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);

            try self.scratch.append(self.allocator, this_node);
            {
                var i_loop: u32 = 0;
                while (i_loop < args_len) : (i_loop += 1) {
                    const raw_idx = self.ast.extra_data.items[args_start + i_loop];
                    const new_arg = try self.visitNode(@fromBackingInt(@intCast(raw_idx)));
                    if (!new_arg.isNone()) {
                        try self.scratch.append(self.allocator, new_arg);
                    }
                }
            }

            const new_args = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            const new_extra = try self.ast.addExtras(&.{
                @backingInt(call_callee), new_args.start, new_args.len, 0,
            });
            return self.ast.addNode(.{
                .tag = .call_expression,
                .span = span,
                .data = .{ .extra = new_extra },
            });
        }

        /// `method.call`, and `method?.call` for `super.method?.()` where the target has `?.`.
        fn makeCallMember(self: *Transformer, call: Node, method: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const member = try es_helpers.makeStaticMember(self, method, try es_helpers.makePropertyName(self, "call"), span);
            if (self.readU32(call.data.extra, 3) & ast_mod.CallFlags.optional_chain != 0)
                self.ast.extra_data.items[self.ast.getNode(member).data.extra + 2] |= ast_mod.MemberFlags.optional_chain;
            return member;
        }

        /// static_member_expression의 object가 super_expression인지 확인.
        pub fn isSuperMember(self: *Transformer, node: Node) bool {
            const extras = self.ast.extra_data.items;
            const e = node.data.extra;
            if (e >= extras.len) return false;
            const obj: NodeIndex = @fromBackingInt(@intCast(extras[e]));
            return isSuperUnwrapped(self, obj);
        }

        const SuperPropRef = struct {
            init: NodeIndex,
            read: NodeIndex,
            write: NodeIndex,
        };

        fn cloneNewNode(self: *Transformer, idx: NodeIndex) Transformer.Error!NodeIndex {
            const cloned = try self.ast.addNode(self.ast.getNode(idx));
            try self.copySymbolId(idx, cloned);
            return cloned;
        }

        fn makeStringLiteralFromText(self: *Transformer, text: []const u8) Transformer.Error!NodeIndex {
            var escaped = std.ArrayList(u8).empty;
            defer escaped.deinit(self.allocator);
            try escaped.append(self.allocator, '"');
            for (text) |c| {
                switch (c) {
                    '\\', '"' => {
                        try escaped.append(self.allocator, '\\');
                        try escaped.append(self.allocator, c);
                    },
                    else => try escaped.append(self.allocator, c),
                }
            }
            try escaped.append(self.allocator, '"');
            const lit_span = try self.ast.addString(escaped.items);
            return self.ast.addNode(.{
                .tag = .string_literal,
                .span = lit_span,
                .data = .{ .string_ref = lit_span },
            });
        }

        pub fn makeStaticSuperPropArg(self: *Transformer, prop_idx: NodeIndex) Transformer.Error!NodeIndex {
            const prop = self.ast.getNode(prop_idx);
            if (prop.tag == .identifier_reference or prop.tag == .binding_identifier) {
                const raw = self.ast.getText(prop.data.string_ref);
                // #4229: identifier 의 \u{...}/\uHHHH escape 는 이름 표기일 뿐 —
                // 그대로 escape 루프에 넣으면 `\` 이중화로 멤버명이 리터럴
                // 백슬래시 문자열이 된다 (모던 엔진 포함 오동작). canonical
                // (디코드된 UTF-8) 이름으로 변환 후 인용.
                if (std.mem.indexOfScalar(u8, raw, '\\') != null) {
                    const group_name = @import("../../regexp/group_name.zig");
                    var decoded: std.ArrayList(u8) = .empty;
                    defer decoded.deinit(self.allocator);
                    try group_name.appendCanonical(self.allocator, &decoded, raw);
                    return makeStringLiteralFromText(self, decoded.items);
                }
                return makeStringLiteralFromText(self, raw);
            }
            return makeStringLiteralFromText(self, self.ast.getText(prop.span));
        }

        fn makeSuperPropRefForAssignment(self: *Transformer, prop_idx: NodeIndex, is_computed: bool, span: Span) Transformer.Error!SuperPropRef {
            if (!is_computed) {
                const read = try makeStaticSuperPropArg(self, prop_idx);
                return .{
                    .init = .none,
                    .read = read,
                    .write = try cloneNewNode(self, read),
                };
            }

            const visited = try self.visitNode(prop_idx);
            const temp_span = try es_helpers.makeTempVarSpan(self);
            const temp = try beginSuperTemp(self, temp_span, span, null, self.temp_var_counter - 1);
            const temp_lhs = try makeSuperTempRef(self, temp, span, .{ .write = true });
            const assign = try self.ast.addNode(.{
                .tag = .assignment_expression,
                .span = span,
                .data = .{ .binary = .{
                    .left = temp_lhs,
                    .right = visited,
                    .flags = @backingInt(token_mod.Kind.eq),
                } },
            });
            return .{
                .init = assign,
                .read = try makeSuperTempRef(self, temp, span, .{ .read = true }),
                .write = try makeSuperTempRef(self, temp, span, .{ .read = true }),
            };
        }

        fn wrapSuperPropInit(self: *Transformer, prop_ref: SuperPropRef, expr: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            if (prop_ref.init.isNone()) return expr;
            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);
            try self.scratch.append(self.allocator, prop_ref.init);
            try self.scratch.append(self.allocator, expr);
            const seq_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            const seq = try self.ast.addNode(.{
                .tag = .sequence_expression,
                .span = span,
                .data = .{ .list = seq_list },
            });
            return seq;
        }

        /// ClassName.prototype static_member_expression 생성.
        /// class_name_old_idx는 OLD AST 노드 — symbol 기반 리네이밍 대상.
        fn buildPrototypeRef(self: *Transformer, class_name_span: Span, class_name_old_idx: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const class_ref = try self.makeCurrentClassSuperRef(class_name_span, class_name_old_idx, self.current_scope);
            try self.trackUserReadFromBinding(class_ref, class_name_old_idx, self.current_scope);
            const proto_prop = try es_helpers.makePropertyName(self, "prototype");
            return es_helpers.makeStaticMember(self, class_ref, proto_prop, span);
        }

        /// V2/V5/V6 fix: non-derived class (current_super_class=null) 에서도 spec 상
        /// super 가 valid 하므로 home object [[Prototype]] 으로 fallback emit.
        /// - instance method: `globalThis.Object.prototype`
        /// - static method:   `globalThis.Function.prototype`
        ///   (class 자체가 함수이므로 D.[[Prototype]] = Function.prototype.)
        /// `globalThis` 사용으로 user 의 `const Object = ...` shadow 에 영향 안 받음
        /// (ES2017 표준). 우리 transpile 타깃이 ES2017 이하면 일반 `Object` 로 fallback 가능하나
        /// 현 시점 default target 은 ES2021+ 이라 globalThis 안전.
        fn buildNonDerivedSuperBase(self: *Transformer, span: Span) Transformer.Error!NodeIndex {
            const root_name = if (self.current_super_is_static) "Function" else "Object";
            const global_ref = try es_helpers.makeGlobalRef(self, "globalThis");
            const root_ref = try es_helpers.makePropertyName(self, root_name);
            const proto_ref = try es_helpers.makePropertyName(self, "prototype");
            const global_root = try es_helpers.makeStaticMember(self, global_ref, root_ref, span);
            return es_helpers.makeStaticMember(self, global_root, proto_ref, span);
        }

        /// V8 정밀 fix: extends 가 non-identifier (e.g. `extends getBase()`) 일 때
        /// `<alias_name>` (alias 식별자) 만 반환 — class_visit 이 미리 hoist 한
        /// `var <alias_name> = Object.getPrototypeOf(<ClassName>.prototype)` (instance) 또는
        /// `var <alias_name> = Object.getPrototypeOf(<ClassName>)` (static) 를 참조.
        /// VSHADOW: method body 안 `let D = 1` 같은 local shadow 가 발생해도 alias 는
        /// outer scope 의 unique binding 이라 영향 받지 않는다 (raw `D.prototype` reference 회피).
        fn buildSuperBaseViaProtoChain(self: *Transformer, alias_name_span: Span, span: Span) Transformer.Error!NodeIndex {
            _ = span;
            const reference = try es_helpers.makeSyntheticRefFromSpan(self, alias_name_span);
            if (self.semantic_edit_enabled) {
                const symbol_id = self.current_super_proto_chain_symbol_id orelse
                    return giveUp(self, "super proto-chain alias read has no producer SymbolId", .{});
                try self.addSyntheticRefInScope(reference, symbol_id, self.current_scope, .{ .read = true });
            }
            return reference;
        }

        /// 클래스 밖으로 옮긴 static 초기화 코드의 `super`. 부모가 선언된 이름이 아니면
        /// (`extends mk()`, 전역 이름) 그 자리에서 다시 읽을 바인딩이 없다. 식을 다시 평가하면
        /// 부모가 달라질 수도 있으므로, 이미 만들어진 클래스의 프로토타입에서 부모를 얻는다.
        fn buildEvaluatedHeritageBase(self: *Transformer, span: Span) Transformer.Error!?NodeIndex {
            if (!self.current_super_is_static or self.current_super_static_receiver == null) return null;
            if (self.active_class_super_parameter != null) return null;
            const heritage = self.current_super_class_old_idx;
            if (heritage.isNone()) return null;
            const is_name = self.ast.getNode(heritage).tag == .identifier_reference;
            if (is_name and (!self.semantic_edit_enabled or self.getSymbolIdAt(heritage) != null)) return null;
            const class_ref = try buildSuperReceiver(self, span);
            const global_ref = try es_helpers.makeGlobalRef(self, "globalThis");
            const object_ref = try es_helpers.makePropertyName(self, "Object");
            const global_object = try es_helpers.makeStaticMember(self, global_ref, object_ref, span);
            const get_proto = try es_helpers.makePropertyName(self, "getPrototypeOf");
            const callee = try es_helpers.makeStaticMember(self, global_object, get_proto, span);
            return try es_helpers.makeCallExpr(self, callee, &.{class_ref}, span);
        }

        /// V_OPT fix: es2020.zig (optional chain super lowering) 도 이 helper 를 호출해
        /// via_proto_chain / non-derived / is_static 분기를 일관되게 처리해야 한다.
        pub fn buildSuperBaseRef(self: *Transformer, span: Span) Transformer.Error!NodeIndex {
            if (try @import("../retained_field_arrow.zig").superBase(self, span)) |base| return base;
            // 객체 리터럴 메서드: home object 의 프로토타입 (#4729). 클래스 진입 시 비워진다.
            if (self.current_super_home_object) |home| {
                return @import("../object_super.zig").buildHomeProto(self, home, span);
            }
            const super_class_span = self.current_super_class orelse {
                // non-derived class — fallback to spec home object [[Prototype]]
                return buildNonDerivedSuperBase(self, span);
            };
            // V8: extends 가 non-identifier 일 때 raw text inline 대신 prototype chain 통해 참조
            if (self.current_super_via_proto_chain) {
                return buildSuperBaseViaProtoChain(self, super_class_span, span);
            }
            if (try buildEvaluatedHeritageBase(self, span)) |base| return base;
            if (self.current_super_is_static) {
                const class_ref = try self.makeCurrentClassSuperRef(super_class_span, self.current_super_class_old_idx, self.current_scope);
                try self.trackUserReadFromBinding(class_ref, self.current_super_class_old_idx, self.current_scope);
                return class_ref;
            }
            return buildPrototypeRef(self, super_class_span, self.current_super_class_old_idx, span);
        }

        pub fn buildSuperReceiver(self: *Transformer, span: Span) Transformer.Error!NodeIndex {
            if (try @import("../retained_field_arrow.zig").superReceiver(self, span)) |receiver| return receiver;
            if (self.current_super_static_receiver) |receiver_span| {
                if (try @import("../static_class_capture.zig").makeThisReference(self)) |capture| return capture;
                return self.makeCurrentClassRef(receiver_span);
            }
            // derived constructor body 안에서는 super() lowering 이 인스턴스를 _this 에 저장하므로
            // super.x / super.x = v 의 receiver 도 외부 `this` 가 아닌 _this 여야 한다 (#2022).
            if (self.super_call_this_alias) {
                return constructors.buildDerivedThis(self, span);
            }
            return makeThisOrAlias(self, span);
        }

        pub fn buildSuperPropGet(self: *Transformer, prop_arg: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            // V2/V5: current_super_class=null 인 non-derived 케이스도 lowering — buildSuperBaseRef
            // 가 Object.prototype / Function.prototype 으로 fallback.
            const helper = try es_helpers.makeRuntimeHelperRef(self, "__superGet");
            const base = try buildSuperBaseRef(self, span);
            const receiver = try buildSuperReceiver(self, span);
            self.runtime_helpers.super_get = true;
            return es_helpers.makeCallExpr(self, helper, &.{ base, prop_arg, receiver }, span);
        }

        pub fn buildSuperPropSet(self: *Transformer, prop_arg: NodeIndex, value: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const helper = try es_helpers.makeRuntimeHelperRef(self, "__superSet");
            const base = try buildSuperBaseRef(self, span);
            const receiver = try buildSuperReceiver(self, span);
            self.runtime_helpers.super_set = true;
            return es_helpers.makeCallExpr(self, helper, &.{ base, prop_arg, value, receiver }, span);
        }

        /// super.method → __superGet(Parent.prototype, "method", this)
        /// static_member_expression: extra = [object, property, flags]
        pub fn lowerSuperMember(self: *Transformer, node: Node) Transformer.Error!NodeIndex {
            const e = node.data.extra;
            const prop_idx: NodeIndex = self.readNodeIdx(e, 1);
            const span = node.span;
            return buildSuperPropGet(self, try makeStaticSuperPropArg(self, prop_idx), span);
        }

        /// computed_member_expression의 object가 super_expression인지 확인.
        /// super["prop"] 형태를 감지한다.
        pub fn isSuperComputedMember(self: *Transformer, node: Node) bool {
            const extras = self.ast.extra_data.items;
            const e = node.data.extra;
            if (e >= extras.len) return false;
            const obj: NodeIndex = @fromBackingInt(@intCast(extras[e]));
            return isSuperUnwrapped(self, obj);
        }

        /// super["prop"] → __superGet(Parent.prototype, "prop", this)
        pub fn lowerSuperComputedMember(self: *Transformer, node: Node) Transformer.Error!NodeIndex {
            const e = node.data.extra;
            const prop_idx: NodeIndex = self.readNodeIdx(e, 1);
            const span = node.span;
            return buildSuperPropGet(self, try self.visitNode(prop_idx), span);
        }

        /// #4244: destructuring assignment target 이 super member (`[super.x] = …`,
        /// `({a: super.x} = o)`) 일 때, generic `visitNode(target) = value` 는
        /// super.x 를 READ(`__superGet`)로 내려 `__superGet(...) = v` (Invalid LHS)
        /// 를 만든다. 대신 write helper(`__superSet(base, prop, value, receiver)`)로.
        /// target 이 super member 가 아니면 null (호출자가 generic 경로).
        pub fn trySuperAssignTarget(self: *Transformer, target_idx: NodeIndex, value: NodeIndex, span: Span) Transformer.Error!?NodeIndex {
            if (!self.needsSuperLowering()) return null;
            if (target_idx.isNone()) return null;
            const target = self.ast.getNode(target_idx);
            const is_computed = switch (target.tag) {
                .static_member_expression => false,
                .computed_member_expression => true,
                else => return null,
            };
            const te = target.data.extra;
            if (te >= self.ast.extra_data.items.len) return null;
            const obj_idx: NodeIndex = self.readNodeIdx(te, 0);
            if (!isSuperUnwrapped(self, obj_idx)) return null;
            const prop_idx: NodeIndex = self.readNodeIdx(te, 1);
            const prop_arg = if (is_computed)
                try self.visitNode(prop_idx)
            else
                try makeStaticSuperPropArg(self, prop_idx);
            return try buildSuperPropSet(self, prop_arg, value, span);
        }

        /// #4244: destructuring assignment target 트리에 super member 가 있는지
        /// (force-gate). destructuring 이 native(es2017+)라도 needsSuperLowering
        /// 활성이면 super member 가 READ-lowering 돼 Invalid LHS — lowering 을 강제해
        /// trySuperAssignTarget 경로로 보낸다. destructuringTargetHasPrivateField 동형.
        pub fn destructuringTargetHasSuper(self: *Transformer, node_idx: NodeIndex) bool {
            if (node_idx.isNone()) return false;
            const node = self.ast.getNode(node_idx);
            return switch (node.tag) {
                .static_member_expression, .computed_member_expression => blk: {
                    const e = node.data.extra;
                    if (e >= self.ast.extra_data.items.len) break :blk false;
                    const obj_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
                    break :blk isSuperUnwrapped(self, obj_idx);
                },
                .object_assignment_target, .array_assignment_target => blk: {
                    const start = node.data.list.start;
                    const len = node.data.list.len;
                    var i: u32 = 0;
                    while (i < len) : (i += 1) {
                        const child_raw = self.ast.extra_data.items[start + i];
                        if (destructuringTargetHasSuper(self, @fromBackingInt(@intCast(child_raw)))) break :blk true;
                    }
                    break :blk false;
                },
                .assignment_target_property_property => destructuringTargetHasSuper(self, node.data.binary.right),
                .assignment_target_with_default => destructuringTargetHasSuper(self, node.data.binary.left),
                // `[...super.x] = src` — rest 도 대입 좌변이다 (#4789).
                .assignment_target_rest => destructuringTargetHasSuper(self, node.data.unary.operand),
                else => false,
            };
        }

        /// super.x = v / super.x += v / super.x ||= v 를 receiver 보존 helper로 낮춘다.
        pub fn lowerSuperPropertyAssignment(self: *Transformer, node: Node) ?Transformer.Error!NodeIndex {
            const left_idx = node.data.binary.left;
            if (left_idx.isNone()) return null;
            const left = self.ast.getNode(left_idx);
            const is_computed = switch (left.tag) {
                .static_member_expression => false,
                .computed_member_expression => true,
                else => return null,
            };
            const le = left.data.extra;
            if (le >= self.ast.extra_data.items.len) return null;
            const obj_idx: NodeIndex = self.readNodeIdx(le, 0);
            if (!isSuperUnwrapped(self, obj_idx)) return null;

            const prop_idx: NodeIndex = self.readNodeIdx(le, 1);
            const op_kind: token_mod.Kind = @fromBackingInt(@intCast(node.data.binary.flags));
            const span = node.span;

            if (op_kind == .eq) {
                const prop_arg = if (is_computed)
                    try self.visitNode(prop_idx)
                else
                    try makeStaticSuperPropArg(self, prop_idx);
                const new_rhs = try self.visitNode(node.data.binary.right);
                return buildSuperPropSet(self, prop_arg, new_rhs, span);
            }

            const prop_ref = try makeSuperPropRefForAssignment(self, prop_idx, is_computed, span);

            if (op_kind == .question2_eq or op_kind == .pipe2_eq or op_kind == .amp2_eq) {
                const get_read = try buildSuperPropGet(self, prop_ref.read, span);
                const new_rhs = try self.visitNode(node.data.binary.right);
                const set_call = try buildSuperPropSet(self, prop_ref.write, new_rhs, span);

                if (op_kind == .pipe2_eq or op_kind == .amp2_eq) {
                    const logical_op: token_mod.Kind = if (op_kind == .pipe2_eq) .pipe2 else .amp2;
                    const logical = try self.ast.addNode(.{
                        .tag = .logical_expression,
                        .span = span,
                        .data = .{ .binary = .{ .left = get_read, .right = set_call, .flags = @backingInt(logical_op) } },
                    });
                    return wrapSuperPropInit(self, prop_ref, logical, span);
                }

                if (self.options.unsupported.nullish_coalescing) {
                    const read_capture = try es_helpers.captureToTempWithIdentity(self, get_read, span);
                    const capture_temp = try beginSuperTemp(
                        self,
                        read_capture.span,
                        span,
                        read_capture.symbol_id,
                        read_capture.temp_counter_index orelse return giveUp(self, "super capture has no allocator slot", .{}),
                    );
                    if (read_capture.symbol_id == null) {
                        const capture_assignment = self.ast.getNode(read_capture.paren_assign);
                        try registerSuperTempRef(self, capture_temp, capture_assignment.data.binary.left, .{ .write = true });
                    }
                    const neq_null = try es_helpers.makeNeqNull(self, read_capture.paren_assign, span);
                    const get_value = try makeSuperTempRef(self, capture_temp, span, .{ .read = true });
                    const cond = try self.ast.addNode(.{
                        .tag = .conditional_expression,
                        .span = span,
                        .data = .{ .ternary = .{ .a = neq_null, .b = get_value, .c = set_call } },
                    });
                    return wrapSuperPropInit(self, prop_ref, cond, span);
                }
                const logical = try self.ast.addNode(.{
                    .tag = .logical_expression,
                    .span = span,
                    .data = .{ .binary = .{ .left = get_read, .right = set_call, .flags = @backingInt(token_mod.Kind.question2) } },
                });
                return wrapSuperPropInit(self, prop_ref, logical, span);
            }

            if (compoundAssignBaseOp(node.data.binary.flags)) |bin_op| {
                const get_call = try buildSuperPropGet(self, prop_ref.read, span);
                const new_rhs = try self.visitNode(node.data.binary.right);
                const computed = if (bin_op == @backingInt(token_mod.Kind.star2) and self.options.unsupported.exponentiation)
                    try es_helpers.makeMathPowCall(self, get_call, new_rhs, span)
                else
                    try self.ast.addNode(.{
                        .tag = .binary_expression,
                        .span = span,
                        .data = .{ .binary = .{ .left = get_call, .right = new_rhs, .flags = bin_op } },
                    });
                const set_call = try buildSuperPropSet(self, prop_ref.write, computed, span);
                return wrapSuperPropInit(self, prop_ref, set_call, span);
            }

            return null;
        }

        /// super.x++ / --super[x] 도 get/set helper로 낮춘다.
        pub fn lowerSuperPropertyUpdate(self: *Transformer, node: Node, op_flags: u32, span: Span) ?Transformer.Error!NodeIndex {
            const is_computed = switch (node.tag) {
                .static_member_expression => false,
                .computed_member_expression => true,
                else => return null,
            };
            const e = node.data.extra;
            if (e >= self.ast.extra_data.items.len) return null;
            const obj_idx: NodeIndex = self.readNodeIdx(e, 0);
            if (!isSuperUnwrapped(self, obj_idx)) return null;

            const op_kind = op_flags & 0xff;
            const is_increment = (op_kind == @backingInt(token_mod.Kind.plus2));
            const is_postfix = (op_flags & ast_mod.UnaryFlags.postfix) != 0;
            const bin_op: u16 = if (is_increment) @backingInt(token_mod.Kind.plus) else @backingInt(token_mod.Kind.minus);
            const prop_ref = try makeSuperPropRefForAssignment(self, self.readNodeIdx(e, 1), is_computed, span);

            if (is_postfix) {
                const scratch_top = self.scratch.items.len;
                defer self.scratch.shrinkRetainingCapacity(scratch_top);

                const temp_span = try es_helpers.makeTempVarSpan(self);
                const temp = try beginSuperTemp(self, temp_span, span, null, self.temp_var_counter - 1);
                const get_call = try buildSuperPropGet(self, prop_ref.read, span);
                const tmp_lhs = try makeSuperTempRef(self, temp, span, .{ .write = true });
                const init_old = try self.ast.addNode(.{
                    .tag = .assignment_expression,
                    .span = span,
                    .data = .{ .binary = .{ .left = tmp_lhs, .right = get_call, .flags = @backingInt(token_mod.Kind.eq) } },
                });
                try self.scratch.append(self.allocator, init_old);

                const computed = try self.ast.addNode(.{
                    .tag = .binary_expression,
                    .span = span,
                    .data = .{ .binary = .{
                        .left = try makeSuperTempRef(self, temp, span, .{ .read = true }),
                        .right = try es_helpers.makeNumericLiteral(self, 1),
                        .flags = bin_op,
                    } },
                });
                try self.scratch.append(self.allocator, try buildSuperPropSet(self, prop_ref.write, computed, span));
                try self.scratch.append(self.allocator, try makeSuperTempRef(self, temp, span, .{ .read = true }));

                const seq_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
                const seq = try self.ast.addNode(.{
                    .tag = .sequence_expression,
                    .span = span,
                    .data = .{ .list = seq_list },
                });
                return wrapSuperPropInit(self, prop_ref, seq, span);
            }

            const get_call = try buildSuperPropGet(self, prop_ref.read, span);
            const computed = try self.ast.addNode(.{
                .tag = .binary_expression,
                .span = span,
                .data = .{ .binary = .{ .left = get_call, .right = try es_helpers.makeNumericLiteral(self, 1), .flags = bin_op } },
            });
            const set_call = try buildSuperPropSet(self, prop_ref.write, computed, span);
            return wrapSuperPropInit(self, prop_ref, set_call, span);
        }

        /// call_expression의 callee가 super["method"] 인지 확인.
        pub fn isSuperComputedMethodCall(self: *Transformer, node: Node) bool {
            const extras = self.ast.extra_data.items;
            const e = node.data.extra;
            if (e >= extras.len) return false;
            const callee: NodeIndex = @fromBackingInt(@intCast(extras[e]));
            if (callee.isNone()) return false;
            const callee_node = self.ast.getNode(callee);
            if (callee_node.tag != .computed_member_expression) return false;
            const me = callee_node.data.extra;
            if (me >= extras.len) return false;
            const obj: NodeIndex = @fromBackingInt(@intCast(extras[me]));
            return isSuperUnwrapped(self, obj);
        }

        /// super["method"](args) → Parent.prototype["method"].call(this, args)
        /// static method 안에서는 Parent["method"].call(this, args)
        /// V2/V5: non-derived class 도 lowering — buildSuperBaseRef fallback.
        pub fn lowerSuperComputedMethodCall(self: *Transformer, node: Node) Transformer.Error!NodeIndex {
            const e = node.data.extra;
            const callee_idx: NodeIndex = self.readNodeIdx(e, 0);
            const args_start = self.readU32(e, 1);
            const args_len = self.readU32(e, 2);
            const span = node.span;

            const callee_node = self.ast.getNode(callee_idx);
            const ce = callee_node.data.extra;
            const method_prop_idx: NodeIndex = self.readNodeIdx(ce, 1);

            const method_member = if (@import("../retained_field_arrow.zig").activeSuper(self))
                try buildSuperPropGet(self, try self.visitNode(method_prop_idx), span)
            else member: {
                const super_base = try buildSuperBaseRef(self, span);
                const new_method_prop = try self.visitNode(method_prop_idx);
                break :member try es_helpers.makeComputedMember(self, super_base, new_method_prop, span);
            };

            const call_callee = try makeCallMember(self, node, method_member, span);

            const this_node = try buildSuperReceiver(self, span);

            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);
            try self.scratch.append(self.allocator, this_node);
            {
                var i_loop: u32 = 0;
                while (i_loop < args_len) : (i_loop += 1) {
                    const raw_idx = self.ast.extra_data.items[args_start + i_loop];
                    const new_arg = try self.visitNode(@fromBackingInt(@intCast(raw_idx)));
                    if (!new_arg.isNone()) {
                        try self.scratch.append(self.allocator, new_arg);
                    }
                }
            }

            const new_args = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            const new_extra = try self.ast.addExtras(&.{
                @backingInt(call_callee), new_args.start, new_args.len, 0,
            });
            return self.ast.addNode(.{
                .tag = .call_expression,
                .span = span,
                .data = .{ .extra = new_extra },
            });
        }

        // ================================================================
        // 내부 헬퍼
        // ================================================================

        /// arrow function 내부이면 _this, 아니면 this 노드 생성.
        /// super() / super.method() 변환에서 공통 사용.
        fn makeThisOrAlias(self: *Transformer, span: Span) Transformer.Error!NodeIndex {
            if (self.options.unsupported.arrow and self.arrow_this_depth > 0) {
                self.needs_this_var = true;
                const ref = try es_helpers.makeSyntheticRef(self, "_this");
                try self.trackLexicalCaptureRef(ref, .none, .this_value);
                return ref;
            }
            return self.ast.addNode(.{
                .tag = .this_expression,
                .span = span,
                .data = .{ .none = 0 },
            });
        }
    };
}
