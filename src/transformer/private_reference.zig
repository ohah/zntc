//! Calls and optional chains that read a lowered private member.
//!
//! `obj.#x` becomes a helper call, which is no longer a member expression. The
//! receiver that a call passes as `this`, and the point where `?.` stops, have to
//! be settled while the source member is still visible.

const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Span = @import("../lexer/token.zig").Span;
const es_helpers = @import("es_helpers.zig");
const OnceReceiver = es_helpers.OnceReceiver;

pub fn PrivateReference(comptime Transformer: type) type {
    return struct {
        const Error = Transformer.Error;
        const Class = @import("es2015_class.zig").ES2015Class(Transformer);
        const Methods = @import("es2022.zig").ES2022(Transformer);
        const Chain = @import("es2020.zig").ES2020(Transformer);

        const Member = struct { node: Node, object: NodeIndex, key: NodeIndex };

        /// Lower `node` when it calls a lowered private member, or when a `?.` in it
        /// guards one. Other expressions return null and keep their usual lowering.
        pub fn lower(self: *Transformer, node: Node, ctx: Chain.LowerCtx) Error!?NodeIndex {
            if (self.current_private_fields.len == 0 and self.current_private_methods.len == 0) return null;
            if (guardBefore(self, node)) |guard| return try lowerChain(self, node, guard, ctx);
            if (node.tag != .call_expression) return null;
            const member = loweredMember(self, self.readNodeIdx(node.data.extra, 0)) orelse return null;
            return try lowerCall(self, node, member);
        }

        /// A template tagged with `obj.#tag` calls it with `obj` as `this`.
        pub fn boundTag(self: *Transformer, tag: NodeIndex) Error!?NodeIndex {
            const member = loweredMember(self, tag) orelse return null;
            const span = member.node.span;
            const receiver = try OnceReceiver.init(self, try self.visitNode(member.object), span);
            const bind = try es_helpers.makePropertyName(self, "bind");
            const callee = try es_helpers.makeStaticMember(self, try read(self, member, receiver, span), bind, span);
            return try receiver.wrap(self, try es_helpers.makeCallExpr(self, callee, &.{try receiver.use(self, span)}, span), span);
        }

        fn isSpine(tag: Node.Tag) bool {
            return switch (tag) {
                .static_member_expression, .computed_member_expression, .private_field_expression, .call_expression => true,
                else => false,
            };
        }

        /// Type-only wrappers vanish and do not end a chain; parentheses do.
        fn skipTypeWrappers(self: *const Transformer, start: NodeIndex) NodeIndex {
            var current = start;
            while (!current.isNone() and Node.Tag.isTransparentTypeWrapper(self.ast.getNode(current).tag))
                current = self.ast.getNode(current).data.unary.operand;
            return current;
        }

        fn isOptional(self: *const Transformer, node: Node) bool {
            if (node.tag == .call_expression)
                return (self.readU32(node.data.extra, 3) & ast_mod.CallFlags.optional_chain) != 0;
            return (self.readU32(node.data.extra, 2) & ast_mod.MemberFlags.optional_chain) != 0;
        }

        /// The first evaluated `?.` whose guarded part reads a lowered private member.
        fn guardBefore(self: *const Transformer, root: Node) ?Node {
            var current = root;
            var guard: ?Node = null;
            var reads_private = false;
            while (isSpine(current.tag)) {
                const object = self.readNodeIdx(current.data.extra, 0);
                if (current.tag == .private_field_expression and isLowered(self, self.readNodeIdx(current.data.extra, 1)))
                    reads_private = true;
                if (isOptional(self, current)) {
                    const calls_private = current.tag == .call_expression and loweredMember(self, object) != null;
                    guard = if (reads_private or calls_private) current else null;
                }
                const next = skipTypeWrappers(self, object);
                if (next.isNone()) break;
                current = self.ast.getNode(next);
            }
            return guard;
        }

        fn loweredMember(self: *const Transformer, callee: NodeIndex) ?Member {
            const index = es_helpers.unwrapTransparentWrappers(self, callee);
            if (index.isNone()) return null;
            const node = self.ast.getNode(index);
            if (node.tag != .private_field_expression) return null;
            const key = self.readNodeIdx(node.data.extra, 1);
            if (!isLowered(self, key)) return null;
            return .{ .node = node, .object = self.readNodeIdx(node.data.extra, 0), .key = key };
        }

        fn isLowered(self: *const Transformer, key: NodeIndex) bool {
            if (key.isNone() or self.ast.getNode(key).tag != .private_identifier) return false;
            if (methodMapping(self, key) != null) return true;
            return self.effectivePrivateLoweringPlan().fields and Class.findPrivateFieldMapping(self, key) != null;
        }

        /// The member that a read selects: a getter before the setter that shares its name.
        fn methodMapping(self: *const Transformer, key: NodeIndex) ?Transformer.PrivateMethodMapping {
            const name = self.ast.getText(self.ast.getNode(key).span);
            if (Methods.findPrivateMethodMappingOfKind(self, name, .getter)) |mapping| return mapping;
            if (Methods.findPrivateMethodMappingOfKind(self, name, .method)) |mapping| return mapping;
            const setter = Methods.findPrivateMethodMappingOfKind(self, name, .setter) orelse return null;
            return if (setter.class_name != null) setter else null;
        }

        /// The value of `receiver.#key`, without binding a method to its receiver.
        fn read(self: *Transformer, member: Member, receiver: OnceReceiver, span: Span) Error!NodeIndex {
            const mapping = methodMapping(self, member.key) orelse {
                const field = Class.findPrivateFieldMapping(self, member.key).?;
                return Class.buildPrivateFieldGetOn(self, field, try receiver.use(self, span), span);
            };
            if (mapping.kind == .getter and mapping.class_name == null)
                return Class.buildInstanceAccessorCall(self, mapping, receiver, null, span);
            return Methods.buildMethodGetCall(self, try receiver.use(self, span), mapping, span);
        }

        /// The callable of `(obj?.#key)(...)` is undefined, not an error, for a nullish `obj`.
        fn readCallable(self: *Transformer, member: Member, receiver: OnceReceiver, span: Span) Error!NodeIndex {
            if (Chain.findOptionalChainBase(self, member.node) == null) return read(self, member, receiver, span);
            return conditional(
                self,
                try es_helpers.makeEqNull(self, try receiver.use(self, span), span),
                try es_helpers.makeVoidZero(self, span),
                try read(self, member, receiver, span),
                span,
            );
        }

        /// `obj.#key(...args)` → `(_a = obj, <read _a.#key>.call(_a, ...args))`
        fn lowerCall(self: *Transformer, node: Node, member: Member) Error!NodeIndex {
            const span = node.span;
            const receiver = try OnceReceiver.init(self, try self.visitNode(member.object), span);
            const callable = try readCallable(self, member, receiver, span);
            const args = arguments(self, node);
            if (self.options.unsupported.spread and @import("es2015_spread.zig").ES2015Spread(Transformer).hasSpreadArg(self, node)) {
                // The spread lowering visits a source call, so name the callable first.
                const function = try es_helpers.captureToTrackedTemp(self, callable, span);
                const call = try self.visitNode(try callWithReceiver(self, function, receiver, args, span));
                const list = try self.ast.addNodeList(&.{ function.paren_assign, call });
                const sequence = try self.ast.addNode(.{ .tag = .sequence_expression, .span = span, .data = .{ .list = list } });
                return receiver.wrap(self, sequence, span);
            }
            const call_key = try es_helpers.makePropertyName(self, "call");
            const callee = try es_helpers.makeStaticMember(self, callable, call_key, span);
            const visited = try self.visitExtraList(args);
            return receiver.wrap(self, try es_helpers.makeCallExprPrepend(self, callee, try receiver.use(self, span), visited, span), span);
        }

        /// `base?.#key.rest` → `(_a = base) == null ? void 0 : <_a.#key.rest>`. The guarded
        /// part is visited as source again, so each later `?.` and call settles itself.
        fn lowerChain(self: *Transformer, root: Node, guard: Node, ctx: Chain.LowerCtx) Error!NodeIndex {
            const span = root.span;
            const base = self.readNodeIdx(guard.data.extra, 0);
            var checked: NodeIndex = undefined;
            const segment = if (guard.tag != .call_expression) blk: {
                const temp = try es_helpers.captureToTrackedTemp(self, try self.visitNode(base), span);
                checked = temp.paren_assign;
                break :blk try withObject(self, guard, try es_helpers.makeCapturedTempRef(self, temp, span, .{ .read = true }));
            } else if (loweredMember(self, base)) |member| blk: {
                const receiver = try OnceReceiver.init(self, try self.visitNode(member.object), span);
                const function = try es_helpers.captureToTrackedTemp(self, try readCallable(self, member, receiver, span), span);
                checked = try receiver.wrap(self, function.paren_assign, span);
                break :blk try callWithReceiver(self, function, receiver, arguments(self, guard), span);
            } else if (plainMember(self, base)) |callee| blk: {
                const object = self.readNodeIdx(callee.data.extra, 0);
                const on_super = self.ast.getNode(es_helpers.unwrapTransparentWrappers(self, object)).tag == .super_expression;
                const receiver = try OnceReceiver.init(
                    self,
                    try self.visitNode(if (on_super) try es_helpers.makeThisExpr(self, span) else object),
                    span,
                );
                const member = if (on_super) callee else self.ast.getNode(try withObject(self, callee, try receiver.use(self, span)));
                const function = try es_helpers.captureToTrackedTemp(self, try self.visitNode(try self.ast.addNode(member)), span);
                checked = try receiver.wrap(self, function.paren_assign, span);
                break :blk try callWithReceiver(self, function, receiver, arguments(self, guard), span);
            } else blk: {
                const temp = try es_helpers.captureToTrackedTemp(self, try self.visitNode(base), span);
                checked = temp.paren_assign;
                break :blk try withObject(self, guard, try es_helpers.makeCapturedTempRef(self, temp, span, .{ .read = true }));
            };
            const guarded = try self.visitNode(try replaceSegment(self, root, guard.data.extra, segment));
            const stopped = try es_helpers.makeEqNull(self, checked, span);
            return switch (ctx) {
                .normal => conditional(self, stopped, try es_helpers.makeVoidZero(self, span), guarded, span),
                .delete => conditional(self, stopped, try Chain.makeTrueLiteral(self, span), try Chain.makeDeleteOf(self, guarded, span), span),
            };
        }

        fn plainMember(self: *const Transformer, callee: NodeIndex) ?Node {
            const node = self.ast.getNode(es_helpers.unwrapTransparentWrappers(self, callee));
            if (node.tag != .static_member_expression and node.tag != .computed_member_expression) return null;
            return if (Chain.findOptionalChainBase(self, node) == null) node else null;
        }

        fn arguments(self: *const Transformer, call: Node) ast_mod.NodeList {
            return .{ .start = self.readU32(call.data.extra, 1), .len = self.readU32(call.data.extra, 2) };
        }

        fn callWithReceiver(self: *Transformer, function: es_helpers.TempCapture, receiver: OnceReceiver, args: ast_mod.NodeList, span: Span) Error!NodeIndex {
            const value = try es_helpers.makeCapturedTempRef(self, function, span, .{ .read = true });
            const callee = try es_helpers.makeStaticMember(self, value, try es_helpers.makePropertyName(self, "call"), span);
            return es_helpers.makeCallExprPrepend(self, callee, try receiver.use(self, span), args, span);
        }

        fn conditional(self: *Transformer, condition: NodeIndex, yes: NodeIndex, no: NodeIndex, span: Span) Error!NodeIndex {
            return self.ast.addNode(.{
                .tag = .conditional_expression,
                .span = span,
                .data = .{ .ternary = .{ .a = condition, .b = yes, .c = no } },
            });
        }

        /// Copy one member or call with another object, without its `?.`.
        fn withObject(self: *Transformer, node: Node, object: NodeIndex) Error!NodeIndex {
            const e = node.data.extra;
            const extra = if (node.tag == .call_expression)
                try self.ast.addExtras(&.{ @backingInt(object), self.readU32(e, 1), self.readU32(e, 2), self.readU32(e, 3) & ~ast_mod.CallFlags.optional_chain })
            else
                try self.ast.addExtras(&.{ @backingInt(object), self.readU32(e, 1), self.readU32(e, 2) & ~ast_mod.MemberFlags.optional_chain });
            return self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = .{ .extra = extra } });
        }

        /// Copy the chain from `node` down to the segment stored at `target`.
        fn replaceSegment(self: *Transformer, node: Node, target: u32, replacement: NodeIndex) Error!NodeIndex {
            const e = node.data.extra;
            if (e == target) return replacement;
            const object = try replaceSegment(self, self.ast.getNode(skipTypeWrappers(self, self.readNodeIdx(e, 0))), target, replacement);
            const slots: u32 = if (node.tag == .call_expression) 4 else 3;
            var copy: [4]u32 = undefined;
            copy[0] = @backingInt(object);
            for (1..slots) |slot| copy[slot] = self.readU32(e, @intCast(slot));
            return self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = .{ .extra = try self.ast.addExtras(copy[0..slots]) } });
        }
    };
}
