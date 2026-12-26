//! ES2020 다운레벨링: ?? (nullish coalescing) + ?. (optional chaining)
//!
//! --target < es2020 일 때 활성화.
//! ?? → a != null ? a : b
//! ?. → a == null ? void 0 : a.b
//!
//! 스펙:
//! - ?? : https://tc39.es/ecma262/#sec-nullish-coalescing-operator (ES2020, TC39 Stage 4: 2020-01)
//!         https://github.com/tc39/proposal-nullish-coalescing
//! - ?. : https://tc39.es/ecma262/#sec-optional-chains (ES2020, TC39 Stage 4: 2020-01)
//!         https://github.com/tc39/proposal-optional-chaining
//!
//! 참고:
//! - esbuild: internal/js_parser/js_parser_lower.go (lowerNullishCoalescing, lowerOptionalChain)
//! - oxc: crates/oxc_transformer/src/es2020/

const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const ast_mod = @import("../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Ast = ast_mod.Ast;
const token_mod = @import("../lexer/token.zig");
const Span = token_mod.Span;
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const SymbolId = @import("../semantic/symbol.zig").SymbolId;
const helpers = @import("es_helpers.zig");
const es2015_class = @import("es2015_class.zig");

/// Transformer 타입 (순환 import 방지를 위해 generic)
pub fn ES2020(comptime Transformer: type) type {
    return struct {
        const TempIdentity = struct {
            symbol_id: SymbolId,
            reference_scope: ScopeId,
        };

        const TempIdentityScopes = struct {
            reservation_scope: ScopeId,
            reference_scope: ScopeId,
        };

        const TrackedTempCapture = struct {
            span: Span,
            paren_assign: NodeIndex,
            identity: ?TempIdentity,
            producer_id: u64,
        };

        /// Reserve a producer-owned identity as soon as an optional-chain or
        /// nullish temp is allocated in a stable output scope. Generator state
        /// machines already know the wrapper var owner; only reference scopes
        /// need relocation when the callback is assembled.
        fn reserveTempIdentity(
            self: *Transformer,
            name_span: Span,
            declaration_span: Span,
            counter_index: u32,
            producer_id: u64,
        ) Transformer.Error!?TempIdentity {
            const scopes = knownTempIdentityScopes(self) orelse return null;
            const symbol_id = try self.reserveSyntheticTempSymbolForProducerInScope(
                producer_id,
                name_span,
                declaration_span,
                scopes.reservation_scope,
            ) orelse
                return giveUp(self, "known-scope ES2020 temp identity reservation returned no SymbolId", .{});
            const slot = try self.temp_symbol_ids_by_counter.getOrPut(self.allocator, counter_index);
            if (slot.found_existing and slot.value_ptr.* != @backingInt(symbol_id))
                return giveUp(self, "known-scope ES2020 producer changed its exact SymbolId", .{});
            slot.value_ptr.* = @backingInt(symbol_id);
            return .{ .symbol_id = symbol_id, .reference_scope = scopes.reference_scope };
        }

        fn knownTempIdentityScopes(self: *Transformer) ?TempIdentityScopes {
            if (!self.semantic_edit_enabled or self.current_scope.isNone() or self.static_field_initializer_depth > 0)
                return null;
            if (self.loweredParameterEnvironmentOutputScope(self.current_scope)) |parameter_output_scope|
                return .{ .reservation_scope = parameter_output_scope, .reference_scope = parameter_output_scope };

            // Async-arrow parameters may be visited while their state machine
            // is active. The wrapper keeps the source arrow's function ScopeId;
            // when this is the exact formal-parameter owner and dynamic lookup
            // did not retain native parameters, that output scope is known even
            // if the generic parameter-scope resolver cannot pair the scopes.
            if (self.state_machine_depth > 0 and
                !self.native_parameter_list_retained_for_dynamic_lookup and
                !self.lowered_parameter_temp_output_owner.isNone())
            {
                const owner = self.lowered_parameter_temp_output_owner;
                const owner_node = self.ast.getNode(owner);
                if (owner_node.tag == .arrow_function_expression) {
                    const flags = self.readU32(owner_node.data.extra, ast_mod.ArrowExtra.flags);
                    const params = self.ast.readExtraNode(owner_node.data.extra, ast_mod.ArrowExtra.params);
                    const parameter_scope = self.transformed_scope_owner_map.get(@backingInt(params)) orelse
                        self.scope_owner_map.get(@backingInt(params));
                    const output_scope = self.originalFunctionScope(owner);
                    if ((flags & ast_mod.ArrowFlags.is_async) != 0 and self.options.unsupported.async_await and
                        parameter_scope != null and !output_scope.isNone() and
                        (parameter_scope.? == @backingInt(self.current_scope) or output_scope == self.current_scope))
                    {
                        return .{ .reservation_scope = output_scope, .reference_scope = output_scope };
                    }
                }
            }

            if (self.state_machine_depth > 0 and !self.generator_state_machine_scope.isNone() and
                self.nearestVarScope(self.current_scope) == self.generator_state_machine_scope)
            {
                const reservation_scope = self.nearestVarScope(self.current_scope);
                if (reservation_scope.isNone()) return null;
                return .{
                    .reservation_scope = reservation_scope,
                    .reference_scope = self.current_scope,
                };
            }

            // Pass 2 visits lowered defaults under the source function scope,
            // while the scope owner map still points at its parameter scope.
            // A synchronous output owner is already stable and can reserve its
            // exact SymbolId before the default expression is rewritten.
            if (self.state_machine_depth == 0 and self.options.unsupported.default_params and
                !self.native_parameter_list_retained_for_dynamic_lookup and
                !self.lowered_parameter_temp_output_owner.isNone())
            {
                const output_scope = self.originalFunctionScope(self.lowered_parameter_temp_output_owner);
                if (!output_scope.isNone() and !self.syntheticTempOutputScopeIsDeferred(output_scope))
                    return .{ .reservation_scope = output_scope, .reference_scope = output_scope };
            }

            if (self.state_machine_depth == 0 and self.options.unsupported.default_params and
                !self.native_parameter_list_retained_for_dynamic_lookup)
            {
                if (functionOwnerForScope(self, self.current_scope)) |owner| {
                    if (!functionOwnerNeedsLoweredScope(self, owner))
                        return .{ .reservation_scope = self.current_scope, .reference_scope = self.current_scope };
                }
            }

            if (self.syntheticTempOutputScopeIsDeferred(self.current_scope)) return null;
            return .{ .reservation_scope = @import("class_strict_context.zig").temporaryScope(self), .reference_scope = self.current_scope };
        }

        fn functionOwnerForScope(self: *Transformer, scope: ScopeId) ?NodeIndex {
            if (scope.isNone()) return null;
            const scope_raw = @backingInt(scope);
            var found: ?NodeIndex = null;
            var owners = self.scope_owner_map.iterator();
            while (owners.next()) |entry| {
                if (entry.value_ptr.* != scope_raw or entry.key_ptr.* >= self.ast.nodes.items.len) continue;
                const owner: NodeIndex = @fromBackingInt(@intCast(entry.key_ptr.*));
                switch (self.ast.getNode(owner).tag) {
                    .function_declaration, .function_expression, .function, .method_definition, .arrow_function_expression => {},
                    else => continue,
                }
                if (found) |existing| {
                    if (existing != owner) return null;
                } else found = owner;
            }
            return found;
        }

        fn functionOwnerNeedsLoweredScope(self: *Transformer, owner: NodeIndex) bool {
            const node = self.ast.getNode(owner);
            return switch (node.tag) {
                .function_declaration, .function_expression, .function => blk: {
                    const flags = self.readU32(node.data.extra, ast_mod.FunctionExtra.flags);
                    break :blk ((flags & ast_mod.FunctionFlags.is_async) != 0 and self.options.unsupported.async_await) or
                        ((flags & (ast_mod.FunctionFlags.is_async | ast_mod.FunctionFlags.is_generator)) ==
                            (ast_mod.FunctionFlags.is_async | ast_mod.FunctionFlags.is_generator) and self.options.unsupported.async_generator) or
                        ((flags & ast_mod.FunctionFlags.is_generator) != 0 and self.options.unsupported.generator);
                },
                .method_definition => blk: {
                    const flags = self.readU32(node.data.extra, ast_mod.MethodExtra.flags);
                    break :blk ((flags & ast_mod.MethodFlags.is_async) != 0 and self.options.unsupported.async_await) or
                        ((flags & (ast_mod.MethodFlags.is_async | ast_mod.MethodFlags.is_generator)) ==
                            (ast_mod.MethodFlags.is_async | ast_mod.MethodFlags.is_generator) and self.options.unsupported.async_generator) or
                        ((flags & ast_mod.MethodFlags.is_generator) != 0 and self.options.unsupported.generator);
                },
                .arrow_function_expression => (self.readU32(node.data.extra, ast_mod.ArrowExtra.flags) & ast_mod.ArrowFlags.is_async) != 0 and
                    self.options.unsupported.async_await,
                else => true,
            };
        }

        fn trackTempReference(
            self: *Transformer,
            name_span: Span,
            _: Span,
            ref: NodeIndex,
            flags: @import("../semantic/symbol.zig").ReferenceFlags,
            identity: ?TempIdentity,
            producer_id: u64,
        ) Transformer.Error!void {
            if (identity) |exact| {
                return self.addSyntheticRefInScope(ref, exact.symbol_id, exact.reference_scope, flags);
            }
            if (knownTempIdentityScopes(self) != null)
                return giveUp(self, "known-scope ES2020 temp reference is missing its producer SymbolId", .{});
            const deferred = self.static_field_initializer_depth > 0 or
                (!self.current_scope.isNone() and self.syntheticTempOutputScopeIsDeferred(self.current_scope));
            if (deferred) {
                if (producer_id == 0)
                    return giveUp(self, "deferred ES2020 temp reference has no producer identity", .{});
                try self.trackCapturedTempReference(producer_id, name_span, ref, self.current_scope, flags);
            } else {
                try self.trackHoistedTempRefByProducerIdInScope(
                    producer_id,
                    name_span,
                    ref,
                    self.current_scope,
                    flags,
                );
            }
        }

        fn captureTrackedTemp(self: *Transformer, value: NodeIndex, span: Span) Transformer.Error!TrackedTempCapture {
            const name_span = try helpers.makeTempVarSpan(self);
            const counter_index = self.temp_var_counter - 1;
            const producer_id = self.temp_producer_id_by_counter.get(counter_index) orelse
                return giveUp(self, "ES2020 temp allocator did not retain its producer identity", .{});
            const identity = try reserveTempIdentity(self, name_span, span, counter_index, producer_id);
            const left = try helpers.makeTempVarRef(self, name_span, span);
            const assignment = try helpers.makeAssignExpr(self, left, value, span, @backingInt(token_mod.Kind.eq));
            try trackTempReference(self, name_span, span, left, .{ .write = true }, identity, producer_id);
            return .{ .span = name_span, .paren_assign = assignment, .identity = identity, .producer_id = producer_id };
        }

        fn readTrackedTemp(self: *Transformer, capture: TrackedTempCapture, node_span: Span) Transformer.Error!NodeIndex {
            const ref = try helpers.makeTempVarRef(self, capture.span, node_span);
            try trackTempReference(self, capture.span, node_span, ref, .{ .read = true }, capture.identity, capture.producer_id);
            return ref;
        }

        /// Whether a visited name may be written twice. Visiting can turn it into a
        /// call, such as the check that a captured `let` is already initialized;
        /// that belongs in a temp.
        fn isRepeatableRead(self: *const Transformer, visited: NodeIndex) bool {
            return Node.Tag.dataKind(self.ast.getNode(visited).tag) == .leaf;
        }

        fn isUnresolvedSourceIdentifierReference(self: *const Transformer, node_idx: NodeIndex) bool {
            if (node_idx.isNone() or @backingInt(node_idx) >= self.ast.nodes.items.len) return false;
            const raw_idx = @backingInt(node_idx);
            const node = self.ast.getNode(node_idx);
            if (node.tag != .identifier_reference) return false;
            if (self.unresolved_reference_nodes) |nodes| return nodes.contains(raw_idx);
            if (raw_idx >= self.parser_node_count) return false;
            const symbol_index: usize = @intCast(raw_idx);
            if (symbol_index >= self.symbol_ids.items.len or self.symbol_ids.items[symbol_index] != null)
                return false;
            const unresolved = self.unresolved_references orelse return false;
            return unresolved.contains(self.ast.getText(node.span));
        }

        /// `a ?? b` → `a != null ? a : b`
        pub fn lowerNullishCoalescing(self: *Transformer, node: Node) Transformer.Error!NodeIndex {
            return lowerNullishCoalescingForSource(self, .none, node);
        }

        pub fn lowerNullishCoalescingForSource(self: *Transformer, source_node: NodeIndex, node: Node) Transformer.Error!NodeIndex {
            const composition = @import("optional_nullish_composition.zig");
            const selected = if (self.optional_nullish_source) |source| composition.input(source, source_node) else null;
            var capture: composition.Capture = .{ .left = node.data.binary.left };
            const old_left_idx = node.data.binary.left;
            const simple = helpers.isSimpleIdentifier(self, old_left_idx);

            const new_left = blk: {
                const previous = self.optional_nullish_capture;
                defer self.optional_nullish_capture = previous;
                if (selected != null) self.optional_nullish_capture = &capture;
                break :blk try self.visitNode(old_left_idx);
            };
            const new_right = try self.visitNode(node.data.binary.right);

            const null_span = try self.ast.addString("null");
            const null_node = try self.ast.addNode(.{
                .tag = .null_literal,
                .span = null_span,
                .data = .{ .none = 0 },
            });

            if (simple and isRepeatableRead(self, new_left)) {
                const left_copy = try self.ast.addNode(self.ast.getNode(new_left));
                try self.copySymbolId(new_left, left_copy);
                try self.trackNullishIdentifierCopies(new_left, left_copy);
                const neq_null = try self.ast.addNode(.{
                    .tag = .binary_expression,
                    .span = node.span,
                    .data = .{ .binary = .{
                        .left = new_left,
                        .right = null_node,
                        .flags = @backingInt(token_mod.Kind.neq),
                    } },
                });
                return self.ast.addNode(.{
                    .tag = .conditional_expression,
                    .span = node.span,
                    .data = .{ .ternary = .{ .a = neq_null, .b = left_copy, .c = new_right } },
                });
            } else {
                const temp_span = try helpers.makeTempVarSpan(self);
                const counter_index = self.temp_var_counter - 1;
                const producer_id = self.temp_producer_id_by_counter.get(counter_index) orelse
                    return giveUp(self, "ES2020 temp allocator did not retain its producer identity", .{});
                const identity = try reserveTempIdentity(self, temp_span, node.span, counter_index, producer_id);
                const temp_ref1 = try helpers.makeTempVarRef(self, temp_span, node.span);
                try trackTempReference(self, temp_span, node.span, temp_ref1, .{ .write = true }, identity, producer_id);
                const assign_node = try self.ast.addNode(.{
                    .tag = .assignment_expression,
                    .span = node.span,
                    .data = .{ .binary = .{
                        .left = temp_ref1,
                        .right = new_left,
                        .flags = @backingInt(token_mod.Kind.eq),
                    } },
                });
                const neq_null = try self.ast.addNode(.{
                    .tag = .binary_expression,
                    .span = node.span,
                    .data = .{ .binary = .{
                        .left = assign_node,
                        .right = null_node,
                        .flags = @backingInt(token_mod.Kind.neq),
                    } },
                });
                const temp_ref2 = try helpers.makeTempVarRef(self, temp_span, node.span);
                try trackTempReference(self, temp_span, node.span, temp_ref2, .{ .read = true }, identity, producer_id);
                const result = try self.ast.addNode(.{
                    .tag = .conditional_expression,
                    .span = node.span,
                    .data = .{ .ternary = .{ .a = neq_null, .b = temp_ref2, .c = new_right } },
                });
                if (selected) |source_input| {
                    if (!capture.invalid and capture.inner != null and capture.inner.?.result == new_left and identity != null) {
                        try self.optional_nullish_applications.append(self.allocator, .{
                            .input = source_input,
                            .inner = capture.inner.?,
                            .right = new_right,
                            .result = result,
                            .producer = producer_id,
                            .sid = @backingInt(identity.?.symbol_id),
                            .write = temp_ref1,
                            .read = temp_ref2,
                            .scope = self.current_scope,
                        });
                    }
                }
                return result;
            }
        }

        // ================================================================
        // Optional chaining
        // ================================================================

        pub fn findOptionalChainBase(self: *const Transformer, node: Node) ?NodeIndex {
            var current = node;
            while (true) {
                if (hasOptionalFlag(self, current)) return getChainObject(self, current);
                switch (current.tag) {
                    .static_member_expression, .computed_member_expression, .private_field_expression, .call_expression => {
                        const obj_idx = getChainObject(self, current);
                        if (obj_idx.isNone()) return null;
                        current = self.ast.getNode(obj_idx);
                    },
                    else => return null,
                }
            }
        }

        /// optional chain lowering 컨텍스트.
        /// `.normal`: short-circuit 시 `void 0` 반환.
        /// `.delete`: short-circuit 시 `true` 반환, 본 체인 마지막 access는 `delete` 로 감쌈.
        ///   `delete a?.b` 가 `delete (cond ? void 0 : a.b)` 로 변환되면 ConditionalExpression
        ///   결과에 delete 가 적용되어 Reference 가 아니므로 실제 삭제가 일어나지 않는 spec 함정 회피.
        pub const LowerCtx = enum { normal, delete };

        pub fn lowerOptionalChain(self: *Transformer, node: Node, base_idx: NodeIndex) Transformer.Error!NodeIndex {
            return lowerOptionalChainCtx(self, node, base_idx, .normal);
        }

        pub fn lowerOptionalChainCtx(
            self: *Transformer,
            node: Node,
            base_idx: NodeIndex,
            ctx: LowerCtx,
        ) Transformer.Error!NodeIndex {
            // `import * as ns` is always there: `ns?.f` is `ns.f`.
            if (ctx == .normal) if (innermostOptionalLink(self, node)) |link| {
                const base = getChainObject(self, link);
                if (helpers.isNamespaceImport(self, base)) return self.visitNode(try stripOptionalAtBase(self, node, base));
            };
            if (callsThroughOptionalReceiver(self, node)) {
                if (try lowerInnermostOptionalFirst(self, node, ctx)) |result| return result;
            }
            if (ctx == .normal) {
                if (findOptionalMemberInvocationReceiverBase(self, node)) |receiver_base| {
                    return lowerOptionalMemberInvocationAfterReceiver(self, node, receiver_base, ctx);
                }
            }

            // A later optional call can continue a method call that already
            // started an optional chain. Let that first source-rooted method
            // call own the complete chain so a short-circuit skips ordinary
            // member tails before later optional calls (for example,
            // `receiver?.method?.().next?.()`).
            const effective_base_idx = if (ctx == .normal)
                findInnermostOptionalMemberCallBase(self, node) orelse base_idx
            else
                base_idx;

            // chain base 가 (wrapped) super 면 optional 검사 무의미 — super 는 항상 정의되어 있다.
            // 일반 capture 경로는 base_idx 를 visit 해서 raw `super` 를 temp 에 대입 → syntax error.
            // optional flag 만 벗겨내고 정상 super lowering 으로 우회 (#2034).
            if (ctx == .normal and isSuperExpression(self, effective_base_idx)) {
                const stripped = try stripOptionalAtBase(self, node, effective_base_idx);
                return self.visitNode(stripped);
            }

            const optional_member_call = if (ctx == .normal)
                try prepareOptionalMemberCall(self, node, effective_base_idx)
            else
                null;
            if (optional_member_call) |mc| {
                if (mc.full_result) |result| return result;
            }

            // An unresolved source name can invoke a global accessor. Capture
            // that root once so the null check and property read share one value.
            const simple = optional_member_call == null and
                helpers.isSimpleIdentifier(self, effective_base_idx) and
                !isUnresolvedSourceIdentifierReference(self, effective_base_idx);
            const visited_base = if (optional_member_call) |mc| mc.null_check_base else try helpers.detachImport(self, try self.visitNode(effective_base_idx));

            var null_check_base: NodeIndex = undefined;
            var chain_base: NodeIndex = undefined;
            var composition_temp: ?TrackedTempCapture = null;

            if (optional_member_call) |mc| {
                null_check_base = mc.null_check_base;
                chain_base = mc.chain_base;
            } else if (simple and isRepeatableRead(self, visited_base)) {
                null_check_base = visited_base;
                chain_base = try helpers.cloneNode(self, visited_base);
                try self.duplicateUserReference(visited_base, chain_base);
            } else {
                const cap = try captureTrackedTemp(self, visited_base, node.span);
                composition_temp = cap;
                null_check_base = cap.paren_assign;
                chain_base = try readTrackedTemp(self, cap, node.span);
            }

            const rebuilt_chain = if (optional_member_call) |mc|
                try rebuildChainNodeWithOptionalMemberCallThis(self, node, chain_base, effective_base_idx, mc.receiver)
            else
                try rebuildChainNode(self, node, chain_base);
            const eq_null = try helpers.makeEqNull(self, null_check_base, node.span);

            const b_branch: NodeIndex, const c_branch: NodeIndex = switch (ctx) {
                .normal => .{ try helpers.makeVoidZero(self, node.span), rebuilt_chain },
                .delete => .{ try makeTrueLiteral(self, node.span), try makeDeleteOf(self, rebuilt_chain, node.span) },
            };

            const cond = try self.ast.addNode(.{
                .tag = .conditional_expression,
                .span = node.span,
                .data = .{ .ternary = .{ .a = eq_null, .b = b_branch, .c = c_branch } },
            });
            @import("optional_nullish_composition.zig").recordInner(self, node, .{
                .result = cond,
                .base = effective_base_idx,
                .visited_base = visited_base,
                .source_sid = self.getSymbolIdAt(effective_base_idx),
                .null_check = null_check_base,
                .chain_base = chain_base,
                .rebuilt = rebuilt_chain,
                .rebuilt_receiver = self.ast.readExtraNode(self.ast.getNode(rebuilt_chain).data.extra, 0),
                .rebuilt_key = self.ast.readExtraNode(self.ast.getNode(rebuilt_chain).data.extra, 1),
                .producer = if (composition_temp) |cap| cap.producer_id else 0,
                .sid = if (composition_temp) |cap| if (cap.identity) |identity| @backingInt(identity.symbol_id) else null else null,
                .write = if (composition_temp) |cap| self.ast.getNode(cap.paren_assign).data.binary.left else .none,
            });
            // 괄호로 감싸서 binary expression 안에서 우선순위 보장
            // 예: a?.b !== c?.d → (a == null ? void 0 : a.b) !== (c == null ? void 0 : c.d)
            return cond;
        }

        /// Find the earliest optional member boundary in the receiver of an
        /// optional method invocation. The null guard for that boundary must
        /// enclose the later method read and invocation too; lowering the
        /// receiver into a conditional expression first would read the method
        /// from `undefined` after the boundary short-circuits.
        fn findOptionalMemberInvocationReceiverBase(self: *const Transformer, root: Node) ?NodeIndex {
            if (root.tag != .call_expression) return null;
            const call_extra = root.data.extra;
            if (call_extra > self.ast.extra_data.items.len or self.ast.extra_data.items.len - call_extra < 4 or
                (self.readU32(call_extra, 3) & ast_mod.CallFlags.optional_chain) == 0) return null;
            const callee_idx = self.readNodeIdx(call_extra, 0);
            if (callee_idx.isNone() or @backingInt(callee_idx) >= self.ast.nodes.items.len) return null;
            const callee = self.ast.getNode(callee_idx);
            if (callee.tag != .static_member_expression and callee.tag != .computed_member_expression) return null;

            var current = self.readNodeIdx(callee.data.extra, 0);
            var receiver_base: ?NodeIndex = null;
            var remaining_nodes = self.ast.nodes.items.len;
            while (remaining_nodes > 0) : (remaining_nodes -= 1) {
                if (current.isNone() or @backingInt(current) >= self.ast.nodes.items.len) return null;
                const current_node = self.ast.getNode(current);
                switch (current_node.tag) {
                    .static_member_expression, .computed_member_expression, .private_field_expression => {
                        const extra = current_node.data.extra;
                        if (extra > self.ast.extra_data.items.len or self.ast.extra_data.items.len - extra < 3) return null;
                        if ((self.readU32(extra, 2) & ast_mod.MemberFlags.optional_chain) != 0) {
                            receiver_base = self.readNodeIdx(extra, 0);
                        }
                        current = self.readNodeIdx(extra, 0);
                    },
                    .call_expression => {
                        const extra = current_node.data.extra;
                        if (extra > self.ast.extra_data.items.len or self.ast.extra_data.items.len - extra < 4) return null;
                        current = self.readNodeIdx(extra, 0);
                    },
                    else => break,
                }
            }
            const base = receiver_base orelse return null;
            // A base that already contains an optional operation needs its
            // own short-circuit boundary preserved first. Keep it on the
            // existing recursive lowering path until that case is handled.
            if (hasOptionalChainSegment(self, base)) return null;
            return base;
        }

        fn lowerOptionalMemberInvocationAfterReceiver(
            self: *Transformer,
            root: Node,
            receiver_base: NodeIndex,
            ctx: LowerCtx,
        ) Transformer.Error!NodeIndex {
            const visited_base = try self.visitNode(receiver_base);
            const base_cap = try captureTrackedTemp(self, visited_base, root.span);
            const chain_base = try readTrackedTemp(self, base_cap, root.span);
            const rewritten = try replaceOptionalBoundaryWithTemp(self, root, receiver_base, chain_base);
            return guardChainTail(self, base_cap, rewritten, root.span, ctx);
        }

        /// Whether an optional call reads its function from an earlier optional part of the
        /// chain, as in `a?.b.c?.()` and `a.b?.()?.c?.()`. When that part is skipped, so is
        /// everything after it; reading `c` from its `undefined` would throw instead.
        fn callsThroughOptionalReceiver(self: *const Transformer, root: Node) bool {
            var current = root;
            while (true) {
                switch (current.tag) {
                    .static_member_expression, .computed_member_expression, .private_field_expression, .call_expression => {},
                    else => return false,
                }
                const next = getChainObject(self, current);
                if (next.isNone() or @backingInt(next) >= self.ast.nodes.items.len) return false;
                const next_node = self.ast.getNode(next);
                if (current.tag == .call_expression and hasOptionalFlag(self, current)) switch (next_node.tag) {
                    .static_member_expression, .computed_member_expression => if (hasOptionalChainSegment(self, getChainObject(self, next_node))) return true,
                    else => {},
                };
                current = next_node;
            }
        }

        /// Guard the first `?.` that runs and lower the rest of the chain inside that guard.
        /// Null leaves a chain that starts at `super` to its own path.
        fn lowerInnermostOptionalFirst(self: *Transformer, root: Node, ctx: LowerCtx) Transformer.Error!?NodeIndex {
            const link = innermostOptionalLink(self, root) orelse return null;
            const base = getChainObject(self, link);
            var source = base;
            while (getChainObjectOrNull(self, self.ast.getNode(source))) |object| source = object;
            if (isSuperExpression(self, source)) return null;

            const base_node = self.ast.getNode(base);
            var receiver: ?NodeIndex = null;
            const value = if (link.tag == .call_expression and
                (base_node.tag == .static_member_expression or base_node.tag == .computed_member_expression))
            method: {
                const extra = base_node.data.extra;
                const object = try captureTrackedTemp(self, try self.visitNode(self.readNodeIdx(extra, 0)), root.span);
                const property = try self.visitNode(self.readNodeIdx(extra, 1));
                receiver = try readTrackedTemp(self, object, root.span);
                const member_extra = try self.ast.addExtras(&.{ @backingInt(object.paren_assign), @backingInt(property), self.readU32(extra, 2) });
                break :method try self.ast.addNode(.{ .tag = base_node.tag, .span = base_node.span, .data = .{ .extra = member_extra } });
            } else try self.visitNode(base);

            const guarded = try captureTrackedTemp(self, value, root.span);
            const read = try readTrackedTemp(self, guarded, root.span);
            const resumed = if (receiver) |object| blk: {
                const args: ast_mod.NodeList = .{ .start = self.readU32(link.data.extra, 1), .len = self.readU32(link.data.extra, 2) };
                const method = try helpers.makeStaticMember(self, read, try helpers.makePropertyName(self, "call"), link.span);
                break :blk try helpers.makeCallExprPrepend(self, method, object, args, link.span);
            } else try optionalLinkOn(self, link, read);
            return try guardChainTail(self, guarded, try replaceChainLink(self, root, link, resumed), root.span, ctx);
        }

        fn getChainObjectOrNull(self: *const Transformer, node: Node) ?NodeIndex {
            return switch (node.tag) {
                .static_member_expression, .computed_member_expression, .private_field_expression, .call_expression => getChainObject(self, node),
                else => null,
            };
        }

        /// `(temp = value) == null ? void 0 : tail`, or `true` and a deleted tail for `delete`.
        fn guardChainTail(self: *Transformer, guarded: TrackedTempCapture, tail: NodeIndex, span: Span, ctx: LowerCtx) Transformer.Error!NodeIndex {
            const tail_node = self.ast.getNode(tail);
            const lowered = switch (ctx) {
                .normal => try self.visitNode(tail),
                .delete => if (findOptionalChainBase(self, tail_node)) |base|
                    try lowerOptionalChainCtx(self, tail_node, base, .delete)
                else
                    try makeDeleteOf(self, try self.visitNode(tail), span),
            };
            return self.ast.addNode(.{
                .tag = .conditional_expression,
                .span = span,
                .data = .{ .ternary = .{
                    .a = try helpers.makeEqNull(self, guarded.paren_assign, span),
                    .b = switch (ctx) {
                        .normal => try helpers.makeVoidZero(self, span),
                        .delete => try makeTrueLiteral(self, span),
                    },
                    .c = lowered,
                } },
            });
        }

        /// The `?.` of the chain that runs first, if the chain has one.
        pub fn innermostOptionalLink(self: *const Transformer, root: Node) ?Node {
            var link: ?Node = null;
            var current = root;
            while (true) {
                switch (current.tag) {
                    .static_member_expression, .computed_member_expression, .private_field_expression, .call_expression => {},
                    else => return link,
                }
                if (hasOptionalFlag(self, current)) link = current;
                const next = getChainObject(self, current);
                if (next.isNone() or @backingInt(next) >= self.ast.nodes.items.len) return link;
                current = self.ast.getNode(next);
            }
        }

        /// `link` on another object or callee, without its `?.`.
        pub fn optionalLinkOn(self: *Transformer, link: Node, object: NodeIndex) Transformer.Error!NodeIndex {
            const extra = link.data.extra;
            const next = if (link.tag == .call_expression)
                try self.ast.addExtras(&.{ @backingInt(object), self.readU32(extra, 1), self.readU32(extra, 2), self.readU32(extra, 3) & ~ast_mod.CallFlags.optional_chain })
            else
                try self.ast.addExtras(&.{ @backingInt(object), self.readU32(extra, 1), self.readU32(extra, 2) & ~ast_mod.MemberFlags.optional_chain });
            return self.ast.addNode(.{ .tag = link.tag, .span = link.span, .data = .{ .extra = next } });
        }

        /// The chain `root` with `replacement` in the place of `link`.
        pub fn replaceChainLink(self: *Transformer, root: Node, link: Node, replacement: NodeIndex) Transformer.Error!NodeIndex {
            const extra = root.data.extra;
            if (root.tag == link.tag and extra == link.data.extra) return replacement;
            const object = try replaceChainLink(self, self.ast.getNode(self.readNodeIdx(extra, 0)), link, replacement);
            const next = if (root.tag == .call_expression)
                try self.ast.addExtras(&.{ @backingInt(object), self.readU32(extra, 1), self.readU32(extra, 2), self.readU32(extra, 3) })
            else
                try self.ast.addExtras(&.{ @backingInt(object), self.readU32(extra, 1), self.readU32(extra, 2) });
            return self.ast.addNode(.{ .tag = root.tag, .span = root.span, .data = .{ .extra = next } });
        }

        fn replaceOptionalBoundaryWithTemp(
            self: *Transformer,
            node: Node,
            receiver_base: NodeIndex,
            chain_base: NodeIndex,
        ) Transformer.Error!NodeIndex {
            switch (node.tag) {
                .static_member_expression, .computed_member_expression, .private_field_expression => {
                    const extra = node.data.extra;
                    const old_obj = self.readNodeIdx(extra, 0);
                    const prop = self.readNodeIdx(extra, 1);
                    const flags = self.readU32(extra, 2);
                    if (old_obj == receiver_base and (flags & ast_mod.MemberFlags.optional_chain) != 0) {
                        const new_flags = flags & ~ast_mod.MemberFlags.optional_chain;
                        const new_extra = try self.ast.addExtras(&.{ @backingInt(chain_base), @backingInt(prop), new_flags });
                        return self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = .{ .extra = new_extra } });
                    }
                    const new_obj = try replaceOptionalBoundaryWithTemp(self, self.ast.getNode(old_obj), receiver_base, chain_base);
                    const new_extra = try self.ast.addExtras(&.{ @backingInt(new_obj), @backingInt(prop), flags });
                    return self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = .{ .extra = new_extra } });
                },
                .call_expression => {
                    const extra = node.data.extra;
                    const old_callee = self.readNodeIdx(extra, 0);
                    const args_start = self.readU32(extra, 1);
                    const args_len = self.readU32(extra, 2);
                    const flags = self.readU32(extra, 3);
                    if (old_callee == receiver_base and (flags & ast_mod.CallFlags.optional_chain) != 0) {
                        const new_extra = try self.ast.addExtras(&.{ @backingInt(chain_base), args_start, args_len, flags & ~ast_mod.CallFlags.optional_chain });
                        return self.ast.addNode(.{ .tag = .call_expression, .span = node.span, .data = .{ .extra = new_extra } });
                    }
                    const new_callee = try replaceOptionalBoundaryWithTemp(self, self.ast.getNode(old_callee), receiver_base, chain_base);
                    const new_extra = try self.ast.addExtras(&.{ @backingInt(new_callee), args_start, args_len, flags });
                    return self.ast.addNode(.{ .tag = .call_expression, .span = node.span, .data = .{ .extra = new_extra } });
                },
                else => unreachable,
            }
        }

        /// `prepareOptionalMemberCall` 의 두 가지 반환 모드.
        /// - `full_result == null`: caller 가 `null_check_base/chain_base/receiver` 를 사용해 outer ternary 를 마저 만든다.
        /// - `full_result != null`: lowering 이 모두 끝난 단일 expression 으로, caller 는 그대로 반환한다.
        const OptionalMemberCall = struct {
            null_check_base: NodeIndex,
            chain_base: NodeIndex,
            receiver: NodeIndex,
            full_result: ?NodeIndex = null,
        };

        fn prepareOptionalMemberCall(self: *Transformer, root: Node, base_idx: NodeIndex) Transformer.Error!?OptionalMemberCall {
            if (!isOptionalCallBase(self, root, base_idx)) return null;

            const base = self.ast.getNode(base_idx);
            switch (base.tag) {
                .static_member_expression, .computed_member_expression => {},
                else => return null,
            }

            const e = base.data.extra;
            const old_obj = self.readNodeIdx(e, 0);
            const old_prop = self.readNodeIdx(e, 1);
            const flags = self.readU32(e, 2);

            if ((flags & ast_mod.MemberFlags.optional_chain) != 0) {
                if (try lowerOptionalReceiverMethodCall(self, root, base_idx, old_obj, old_prop, flags)) |result| {
                    return .{
                        .null_check_base = result,
                        .chain_base = result,
                        .receiver = result,
                        .full_result = result,
                    };
                }
                return null;
            }

            if (isSuperExpression(self, old_obj)) {
                const member = try makeSuperMethodMember(self, base.tag, old_prop, flags, root.span);
                const cap = try captureTrackedTemp(self, member, root.span);
                return .{
                    .null_check_base = cap.paren_assign,
                    .chain_base = try readTrackedTemp(self, cap, root.span),
                    .receiver = try makeThisOrAlias(self, root.span),
                };
            }

            const obj_simple = helpers.isSimpleIdentifier(self, old_obj) and
                !isUnresolvedSourceIdentifierReference(self, old_obj);
            const visited_obj = try self.visitNode(old_obj);

            var member_obj: NodeIndex = undefined;
            var receiver: NodeIndex = undefined;
            if (obj_simple and isRepeatableRead(self, visited_obj)) {
                member_obj = visited_obj;
                receiver = try helpers.cloneNode(self, visited_obj);
                try self.duplicateUserReference(visited_obj, receiver);
            } else {
                const obj_cap = try captureTrackedTemp(self, visited_obj, root.span);
                member_obj = obj_cap.paren_assign;
                receiver = try readTrackedTemp(self, obj_cap, root.span);
            }

            const new_prop = try self.visitNode(old_prop);
            const member_flags = flags & ~ast_mod.MemberFlags.optional_chain;
            const member_extra = try self.ast.addExtras(&.{ @backingInt(member_obj), @backingInt(new_prop), member_flags });
            const member = try self.ast.addNode(.{ .tag = base.tag, .span = base.span, .data = .{ .extra = member_extra } });

            const fn_cap = try captureTrackedTemp(self, member, root.span);
            return .{
                .null_check_base = fn_cap.paren_assign,
                .chain_base = try readTrackedTemp(self, fn_cap, root.span),
                .receiver = receiver,
            };
        }

        fn lowerOptionalReceiverMethodCall(
            self: *Transformer,
            root: Node,
            base_idx: NodeIndex,
            old_obj: NodeIndex,
            old_prop: NodeIndex,
            member_flags: u32,
        ) Transformer.Error!?NodeIndex {
            const call_e = findOptionalMemberCallExtra(self, root, base_idx) orelse return null;
            const old_callee = self.readNodeIdx(call_e, 0);
            const call_flags = self.readU32(call_e, 3);
            if (old_callee != base_idx or (call_flags & ast_mod.CallFlags.optional_chain) == 0) {
                return null;
            }

            if (isSuperExpression(self, old_obj)) {
                // Keep the existing super path until its home-object reference
                // can be rebuilt through a chain tail as well.
                if (root.tag != .call_expression or root.data.extra != call_e) return null;
                return try lowerOptionalSuperMethodCall(self, root, base_idx, old_prop, member_flags);
            }

            const obj_simple = helpers.isSimpleIdentifier(self, old_obj) and
                !isUnresolvedSourceIdentifierReference(self, old_obj);
            const visited_obj = try helpers.detachImport(self, try self.visitNode(old_obj));

            var receiver_check: NodeIndex = undefined;
            var member_obj: NodeIndex = undefined;
            var receiver: NodeIndex = undefined;
            if (obj_simple and isRepeatableRead(self, visited_obj)) {
                receiver_check = visited_obj;
                member_obj = try helpers.cloneNode(self, visited_obj);
                receiver = try helpers.cloneNode(self, visited_obj);
                try self.duplicateUserReference(visited_obj, member_obj);
                try self.duplicateUserReference(visited_obj, receiver);
            } else {
                const cap = try captureTrackedTemp(self, visited_obj, root.span);
                receiver_check = cap.paren_assign;
                member_obj = try readTrackedTemp(self, cap, root.span);
                receiver = try readTrackedTemp(self, cap, root.span);
            }

            const new_prop = try self.visitNode(old_prop);
            const new_member_flags = member_flags & ~ast_mod.MemberFlags.optional_chain;
            const member_extra = try self.ast.addExtras(&.{ @backingInt(member_obj), @backingInt(new_prop), new_member_flags });
            const base_node = self.ast.getNode(base_idx);
            const member = try self.ast.addNode(.{
                .tag = base_node.tag,
                .span = base_node.span,
                .data = .{ .extra = member_extra },
            });

            const inner = if (root.tag == .call_expression and root.data.extra == call_e) blk: {
                break :blk try buildOptionalCallEpilogue(self, member, receiver, call_e, root.span);
            } else blk: {
                // When the optional call is followed by a chain tail, keep the
                // method receiver on the call and put the full tail inside the
                // call's non-null branch. For example,
                // `receiver?.method?.().value` must evaluate as
                // `method.call(receiver).value` only when both guards pass.
                const fn_cap = try captureTrackedTemp(self, member, root.span);
                const fn_ref = try readTrackedTemp(self, fn_cap, root.span);
                const rebuilt = try rebuildChainNodeWithOptionalMemberCallThis(
                    self,
                    root,
                    fn_ref,
                    base_idx,
                    receiver,
                );
                const fn_eq_null = try helpers.makeEqNull(self, fn_cap.paren_assign, root.span);
                break :blk try self.ast.addNode(.{
                    .tag = .conditional_expression,
                    .span = root.span,
                    .data = .{ .ternary = .{
                        .a = fn_eq_null,
                        .b = try helpers.makeVoidZero(self, root.span),
                        .c = rebuilt,
                    } },
                });
            };
            const outer_eq_null = try helpers.makeEqNull(self, receiver_check, root.span);
            const outer = try self.ast.addNode(.{
                .tag = .conditional_expression,
                .span = root.span,
                .data = .{ .ternary = .{ .a = outer_eq_null, .b = try helpers.makeVoidZero(self, root.span), .c = inner } },
            });
            return outer;
        }

        fn findOptionalMemberCallExtra(
            self: *const Transformer,
            root: Node,
            member_idx: NodeIndex,
        ) ?u32 {
            var current = root;
            var found: ?u32 = null;
            while (true) {
                switch (current.tag) {
                    .call_expression => {
                        const extra = current.data.extra;
                        const callee = self.readNodeIdx(extra, 0);
                        const flags = self.readU32(extra, 3);
                        if (callee == member_idx and (flags & ast_mod.CallFlags.optional_chain) != 0) {
                            if (found != null) return null;
                            found = extra;
                        }
                        const next = self.readNodeIdx(extra, 0);
                        if (next.isNone() or @backingInt(next) >= self.ast.nodes.items.len) return found;
                        current = self.ast.getNode(next);
                    },
                    .static_member_expression, .computed_member_expression, .private_field_expression => {
                        const next = self.readNodeIdx(current.data.extra, 0);
                        if (next.isNone() or @backingInt(next) >= self.ast.nodes.items.len) return found;
                        current = self.ast.getNode(next);
                    },
                    else => return found,
                }
            }
        }

        fn findInnermostOptionalMemberCallBase(self: *const Transformer, root: Node) ?NodeIndex {
            if (root.tag != .call_expression or
                (self.readU32(root.data.extra, 3) & ast_mod.CallFlags.optional_chain) == 0)
            {
                return null;
            }
            var current = root;
            var found: ?NodeIndex = null;
            while (true) {
                switch (current.tag) {
                    .call_expression => {
                        const extra = current.data.extra;
                        if (extra > self.ast.extra_data.items.len or self.ast.extra_data.items.len - extra <= 3)
                            return found;
                        const callee = self.readNodeIdx(extra, 0);
                        const flags = self.readU32(extra, 3);
                        if ((flags & ast_mod.CallFlags.optional_chain) != 0 and
                            !callee.isNone() and @backingInt(callee) < self.ast.nodes.items.len)
                        {
                            const callee_node = self.ast.getNode(callee);
                            if (callee_node.tag == .static_member_expression or callee_node.tag == .computed_member_expression) {
                                const member_extra = callee_node.data.extra;
                                if (member_extra <= self.ast.extra_data.items.len and self.ast.extra_data.items.len - member_extra > 2) {
                                    const receiver = self.readNodeIdx(member_extra, 0);
                                    // This targeted chain rewriter can carry the
                                    // first optional member-call result through
                                    // later tails. Leave a chain whose receiver
                                    // already contains an optional segment to
                                    // the existing lowering path.
                                    if (!isSuperExpression(self, receiver) and !hasOptionalChainSegment(self, receiver))
                                        found = callee;
                                }
                            }
                        }
                        if (callee.isNone() or @backingInt(callee) >= self.ast.nodes.items.len) return found;
                        current = self.ast.getNode(callee);
                    },
                    .static_member_expression, .computed_member_expression, .private_field_expression => {
                        const extra = current.data.extra;
                        if (extra > self.ast.extra_data.items.len or self.ast.extra_data.items.len - extra <= 2)
                            return found;
                        const receiver = self.readNodeIdx(extra, 0);
                        if (receiver.isNone() or @backingInt(receiver) >= self.ast.nodes.items.len) return found;
                        current = self.ast.getNode(receiver);
                    },
                    else => return found,
                }
            }
        }

        fn hasOptionalChainSegment(self: *const Transformer, start: NodeIndex) bool {
            var current = start;
            while (!current.isNone() and @backingInt(current) < self.ast.nodes.items.len) {
                const node = self.ast.getNode(current);
                if (hasOptionalFlag(self, node)) return true;
                switch (node.tag) {
                    .static_member_expression, .computed_member_expression, .private_field_expression, .call_expression => {
                        current = getChainObject(self, node);
                    },
                    else => return false,
                }
            }
            return false;
        }

        fn lowerOptionalSuperMethodCall(
            self: *Transformer,
            root: Node,
            base_idx: NodeIndex,
            old_prop: NodeIndex,
            member_flags: u32,
        ) Transformer.Error!NodeIndex {
            const member = try makeSuperMethodMember(self, self.ast.getNode(base_idx).tag, old_prop, member_flags, root.span);
            const receiver = try makeThisOrAlias(self, root.span);
            const cond = try buildOptionalCallEpilogue(self, member, receiver, root.data.extra, root.span);
            return cond;
        }

        /// `(fn = member); fn == null ? void 0 : fn.call(receiver, ...args)` 의 inner ternary 를 만든다.
        /// receiver 측 outer null check 가 필요한 경우 caller 가 한 번 더 감싼다.
        fn buildOptionalCallEpilogue(
            self: *Transformer,
            member: NodeIndex,
            receiver: NodeIndex,
            call_e: u32,
            span: Span,
        ) Transformer.Error!NodeIndex {
            const fn_cap = try captureTrackedTemp(self, member, span);
            const eq_null = try helpers.makeEqNull(self, fn_cap.paren_assign, span);

            const call_prop = try helpers.makePropertyName(self, "call");
            const fn_ref = try readTrackedTemp(self, fn_cap, span);
            const call_member = try helpers.makeStaticMember(self, fn_ref, call_prop, span);

            const args_start = self.readU32(call_e, 1);
            const args_len = self.readU32(call_e, 2);
            const new_args = try self.visitExtraList(.{ .start = args_start, .len = args_len });
            const call = try finishCall(self, try helpers.makeCallExprPrepend(self, call_member, receiver, new_args, span));

            return self.ast.addNode(.{
                .tag = .conditional_expression,
                .span = span,
                .data = .{ .ternary = .{ .a = eq_null, .b = try helpers.makeVoidZero(self, span), .c = call } },
            });
        }

        fn isOptionalCallBase(self: *const Transformer, node: Node, base_idx: NodeIndex) bool {
            switch (node.tag) {
                .call_expression => {
                    const e = node.data.extra;
                    const old_callee = self.readNodeIdx(e, 0);
                    const flags = self.readU32(e, 3);
                    if ((flags & ast_mod.CallFlags.optional_chain) != 0 and old_callee == base_idx) {
                        return true;
                    }
                    if (old_callee.isNone()) return false;
                    return isOptionalCallBase(self, self.ast.getNode(old_callee), base_idx);
                },
                .static_member_expression, .computed_member_expression, .private_field_expression => {
                    const obj = getChainObject(self, node);
                    if (obj.isNone()) return false;
                    return isOptionalCallBase(self, self.ast.getNode(obj), base_idx);
                },
                else => return false,
            }
        }

        /// Copy the member/call spine and remove only the optional flag whose
        /// receiver/callee is `base_idx`. Other optional segments remain for
        /// recursive lowering.
        fn stripOptionalAtBase(self: *Transformer, node: Node, base_idx: NodeIndex) Transformer.Error!NodeIndex {
            switch (node.tag) {
                .static_member_expression, .computed_member_expression, .private_field_expression => {
                    const e = node.data.extra;
                    const obj_idx = self.readNodeIdx(e, 0);
                    const prop = self.readNodeIdx(e, 1);
                    const flags = self.readU32(e, 2);
                    if (obj_idx == base_idx and (flags & ast_mod.MemberFlags.optional_chain) != 0) {
                        const new_flags = flags & ~ast_mod.MemberFlags.optional_chain;
                        const new_extra = try self.ast.addExtras(&.{ @backingInt(obj_idx), @backingInt(prop), new_flags });
                        return self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = .{ .extra = new_extra } });
                    }
                    const new_obj = try stripOptionalAtBase(self, self.ast.getNode(obj_idx), base_idx);
                    const new_extra = try self.ast.addExtras(&.{ @backingInt(new_obj), @backingInt(prop), flags });
                    return self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = .{ .extra = new_extra } });
                },
                .call_expression => {
                    const e = node.data.extra;
                    const callee_idx = self.readNodeIdx(e, 0);
                    const args_start = self.readU32(e, 1);
                    const args_len = self.readU32(e, 2);
                    const flags = self.readU32(e, 3);
                    if (callee_idx == base_idx and (flags & ast_mod.CallFlags.optional_chain) != 0) {
                        const new_flags = flags & ~ast_mod.CallFlags.optional_chain;
                        const new_extra = try self.ast.addExtras(&.{ @backingInt(callee_idx), args_start, args_len, new_flags });
                        return self.ast.addNode(.{ .tag = .call_expression, .span = node.span, .data = .{ .extra = new_extra } });
                    }
                    const new_callee = try stripOptionalAtBase(self, self.ast.getNode(callee_idx), base_idx);
                    const new_extra = try self.ast.addExtras(&.{ @backingInt(new_callee), args_start, args_len, flags });
                    return self.ast.addNode(.{ .tag = .call_expression, .span = node.span, .data = .{ .extra = new_extra } });
                },
                else => unreachable,
            }
        }

        /// transparent wrapper(괄호, TS as 등) 안쪽이 super_expression 인지 검사 (#2034).
        /// wrapper-unwrap 자체는 `helpers.unwrapTransparentWrappers` 가 담당.
        fn isSuperExpression(self: *const Transformer, idx: NodeIndex) bool {
            const inner = helpers.unwrapTransparentWrappers(self, idx);
            if (inner.isNone()) return false;
            return self.ast.getNode(inner).tag == .super_expression;
        }

        fn makeSuperMethodMember(
            self: *Transformer,
            member_tag: ast_mod.Node.Tag,
            old_prop: NodeIndex,
            member_flags: u32,
            span: Span,
        ) Transformer.Error!NodeIndex {
            const new_prop = try self.visitNode(old_prop);
            const new_flags = member_flags & ~ast_mod.MemberFlags.optional_chain;

            if (self.needsSuperLowering()) {
                // V_OPT fix: buildSuperBaseRef 로 위임 — current_super_via_proto_chain / non-derived /
                // is_static 분기를 super_props 에서 일관 처리. 이전엔 여기서 직접 raw class id 또는
                // makePrototypeRef 만 했어서 via_proto_chain flag 가 활성 상태일 때 잘못된 base
                // (D 자체의 prototype) 가 emit 됨 → method shadow 시 wrong dispatch.
                const super_base = try es2015_class.ES2015Class(Transformer).buildSuperBaseRef(self, span);
                return switch (member_tag) {
                    .static_member_expression => helpers.makeStaticMember(self, super_base, new_prop, span),
                    .computed_member_expression => helpers.makeComputedMember(self, super_base, new_prop, span),
                    else => unreachable,
                };
            }

            return makeRawSuperMember(self, member_tag, new_prop, new_flags, span);
        }

        fn makeRawSuperMember(
            self: *Transformer,
            member_tag: ast_mod.Node.Tag,
            prop: NodeIndex,
            flags: u32,
            span: Span,
        ) Transformer.Error!NodeIndex {
            const super_node = try self.ast.addNode(.{
                .tag = .super_expression,
                .span = span,
                .data = .{ .none = 0 },
            });
            const extra = try self.ast.addExtras(&.{ @backingInt(super_node), @backingInt(prop), flags });
            return self.ast.addNode(.{ .tag = member_tag, .span = span, .data = .{ .extra = extra } });
        }

        fn makeThisOrAlias(self: *Transformer, span: Span) Transformer.Error!NodeIndex {
            if (self.current_super_is_static) {
                const receiver_span = self.current_super_static_receiver orelse return self.ast.addNode(.{
                    .tag = .this_expression,
                    .span = span,
                    .data = .{ .none = 0 },
                });
                if (try @import("static_class_capture.zig").makeThisReference(self)) |capture| return capture;
                return self.makeCurrentClassRef(receiver_span);
            }
            if (self.options.unsupported.arrow and self.arrow_this_depth > 0) {
                self.needs_this_var = true;
                const ref = try helpers.makeSyntheticRef(self, "_this");
                try self.trackLexicalCaptureRef(ref, .none, .this_value);
                return ref;
            }
            return self.ast.addNode(.{
                .tag = .this_expression,
                .span = span,
                .data = .{ .none = 0 },
            });
        }

        fn makePrototypeRef(self: *Transformer, class_name_span: Span, class_name_old_idx: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const class_ref = try self.makeIdentifierRefWithSymbol(class_name_span, class_name_old_idx);
            const proto_prop = try helpers.makePropertyName(self, "prototype");
            return helpers.makeStaticMember(self, class_ref, proto_prop, span);
        }

        pub fn makeTrueLiteral(self: *Transformer, _: Span) Transformer.Error!NodeIndex {
            const true_span = try self.ast.addString("true");
            return self.ast.addNode(.{
                .tag = .boolean_literal,
                .span = true_span,
                .data = .{ .none = 1 },
            });
        }

        pub fn makeDeleteOf(self: *Transformer, operand: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const op_flags: u32 = @backingInt(token_mod.Kind.kw_delete);
            const new_extra = try self.ast.addExtras(&.{ @backingInt(operand), op_flags });
            return self.ast.addNode(.{
                .tag = .unary_expression,
                .span = span,
                .data = .{ .extra = new_extra },
            });
        }

        fn hasOptionalFlag(self: *const Transformer, node: Node) bool {
            const extras = self.ast.extra_data.items;
            switch (node.tag) {
                .static_member_expression, .computed_member_expression, .private_field_expression => {
                    const e = node.data.extra;
                    if (e + 2 >= extras.len) return false;
                    return (extras[e + 2] & ast_mod.MemberFlags.optional_chain) != 0;
                },
                .call_expression => {
                    const e = node.data.extra;
                    if (e + 3 >= extras.len) return false;
                    return (extras[e + 3] & ast_mod.CallFlags.optional_chain) != 0;
                },
                else => return false,
            }
        }

        pub fn getChainObject(self: *const Transformer, node: Node) NodeIndex {
            const extras = self.ast.extra_data.items;
            const e = node.data.extra;
            return @fromBackingInt(@intCast(extras[e]));
        }

        /// A rebuilt call has visited arguments. Only a spread among them is left to lower.
        fn finishCall(self: *Transformer, call: NodeIndex) Transformer.Error!NodeIndex {
            const node = self.ast.getNode(call);
            const Spread = @import("es2015_spread.zig").ES2015Spread(Transformer);
            if (!self.options.unsupported.spread or !Spread.hasSpreadArg(self, node)) return call;
            return Spread.lowerSpreadCallWithPrevisitedArgs(self, node, self.readU32(node.data.extra, 2));
        }

        fn rebuildChainNode(self: *Transformer, old_node: Node, chain_base: NodeIndex) Transformer.Error!NodeIndex {
            switch (old_node.tag) {
                .static_member_expression, .computed_member_expression, .private_field_expression => {
                    const e = old_node.data.extra;
                    const old_obj: NodeIndex = self.readNodeIdx(e, 0);
                    const old_prop: NodeIndex = self.readNodeIdx(e, 1);
                    const flags = self.readU32(e, 2);
                    const is_optional = (flags & ast_mod.MemberFlags.optional_chain) != 0;
                    const new_obj = if (is_optional) chain_base else try rebuildChainNode(self, self.ast.getNode(old_obj), chain_base);
                    const new_prop = try self.visitNode(old_prop);
                    const new_flags = flags & ~ast_mod.MemberFlags.optional_chain;
                    const new_extra = try self.ast.addExtras(&.{ @backingInt(new_obj), @backingInt(new_prop), new_flags });
                    return self.ast.addNode(.{ .tag = old_node.tag, .span = old_node.span, .data = .{ .extra = new_extra } });
                },
                .call_expression => {
                    const e = old_node.data.extra;
                    const old_callee: NodeIndex = self.readNodeIdx(e, 0);
                    const args_start = self.readU32(e, 1);
                    const args_len = self.readU32(e, 2);
                    const flags = self.readU32(e, 3);
                    const is_optional = (flags & ast_mod.CallFlags.optional_chain) != 0;
                    const new_callee = if (is_optional)
                        try makeOptionalCallCallee(self, old_callee, chain_base, old_node.span)
                    else
                        try rebuildChainNode(self, self.ast.getNode(old_callee), chain_base);
                    const new_args = try self.visitExtraList(.{ .start = args_start, .len = args_len });
                    const new_flags = flags & ~ast_mod.CallFlags.optional_chain;
                    const new_extra = try self.ast.addExtras(&.{ @backingInt(new_callee), new_args.start, new_args.len, new_flags });
                    return finishCall(self, try self.ast.addNode(.{ .tag = .call_expression, .span = old_node.span, .data = .{ .extra = new_extra } }));
                },
                else => unreachable,
            }
        }

        fn rebuildChainNodeWithOptionalMemberCallThis(
            self: *Transformer,
            old_node: Node,
            chain_base: NodeIndex,
            optional_call_callee_idx: NodeIndex,
            receiver: NodeIndex,
        ) Transformer.Error!NodeIndex {
            switch (old_node.tag) {
                .static_member_expression, .computed_member_expression, .private_field_expression => {
                    const e = old_node.data.extra;
                    const old_obj: NodeIndex = self.readNodeIdx(e, 0);
                    const old_prop: NodeIndex = self.readNodeIdx(e, 1);
                    const flags = self.readU32(e, 2);
                    const is_optional = (flags & ast_mod.MemberFlags.optional_chain) != 0;
                    const new_obj = if (is_optional)
                        chain_base
                    else
                        try rebuildChainNodeWithOptionalMemberCallThis(self, self.ast.getNode(old_obj), chain_base, optional_call_callee_idx, receiver);
                    const new_prop = try self.visitNode(old_prop);
                    const new_flags = flags & ~ast_mod.MemberFlags.optional_chain;
                    const new_extra = try self.ast.addExtras(&.{ @backingInt(new_obj), @backingInt(new_prop), new_flags });
                    return self.ast.addNode(.{ .tag = old_node.tag, .span = old_node.span, .data = .{ .extra = new_extra } });
                },
                .call_expression => {
                    const e = old_node.data.extra;
                    const old_callee: NodeIndex = self.readNodeIdx(e, 0);
                    const args_start = self.readU32(e, 1);
                    const args_len = self.readU32(e, 2);
                    const flags = self.readU32(e, 3);
                    const is_optional = (flags & ast_mod.CallFlags.optional_chain) != 0;
                    const new_args = try self.visitExtraList(.{ .start = args_start, .len = args_len });

                    if (is_optional and old_callee == optional_call_callee_idx) {
                        const call_prop = try helpers.makePropertyName(self, "call");
                        const call_member = try helpers.makeStaticMember(self, chain_base, call_prop, old_node.span);
                        return finishCall(self, try helpers.makeCallExprPrepend(self, call_member, receiver, new_args, old_node.span));
                    }

                    if (is_optional) {
                        if (try rebuildOptionalMemberCallTail(
                            self,
                            old_node,
                            old_callee,
                            chain_base,
                            optional_call_callee_idx,
                            receiver,
                            new_args,
                        )) |tail| return tail;
                    }

                    const new_callee = if (is_optional)
                        try makeOptionalCallCallee(self, old_callee, chain_base, old_node.span)
                    else
                        try rebuildChainNodeWithOptionalMemberCallThis(self, self.ast.getNode(old_callee), chain_base, optional_call_callee_idx, receiver);
                    const new_flags = flags & ~ast_mod.CallFlags.optional_chain;
                    const new_extra = try self.ast.addExtras(&.{ @backingInt(new_callee), new_args.start, new_args.len, new_flags });
                    return finishCall(self, try self.ast.addNode(.{ .tag = .call_expression, .span = old_node.span, .data = .{ .extra = new_extra } }));
                },
                else => unreachable,
            }
        }

        fn rebuildOptionalMemberCallTail(
            self: *Transformer,
            old_call: Node,
            old_callee: NodeIndex,
            chain_base: NodeIndex,
            optional_call_callee_idx: NodeIndex,
            receiver: NodeIndex,
            args: ast_mod.NodeList,
        ) Transformer.Error!?NodeIndex {
            const old_callee_node = self.ast.getNode(old_callee);
            const old_call_extra = old_call.data.extra;
            const call_flags = self.readU32(old_call_extra, 3) & ~ast_mod.CallFlags.optional_chain;

            if (old_callee_node.tag == .static_member_expression or old_callee_node.tag == .computed_member_expression) {
                const member_extra = old_callee_node.data.extra;
                const old_obj = self.readNodeIdx(member_extra, 0);
                const old_prop = self.readNodeIdx(member_extra, 1);
                const member_flags = self.readU32(member_extra, 2);
                const is_optional_member = (member_flags & ast_mod.MemberFlags.optional_chain) != 0;

                const rebuilt_obj = try rebuildChainNodeWithOptionalMemberCallThis(
                    self,
                    self.ast.getNode(old_obj),
                    chain_base,
                    optional_call_callee_idx,
                    receiver,
                );
                const obj_cap = try captureTrackedTemp(self, rebuilt_obj, old_call.span);
                const call_receiver = try readTrackedTemp(self, obj_cap, old_call.span);
                const prop = try self.visitNode(old_prop);
                const member_obj = if (is_optional_member) try readTrackedTemp(self, obj_cap, old_call.span) else obj_cap.paren_assign;
                const member = try self.ast.addNode(.{
                    .tag = old_callee_node.tag,
                    .span = old_callee_node.span,
                    .data = .{ .extra = try self.ast.addExtras(&.{
                        @backingInt(member_obj),
                        @backingInt(prop),
                        member_flags & ~ast_mod.MemberFlags.optional_chain,
                    }) },
                });
                const fn_cap = try captureTrackedTemp(self, member, old_call.span);
                const fn_ref = try readTrackedTemp(self, fn_cap, old_call.span);
                const fn_eq_null = try helpers.makeEqNull(self, fn_cap.paren_assign, old_call.span);
                const call_prop = try helpers.makePropertyName(self, "call");
                const call_member = try helpers.makeStaticMember(self, fn_ref, call_prop, old_call.span);
                const call = try finishCall(self, try helpers.makeCallExprPrepend(self, call_member, call_receiver, args, old_call.span));
                const call_or_skip = try self.ast.addNode(.{
                    .tag = .conditional_expression,
                    .span = old_call.span,
                    .data = .{ .ternary = .{
                        .a = fn_eq_null,
                        .b = try helpers.makeVoidZero(self, old_call.span),
                        .c = call,
                    } },
                });
                if (!is_optional_member) return call_or_skip;

                const obj_eq_null = try helpers.makeEqNull(self, obj_cap.paren_assign, old_call.span);
                return try self.ast.addNode(.{
                    .tag = .conditional_expression,
                    .span = old_call.span,
                    .data = .{ .ternary = .{
                        .a = obj_eq_null,
                        .b = try helpers.makeVoidZero(self, old_call.span),
                        .c = call_or_skip,
                    } },
                });
            }

            if (old_callee_node.tag != .call_expression) return null;
            const rebuilt_callee = try rebuildChainNodeWithOptionalMemberCallThis(
                self,
                old_callee_node,
                chain_base,
                optional_call_callee_idx,
                receiver,
            );
            const fn_cap = try captureTrackedTemp(self, rebuilt_callee, old_call.span);
            const fn_ref = try readTrackedTemp(self, fn_cap, old_call.span);
            const fn_eq_null = try helpers.makeEqNull(self, fn_cap.paren_assign, old_call.span);
            const call_extra = try self.ast.addExtras(&.{
                @backingInt(fn_ref),
                args.start,
                args.len,
                call_flags,
            });
            const call = try finishCall(self, try self.ast.addNode(.{
                .tag = .call_expression,
                .span = old_call.span,
                .data = .{ .extra = call_extra },
            }));
            return try self.ast.addNode(.{
                .tag = .conditional_expression,
                .span = old_call.span,
                .data = .{ .ternary = .{
                    .a = fn_eq_null,
                    .b = try helpers.makeVoidZero(self, old_call.span),
                    .c = call,
                } },
            });
        }

        fn makeOptionalCallCallee(
            self: *Transformer,
            old_callee: NodeIndex,
            chain_base: NodeIndex,
            span: Span,
        ) Transformer.Error!NodeIndex {
            if (!isEvalIdentifier(self, old_callee)) return chain_base;

            // `eval?.()`은 spec상 indirect eval이다. `eval()`로 재구성하면 direct eval이 되어
            // local scope를 건드리므로 `(0, eval)()` 형태로 callee Reference를 끊어 indirect 호출을 보존한다.
            const zero = try helpers.makeNumericLiteral(self, 0);
            const seq_list = try self.ast.addNodeList(&.{ zero, chain_base });
            const seq = try self.ast.addNode(.{
                .tag = .sequence_expression,
                .span = span,
                .data = .{ .list = seq_list },
            });
            return seq;
        }

        fn isEvalIdentifier(self: *Transformer, idx: NodeIndex) bool {
            if (idx.isNone()) return false;
            const node = self.ast.getNode(idx);
            if (node.tag != .identifier_reference) return false;
            return std.mem.eql(u8, self.ast.getText(node.data.string_ref), "eval");
        }
    };
}
