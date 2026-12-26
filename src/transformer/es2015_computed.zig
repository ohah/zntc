//! ES2015 다운레벨링: computed property
//!
//! --target < es2015 일 때 활성화.
//! { a: 1, [k]: v, b: 2 } → (_a = { a: 1 }, _a[k] = v, _a.b = 2, _a)
//!
//! 첫 computed property 이전까지는 일반 object literal에 넣고,
//! 이후 property는 임시 변수에 대한 assignment로 변환한다.
//!
//! getter/setter(method_definition with flags 0x02/0x04)가 computed lowering
//! 경로에 남으면(비computed getter/setter는 Phase 1 object literal에 그대로
//! 유지) Phase 2에서 `Object.defineProperty(_a, key, { get/set, enumerable, configurable })`
//! 호출로 재조립한다.
//!
//! 스펙:
//! - https://tc39.es/ecma262/#sec-object-initialiser (ES2015, computed property names)
//!
//! 참고:
//! - SWC: crates/swc_ecma_compat_es2015/src/computed_props.rs (~458줄)
//! - esbuild: pkg/js_parser/js_parser_lower.go

const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const Tag = Node.Tag;
const token_mod = @import("../lexer/token.zig");
const Span = token_mod.Span;
const es_helpers = @import("es_helpers.zig");
const object_super = @import("object_super.zig");

const METHOD_FLAG_GETTER = ast_mod.MethodFlags.is_getter;
const METHOD_FLAG_SETTER = ast_mod.MethodFlags.is_setter;

pub fn ES2015Computed(comptime Transformer: type) type {
    return struct {
        /// Whether this object needs ordered property-definition lowering.
        /// Besides computed/proto shorthand keys, ES5 default setters need an
        /// ordinary descriptor function so their source arity can be preserved
        /// without violating native setter syntax's one-formal requirement.
        pub fn hasComputedProperty(self: *const Transformer, node: Node) bool {
            const members = self.ast.extra_data.items[node.data.list.start .. node.data.list.start + node.data.list.len];
            for (members) |raw_idx| {
                if (needsPropertyDefinitionLowering(self, self.ast.getNode(@fromBackingInt(raw_idx)))) return true;
            }
            return false;
        }

        pub fn needsPropertyDefinitionLowering(self: *const Transformer, member: Node) bool {
            const key_idx = memberKeyIdx(self, member);
            if (key_idx.isNone()) return false;
            if (self.ast.getNode(key_idx).tag == .computed_property_key or isProtoShorthand(self, member)) return true;
            return needsNativeSetter(self, member);
        }

        /// `{ [1]: 'TEXT', ['a']: 2 }` is `{ 1: 'TEXT', 'a': 2 }`. Null when a key is not a constant.
        pub fn withPlainKeys(self: *Transformer, node: Node) Transformer.Error!?NodeIndex {
            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);
            for (0..node.data.list.len) |i| {
                const member_idx: NodeIndex = @fromBackingInt(self.ast.extra_data.items[node.data.list.start + i]);
                const member = self.ast.getNode(member_idx);
                if (!needsPropertyDefinitionLowering(self, member)) {
                    try self.scratch.append(self.allocator, member_idx);
                    continue;
                }
                if (member.tag != .object_property or member.data.binary.right.isNone()) return null;
                var constant = self.ast.getNode(member.data.binary.left).data.unary.operand;
                if (constant.isNone()) return null;
                switch (self.ast.getNode(constant).tag) {
                    .numeric_literal => {},
                    .unary_expression => constant = try negativeKey(self, self.ast.getNode(constant)) orelse return null,
                    .string_literal => {
                        const name = try self.ast.staticKeyName(self.allocator, constant) orelse return null;
                        defer self.allocator.free(name);
                        if (std.mem.eql(u8, name, "__proto__")) return null;
                    },
                    else => return null,
                }
                try self.scratch.append(self.allocator, try self.ast.addNode(.{
                    .tag = .object_property,
                    .span = member.span,
                    .data = .{ .binary = .{ .left = constant, .right = member.data.binary.right, .flags = member.data.binary.flags } },
                }));
            }
            return try self.ast.addNode(.{ .tag = .object_expression, .span = node.span, .data = .{ .list = try self.ast.addNodeList(self.scratch.items[scratch_top..]) } });
        }

        /// `-1` as a key is "-1". Null for other operators, and for numbers with another text.
        fn negativeKey(self: *Transformer, node: Node) Transformer.Error!?NodeIndex {
            const operand = self.ast.getNode(self.ast.readExtraNode(node.data.extra, 0));
            if (self.ast.readExtra(node.data.extra, 1) & 0xff != @backingInt(token_mod.Kind.minus) or operand.tag != .numeric_literal) return null;
            const digits = self.ast.getText(operand.span);
            if (digits.len > 15 or digits[0] == '0') return null;
            for (digits) |digit| if (!std.ascii.isDigit(digit)) return null;
            var text: [18]u8 = undefined;
            const span = try self.ast.addString(std.fmt.bufPrint(&text, "\"-{s}\"", .{digits}) catch unreachable);
            return try self.ast.addNode(.{ .tag = .string_literal, .span = span, .data = .{ .string_ref = span } });
        }

        fn needsNativeSetter(self: *const Transformer, member: Node) bool {
            if (!self.options.unsupported.default_params or member.tag != .method_definition) return false;
            const me = member.data.extra;
            if (self.ast.readExtra(me, ast_mod.MethodExtra.flags) & METHOD_FLAG_SETTER == 0) return false;
            const params_idx = self.ast.readExtraNode(me, ast_mod.MethodExtra.params);
            const params = self.ast.getNode(params_idx).data.list;
            for (self.ast.extra_data.items[params.start .. params.start + params.len]) |raw| {
                const param = self.ast.getNode(@fromBackingInt(raw));
                if (param.tag == .assignment_pattern) return true;
                if (param.tag == .formal_parameter and !self.ast.readExtraNode(param.data.extra, ast_mod.FormalParameterExtra.default).isNone()) return true;
            }
            return false;
        }

        /// computed property가 있는 object_expression을 sequence expression으로 변환.
        ///
        /// { a: 1, [k]: v, b: 2 }
        /// → (_a = { a: 1 }, _a[k] = v, _a.b = 2, _a)
        pub fn lowerComputedProperties(self: *Transformer, node: Node) Transformer.Error!NodeIndex {
            return lowerComputedPropertiesWithSource(self, .none, node, null);
        }

        pub fn lowerComputedPropertiesWithSource(self: *Transformer, source_object: NodeIndex, node: Node, origins: ?*const @import("object_builtin_reference.zig").AccessorOrigins) Transformer.Error!NodeIndex {
            return lowerComputedPropertiesImpl(self, source_object, node, origins, false);
        }

        /// Suspension planning already visited every key/value/function body.
        /// Share property-definition semantics without re-entering those nodes.
        const VisitedGroupFinalizer = struct {
            source_object: NodeIndex,
            origins: ?*const @import("object_builtin_reference.zig").AccessorOrigins,

            pub fn finalize(context: @This(), transformer: *Transformer, group: NodeIndex) Transformer.Error!NodeIndex {
                return finishVisitedGroup(transformer, context.source_object, transformer.ast.getNode(group), context.origins);
            }
        };

        pub fn lowerObjectWithVisitedChildren(self: *Transformer, source_object: NodeIndex, node: Node, properties: []const NodeIndex, origins: ?*const @import("object_builtin_reference.zig").AccessorOrigins) Transformer.Error!NodeIndex {
            if (!self.options.unsupported.object_spread) return finishVisitedGroup(self, source_object, node, origins);
            return es_helpers.lowerObjectSpreadPropsWithFinalizer(self, properties, node.span, VisitedGroupFinalizer{ .source_object = source_object, .origins = origins });
        }

        fn finishVisitedGroup(self: *Transformer, source_object: NodeIndex, node: Node, origins: ?*const @import("object_builtin_reference.zig").AccessorOrigins) Transformer.Error!NodeIndex {
            if (self.options.unsupported.object_extensions and hasComputedProperty(self, node))
                return lowerComputedPropertiesImpl(self, source_object, node, origins, true);
            return self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = node.data });
        }

        fn keyArgument(self: *Transformer, key: NodeIndex, visited: bool) Transformer.Error!NodeIndex {
            if (visited) {
                const node = self.ast.getNode(key);
                if (node.tag == .computed_property_key) return node.data.unary.operand;
                if (node.tag == .string_literal) return key;
            }
            return es_helpers.buildDefinePropertyKeyArg(self, key);
        }

        fn lowerComputedPropertiesImpl(self: *Transformer, source_object: NodeIndex, node: Node, origins: ?*const @import("object_builtin_reference.zig").AccessorOrigins, visited: bool) Transformer.Error!NodeIndex {
            const span = node.span;
            const members_start = node.data.list.start;
            const members_len = node.data.list.len;

            // 임시 변수 생성
            const temp_capture = try es_helpers.reserveTrackedTempIdentity(self, span);
            const temp_span = temp_capture.span;
            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);

            // Phase 1: collect the prefix before the first member requiring
            // ordered property definition (including ES5 default setters).
            // 이 루프는 읽기만 하므로 슬라이스 안전.
            var first_computed: usize = members_len;
            {
                const members = self.ast.extra_data.items[members_start .. members_start + members_len];
                for (members, 0..) |raw_idx, idx| {
                    const member = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
                    if (needsPropertyDefinitionLowering(self, member)) {
                        first_computed = idx;
                        break;
                    }
                }
            }

            // _a = { prop1, prop2, ... } (computed 이전까지)
            // visitNode가 AST를 변형하므로 인덱스 루프 사용
            const obj_scratch_top = self.scratch.items.len;
            {
                var i_pre: u32 = 0;
                while (i_pre < @as(u32, @intCast(first_computed))) : (i_pre += 1) {
                    const raw_idx = self.ast.extra_data.items[members_start + i_pre];
                    const new_member: NodeIndex = if (visited) @fromBackingInt(raw_idx) else try self.visitNode(@fromBackingInt(raw_idx));
                    if (!new_member.isNone()) {
                        try self.scratch.append(self.allocator, new_member);
                    }
                }
            }
            const obj_list = try self.ast.addNodeList(self.scratch.items[obj_scratch_top..]);
            self.scratch.shrinkRetainingCapacity(obj_scratch_top);

            const obj_node = try self.ast.addNode(.{
                .tag = .object_expression,
                .span = span,
                .data = .{ .list = obj_list },
            });

            // _a = { ... }
            const temp_ref = try es_helpers.makeTempRefFromIdentity(self, temp_capture, temp_span, .{ .write = true });
            const init_assign = try self.ast.addNode(.{
                .tag = .assignment_expression,
                .span = span,
                .data = .{ .binary = .{ .left = temp_ref, .right = obj_node, .flags = 0 } },
            });

            // sequence expression 시작
            const seq_scratch_top = self.scratch.items.len;
            try self.scratch.append(self.allocator, init_assign);

            // Phase 2: computed 이후 property/method를 assignment / defineProperty로 변환.
            // visitNode가 AST를 변형하므로 인덱스 루프 사용.
            var i_post: u32 = @intCast(first_computed);
            while (i_post < members_len) : (i_post += 1) {
                const raw_idx = self.ast.extra_data.items[members_start + i_post];
                const member = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));

                if (member.tag == .spread_element) {
                    // spread는 es2018 변환이 먼저 처리하므로 여기 도달하지 않음.
                    continue;
                }

                if (member.tag == .method_definition) {
                    const me = member.data.extra;
                    const flags = self.ast.extra_data.items[me + 3];
                    const is_getter = (flags & METHOD_FLAG_GETTER) != 0;
                    const is_setter = (flags & METHOD_FLAG_SETTER) != 0;
                    // 일반/async/generator 메서드는 es2015_object_methods가 먼저 object_property로 변환한다.
                    // getter/setter 외의 메서드가 여기 도달하면 pass 순서가 깨진 것.
                    std.debug.assert(is_getter or is_setter);
                    const define_call = try emitDefineAccessor(self, source_object, origins, @fromBackingInt(@intCast(raw_idx)), is_getter, temp_capture, span, visited);
                    try self.scratch.append(self.allocator, define_call);
                    continue;
                }

                if (member.tag != .object_property) continue;

                const key_idx = member.data.binary.left;
                const val_idx = member.data.binary.right;
                if (key_idx.isNone()) continue;

                const pe = @import("parameter_environment.zig");
                // A runtime computed key names its function/class value: evaluate
                // it once into a temp (`_a[_b = k] = __name(fn, _b)`, #5527).
                // An anonymous class value is named inside its lowering instead.
                const class_key = !visited and try pe.runtimeKeyClass(self, key_idx, val_idx);
                if (!val_idx.isNone() and (class_key or try pe.needsRuntimeKeyName(self, key_idx, val_idx))) {
                    // Capture first: the class lowering reads the temp.
                    const captured = try pe.captureRuntimeKey(self, if (visited) self.ast.getNode(key_idx).data.unary.operand else try self.visitNode(self.ast.getNode(key_idx).data.unary.operand), span);
                    const bound = if (class_key)
                        try pe.bindRuntimeKeyClassWithProducerId(
                            self,
                            key_idx,
                            val_idx,
                            try es_helpers.makeIdentifierRefFromSpan(self, captured.temp.span),
                            captured.temp.temp_producer_id,
                        )
                    else
                        null;
                    var value = if (visited) val_idx else try self.visitNode(val_idx);
                    value = if (class_key)
                        try pe.finishRuntimeKeyClass(self, bound, val_idx, value, false, self.current_scope, span)
                    else
                        try pe.nameByTemp(self, value, captured.temp, null, span);
                    const obj_ref = try es_helpers.makeTempRefFromIdentity(self, temp_capture, temp_span, .{ .read = true });
                    // Object-literal properties create own data properties;
                    // assignment would invoke an inherited setter. The key
                    // temp is already ToPropertyKey-converted before the value.
                    const define = try makeOwnDataProperty(self, temp_capture, obj_ref, captured.key, value, span);
                    try self.scratch.append(self.allocator, define);
                    continue;
                }
                const new_val = if (val_idx.isNone())
                    // shorthand → key 복제
                    if (visited) key_idx else try self.visitNode(key_idx)
                else
                    try pe.nameLoweredProperty(self, if (visited) val_idx else try self.visitNode(val_idx), key_idx, val_idx, span);

                if (self.ast.getNode(key_idx).tag == .computed_property_key) {
                    var property_key = try keyArgument(self, key_idx, visited);
                    // An object is converted to a key before the value runs, and the call converts it after.
                    const early = !es_helpers.isPlainPrimitive(self, property_key) and !es_helpers.isInert(self, if (val_idx.isNone()) key_idx else val_idx);
                    if (early and (try pe.keyName(self, key_idx, false)) == null) {
                        self.runtime_helpers.to_property_key = true;
                        const to_property_key = try es_helpers.makeRuntimeHelperRef(self, "__toPropertyKey");
                        property_key = try es_helpers.makeCallExpr(self, to_property_key, &.{property_key}, span);
                    }
                    const obj_ref = try es_helpers.makeTempRefFromIdentity(self, temp_capture, temp_span, .{ .read = true });
                    const define = try makeOwnDataProperty(self, temp_capture, obj_ref, property_key, new_val, span);
                    try self.scratch.append(self.allocator, define);
                    continue;
                }

                // Every ordinary literal property creates an own data
                // property, including static names after the first computed key.
                // Only the source colon-form __proto__ has setter semantics.
                const direct_name = try self.ast.directStaticKeyName(self.allocator, key_idx);
                defer if (direct_name) |name| self.allocator.free(name);
                const prototype_setter = !val_idx.isNone() and direct_name != null and std.mem.eql(u8, direct_name.?, "__proto__");
                if (!prototype_setter) {
                    const obj_ref = try es_helpers.makeTempRefFromIdentity(self, temp_capture, temp_span, .{ .read = true });
                    const property_key = try keyArgument(self, key_idx, visited);
                    const define = try makeOwnDataProperty(self, temp_capture, obj_ref, property_key, new_val, span);
                    try self.scratch.append(self.allocator, define);
                    continue;
                }

                // _a[key] = val. #4249: key 종류별 dot(identifier) vs computed
                // (string/numeric/bigint/computed) 분기를 makeMemberFromKeyIdx 로
                // 위임(#4241 동형). 이전엔 비-computed 키를 무조건 static_member
                // (dot)로 emit → `_a."q\"z"`/`_a.10` 같은 비-identifier 키가
                // SyntaxError. property 키는 rename 비대상이라 makeMemberFromKeyIdx
                // 가 (computed inner 만 visit, 그 외 span 복사) 적절.
                const obj_ref = try es_helpers.makeTempRefFromIdentity(self, temp_capture, temp_span, .{ .read = true });
                const member_expr = try es_helpers.makeMemberFromKeyIdx(self, obj_ref, key_idx, span);

                const assign = try self.ast.addNode(.{
                    .tag = .assignment_expression,
                    .span = span,
                    .data = .{ .binary = .{ .left = member_expr, .right = new_val, .flags = 0 } },
                });
                try self.scratch.append(self.allocator, assign);
            }

            // 마지막에 _a 반환
            try self.scratch.append(self.allocator, try es_helpers.makeTempRefFromIdentity(self, temp_capture, temp_span, .{ .read = true }));

            // sequence_expression — paren 은 precedence 재유도가 처리 (#4042 PR8)
            const seq_list = try self.ast.addNodeList(self.scratch.items[seq_scratch_top..]);
            self.scratch.shrinkRetainingCapacity(seq_scratch_top);

            const seq = try self.ast.addNode(.{
                .tag = .sequence_expression,
                .span = span,
                .data = .{ .list = seq_list },
            });
            return seq;
        }

        fn isProtoShorthand(self: *const Transformer, member: Node) bool {
            if (member.tag != .object_property or !member.data.binary.right.isNone()) return false;
            const key = member.data.binary.left;
            if (key.isNone() or @backingInt(key) >= self.ast.nodes.items.len) return false;
            const node = self.ast.getNode(key);
            var decoded: [9]u8 = undefined;
            return node.tag == .identifier_reference and @import("../lexer/scanner.zig").Scanner.identifierTextEqualsAscii(self.ast.identifierNameText(node), "__proto__", &decoded);
        }

        fn makeOwnDataProperty(self: *Transformer, capture: es_helpers.TempIdentityCapture, object: NodeIndex, key: NodeIndex, value: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            self.runtime_helpers.public_field = true;
            const callee = try es_helpers.makeRuntimeHelperRef(self, "__publicField");
            const call = try es_helpers.makeCallExpr(self, callee, &.{ object, key, value }, span);
            self.ast.extra_data.items[self.ast.getNode(call).data.extra + 3] = ast_mod.CallFlags.defines_own;
            try @import("computed_object_helper_authority.zig").record(self, call, callee, .{ object, key, value }, capture);
            return call;
        }

        /// member의 key NodeIndex를 반환. object_property는 binary.left, method_definition은 extra[0].
        /// 해당 없는 tag는 NodeIndex.none.
        fn memberKeyIdx(self: *const Transformer, member: Node) NodeIndex {
            return switch (member.tag) {
                .object_property => member.data.binary.left,
                .method_definition => @fromBackingInt(@intCast(self.ast.extra_data.items[member.data.extra])),
                else => NodeIndex.none,
            };
        }

        /// getter/setter method_definition → `Object.defineProperty(_a, key, { get/set: fn, enumerable: true, configurable: true })`.
        /// 짝 맞추기는 하지 않음 — 인접하지 않아도 각 accessor마다 개별 defineProperty 호출.
        /// 후속 호출이 이전 descriptor의 get/set 필드를 보존하므로 동작은 정확하다 (ECMAScript ValidateAndApplyPropertyDescriptor).
        fn emitDefineAccessor(
            self: *Transformer,
            source_object: NodeIndex,
            origins: ?*const @import("object_builtin_reference.zig").AccessorOrigins,
            member_idx: NodeIndex,
            is_getter: bool,
            temp_capture: es_helpers.TempIdentityCapture,
            span: Span,
            visited: bool,
        ) Transformer.Error!NodeIndex {
            const member = self.ast.getNode(member_idx);
            const me = member.data.extra;
            const key_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[me + ast_mod.MethodExtra.key]));

            const native_setter = needsNativeSetter(self, member);
            const pe = @import("parameter_environment.zig");
            var func_expr = try pe.nameLoweredMember(
                self,
                try buildAccessorFunction(self, member_idx, span, visited),
                member_idx,
                .none,
                if (is_getter) "get " else "set ",
                self.current_scope,
                span,
            );
            // A runtime computed accessor key is evaluated once into a temp
            // that also names the accessor ("get <key>", #5527).
            var captured_key: ?NodeIndex = null;
            const key_node = self.ast.getNode(key_idx);
            if (key_node.tag == .computed_property_key and (try pe.keyName(self, key_idx, false)) == null) {
                const captured = try pe.captureRuntimeKey(self, if (visited) key_node.data.unary.operand else try self.visitNode(key_node.data.unary.operand), span);
                captured_key = captured.key;
                func_expr = try pe.nameByTemp(self, func_expr, captured.temp, if (is_getter) "get" else "set", span);
            }

            if (native_setter) {
                self.native_setter_used = true;
                const helper = try es_helpers.makeRuntimeHelperRef(self, "__nativeSetter");
                const arity = try es_helpers.makeNumericLiteral(self, 0);
                func_expr = try es_helpers.makeCallExpr(self, helper, &.{ func_expr, arity }, span);
            }

            const accessor_kind_span = try self.ast.addString(if (is_getter) "get" else "set");
            const accessor_kind = try es_helpers.makePropertyNameFromSpan(self, accessor_kind_span);
            const accessor_prop = try self.ast.addNode(.{
                .tag = .object_property,
                .span = span,
                .data = .{ .binary = .{ .left = accessor_kind, .right = func_expr, .flags = 0 } },
            });
            const enum_prop = try makeTrueProp(self, "enumerable", span);
            const config_prop = try makeTrueProp(self, "configurable", span);
            const desc_list = try self.ast.addNodeList(&.{ accessor_prop, enum_prop, config_prop });
            const desc_obj = try self.ast.addNode(.{
                .tag = .object_expression,
                .span = span,
                .data = .{ .list = desc_list },
            });

            const key_arg = captured_key orelse try keyArgument(self, key_idx, visited);

            const temp_ref = try es_helpers.makeTempRefFromIdentity(self, temp_capture, temp_capture.span, .{ .read = true });
            const object_span = try self.ast.addString("Object");
            const define_property_span = try self.ast.addString("defineProperty");
            if (source_object.isNone()) return es_helpers.buildObjectDefinePropertyCall(self, object_span, define_property_span, temp_ref, key_arg, desc_obj, span);
            const builtin = @import("object_builtin_reference.zig");
            const context = if (origins) |batch|
                builtin.captureAccessorWithOrigins(self, source_object, member_idx, batch) catch |err| return builtin.productionFailure(self, err)
            else
                builtin.captureAccessor(self, source_object, member_idx) catch |err| return builtin.productionFailure(self, err);
            if (@import("object_descriptor_helper.zig").makePinnedEvalCallee(self, context) catch |err| return builtin.productionFailure(self, err)) |helper| {
                return es_helpers.makeCallExpr(self, helper, &.{ temp_ref, key_arg, desc_obj }, span);
            }
            const object_ref = builtin.makeReference(self, context) catch |err| return builtin.productionFailure(self, err);
            const property = try es_helpers.makePropertyNameFromSpan(self, define_property_span);
            const callee = try es_helpers.makeStaticMember(self, object_ref, property, span);
            return es_helpers.makeCallExpr(self, callee, &.{ temp_ref, key_arg, desc_obj }, span);
        }

        /// Keep the accessor's original function scope and object home while lowering it
        /// into the descriptor's getter/setter function expression.
        fn buildAccessorFunction(self: *Transformer, member_idx: NodeIndex, span: Span, previsited: bool) Transformer.Error!NodeIndex {
            const member = self.ast.getNode(member_idx);
            const me = member.data.extra;
            const none = @backingInt(NodeIndex.none);
            const fn_expr = try self.ast.addNode(.{
                .tag = .function_expression,
                .span = span,
                .data = .{ .extra = try self.ast.addExtras(&.{
                    none,
                    self.ast.extra_data.items[me + ast_mod.MethodExtra.params],
                    self.ast.extra_data.items[me + ast_mod.MethodExtra.body],
                    0,
                    none,
                }) },
            });

            if (previsited) {
                try self.remapCopiedScopeOwner(member_idx, fn_expr);
                return fn_expr;
            }

            const home_saved = object_super.enterMethod(self, object_super.lookup(self, me));
            defer object_super.leaveMethod(self, home_saved);
            const saved_owner = self.synthetic_function_source_owner;
            const saved_node = self.synthetic_function_node;
            const saved_scope = self.current_scope;
            defer {
                self.synthetic_function_source_owner = saved_owner;
                self.synthetic_function_node = saved_node;
                self.current_scope = saved_scope;
            }
            self.synthetic_function_source_owner = member_idx;
            self.synthetic_function_node = fn_expr;
            if (self.semantic_edit_enabled) self.current_scope = self.originalFunctionScope(member_idx);

            const visited = try self.visitNode(fn_expr);
            try self.remapCopiedScopeOwner(member_idx, visited);
            return visited;
        }

        /// `{ name: true }` object_property 생성. name/true 는 intern map 으로 dedup.
        fn makeTrueProp(self: *Transformer, name: []const u8, span: Span) Transformer.Error!NodeIndex {
            const name_span = try self.ast.addString(name);
            const true_span = try self.ast.addString("true");
            const key = try es_helpers.makePropertyNameFromSpan(self, name_span);
            const val = try self.ast.addNode(.{
                .tag = .boolean_literal,
                .span = true_span,
                .data = .{ .none = 0 },
            });
            return self.ast.addNode(.{
                .tag = .object_property,
                .span = span,
                .data = .{ .binary = .{ .left = key, .right = val, .flags = 0 } },
            });
        }
    };
}

test "ES2015 computed module compiles" {
    _ = ES2015Computed;
}
