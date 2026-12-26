//! Class body member classification and field emission helpers for ES2015 class lowering.

const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const ast_walk = @import("../../parser/ast_walk.zig");
const ast_mod = @import("../../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const token_mod = @import("../../lexer/token.zig");
const Span = token_mod.Span;
const es_helpers = @import("../es_helpers.zig");
const methods_mod = @import("methods.zig");
const GeneratedSetterHandles = @import("../transformer/stage3_decorator_helpers.zig").GeneratedSetterHandles;

const MethodExtra = ast_mod.MethodExtra;
const PropertyExtra = ast_mod.PropertyExtra;
const PropertyFlags = ast_mod.PropertyFlags;

pub fn Members(comptime Transformer: type) type {
    return struct {
        const methods = methods_mod.Methods(Transformer);
        const MethodInfo = methods.MethodInfo;
        const AccessorInfo = methods.AccessorInfo;
        const buildBooleanProp = methods.buildBooleanProp;
        const buildValueProp = methods.buildValueProp;

        const FieldInfo = struct {
            key: NodeIndex,
            init: NodeIndex,
        };

        const StaticElement = union(enum) {
            field: FieldInfo,
            stmt: NodeIndex,
            /// classifyMembers 안에서 visit 가 보류된 raw static_block 본문 statement.
            /// caller 가 setupPrivateFieldMappings 로 매핑을 set 한 뒤 `visitDeferredStaticBlocks`
            /// 가 visit 해서 `.stmt` 로 in-place 대체한다 — 이 방식으로 source order 가 보존된다.
            raw_stmt: NodeIndex,
            /// `cm.static_private_fields` 안의 위치 — descriptor 선언이 앞선 static block 보다
            /// 먼저 초기화되지 않도록 소스 자리에 낸다 (#5696).
            private_field: usize,
        };

        const PrivateFieldInfo = struct {
            name: []const u8, // "#x" → "_x" 변환된 이름
            original_name: []const u8, // "#x" 원본 이름 (매칭용)
            init: NodeIndex, // 초기값 (none이면 undefined)
            binding_node: NodeIndex = .none,
            symbol_id: ?u32 = null,
        };

        const ComputedAccessorKeyBinding = struct {
            binding: NodeIndex,
            references: [2]NodeIndex,
        };

        /// instance field init 의 emission 정보를 source order 로 보존하는 union.
        /// 분류 단계 (classifyMembers) 에서는 raw key/init 만 push 하고, mapping 이 set 된 뒤에
        /// `emitInstanceInits` 가 한 번에 visit 해 statement 로 빌드한다.
        const InstanceInit = union(enum) {
            /// private field (`#x = init` 또는 accessor backing `#_x_acc = init`).
            /// idx 는 cm.private_fields 안의 위치를 가리킨다 — drain 시점에 pf.name/pf.init 으로 buildPrivateFieldInit.
            private_field: usize,
            /// public field (`x = init` 또는 `[k()] = init`).
            public_field: struct {
                key: NodeIndex,
                init: NodeIndex,
            },
        };

        /// 클래스 바디 멤버를 분류: constructor, methods, instance_inits (deferred), static_elements, accessors, private_fields, static_private_fields, private_methods.
        /// `static_elements`: static field/static block 을 소스 순서대로 보존한다 (TC39 spec — class evaluation 시
        /// 필드와 블록이 선언 순서대로 실행). 별도 array 로 나누면 순서 정보가 사라져 `static a; { use a; } static b;` 같은
        /// 의존 체인이 깨진다.
        ///
        /// `instance_inits`: instance field/private/accessor-backing init 을 deferred entry 로 source order 보존.
        /// classifyMembers 가 끝난 뒤 `setupPrivateFieldMappings` 로 매핑이 완성된 다음 `emitInstanceInits` 가
        /// 한 번에 visit + statement 빌드 → cm.instance_fields. visit 가 mapping 을 필요로 하기 때문에 분류와
        /// emission 을 phase 분리한 것 (이전엔 dual setup + 카운터로 우회).
        pub const ClassifiedMembers = struct {
            constructor_idx: ?NodeIndex,
            methods: std.ArrayList(MethodInfo),
            instance_fields: std.ArrayList(NodeIndex),
            instance_inits: std.ArrayList(InstanceInit) = .empty,
            static_elements: std.ArrayList(StaticElement),
            accessors: std.ArrayList(AccessorInfo),
            private_fields: std.ArrayList(PrivateFieldInfo),
            /// static private fields: descriptor 객체 패턴.
            /// instance private fields와 달리 WeakMap이 아닌 { writable: true, value: init } 객체로 변환.
            static_private_fields: std.ArrayList(PrivateFieldInfo),
            private_methods: std.ArrayList(Transformer.PrivateMethodMapping),
            /// accessor_property 합성으로 만드는 `#_<name>_acc` 원본 이름.
            /// `PrivateFieldInfo.original_name`은 private IdentifierName 비교용이라 안정적 slice가 필요.
            /// string_table slice는 후속 `addString` 호출의 realloc으로 dangling이 되므로 heap-owned 복사본을 유지한다.
            synthesized_private_names: std.ArrayList([]u8) = .empty,
            /// computed accessor key memoization 을 위한 `var _acc_key_N = <expr>;` statement 들.
            /// IIFE body 앞부분 (WeakSet 선언 직전) 에 배치되어 key 식이 한 번만 평가됨 (#1511).
            accessor_key_memos: std.ArrayList(NodeIndex) = .empty,
            /// Statements of a flattened generated static block. They can hold
            /// the decorator expressions of the source class.
            flattened_statements: std.ArrayList(NodeIndex) = .empty,
            /// `makeTempVarSpan`으로 만든 computed-key memo의 명시적 IIFE 바인딩 정보.
            computed_key_temp_bindings: std.ArrayList(es_helpers.ComputedKeyMemo) = .empty,
            /// Computed auto-accessor keys use a separately allocated exact name
            /// rather than a temp span, so their binding and getter/setter reads
            /// are registered directly once the class IIFE scope is known.
            computed_accessor_key_bindings: std.ArrayList(ComputedAccessorKeyBinding) = .empty,
            /// 클래스 IIFE 안에서 읽는, 바깥 스코프에서 선호이스트된 computed-key temp 참조.
            computed_key_temp_reads: std.ArrayList(NodeIndex) = .empty,
            /// instance field init에 arrow this 캡처가 필요한 경우 true.
            /// super class 없는 class에서 var _this = this; 삽입에 사용.
            fields_need_this_alias: bool = false,

            pub fn declaresPrivate(cm: *const ClassifiedMembers) bool {
                return cm.private_fields.items.len + cm.static_private_fields.items.len + cm.private_methods.items.len > 0;
            }

            pub fn deinit(cm: *ClassifiedMembers, allocator: std.mem.Allocator) void {
                for (cm.private_fields.items) |pf| {
                    allocator.free(pf.name);
                }
                for (cm.static_private_fields.items) |pf| {
                    allocator.free(pf.name);
                }
                for (cm.private_methods.items) |pm| {
                    allocator.free(pm.weakset_name);
                    allocator.free(pm.func_name);
                }
                for (cm.synthesized_private_names.items) |s| allocator.free(s);
                cm.methods.deinit(allocator);
                cm.instance_fields.deinit(allocator);
                cm.instance_inits.deinit(allocator);
                cm.static_elements.deinit(allocator);
                cm.accessors.deinit(allocator);
                cm.private_fields.deinit(allocator);
                cm.static_private_fields.deinit(allocator);
                cm.private_methods.deinit(allocator);
                cm.synthesized_private_names.deinit(allocator);
                cm.accessor_key_memos.deinit(allocator);
                cm.flattened_statements.deinit(allocator);
                cm.computed_key_temp_bindings.deinit(allocator);
                cm.computed_accessor_key_bindings.deinit(allocator);
                cm.computed_key_temp_reads.deinit(allocator);
            }
        };

        /// classifyMembers 가 보류한 `.raw_stmt` static block entry 를 visit 해서 `.stmt` 로 변환한다.
        fn appendStaticPrivateField(self: *Transformer, cm: *ClassifiedMembers, field: PrivateFieldInfo) Transformer.Error!void {
            try cm.static_elements.append(self.allocator, .{ .private_field = cm.static_private_fields.items.len });
            try cm.static_private_fields.append(self.allocator, field);
        }

        /// caller 는 이 함수 호출 전에 setupPrivateFieldMappings 로 매핑을 set 해야 한다 — 그래야 본문
        /// 안의 `this.#x` / `super.x` 등이 정확히 lowering 된다. 본문 visit 시 transformer state 를 static
        /// block 컨텍스트로 set (this_depth=0, current_super_is_static=true, receiver/class_name = class span).
        ///
        /// visit 결과가 none 이면 (declare 같은 strip 대상) 해당 entry 는 새 list 에서 drop —
        /// 원본 동작 (`if (!new_stmt.isNone()) append`) 과 동치.
        pub fn visitDeferredStaticBlocks(self: *Transformer, cm: *ClassifiedMembers, class_name_span: Span, output_scope: @import("../../semantic/scope.zig").ScopeId, source_class: NodeIndex) Transformer.Error!void {
            var has_raw = false;
            for (cm.static_elements.items) |elem| {
                if (elem == .raw_stmt) {
                    has_raw = true;
                    break;
                }
            }
            if (!has_raw) return;

            const static_ctx = try es_helpers.enterStaticInitContext(self, class_name_span);
            defer es_helpers.leaveStaticInitContext(self, static_ctx);

            // 본문 문장이 만든 보류/후행 노드(중첩 클래스 선언 `var C = …`, 키 temp 등)는 그 문장
            // 앞/뒤에 둔다. 그대로 두면 바깥 문장 목록으로 새어 클래스보다 앞(모듈 최상위)에 나간다.
            const pending_top = self.pending_nodes.items.len;
            defer self.pending_nodes.shrinkRetainingCapacity(pending_top);
            const trailing_top = self.trailing_nodes.items.len;
            defer self.trailing_nodes.shrinkRetainingCapacity(trailing_top);

            var new_elements: std.ArrayList(StaticElement) = .empty;
            errdefer new_elements.deinit(self.allocator);
            try new_elements.ensureTotalCapacity(self.allocator, cm.static_elements.items.len);
            for (cm.static_elements.items) |elem| {
                switch (elem) {
                    .raw_stmt => |raw| {
                        if (self.ast.getNode(raw).tag == .static_block) {
                            const lowered = try @import("../static_block_environment.zig").lower(self, raw, output_scope, class_name_span);
                            try new_elements.append(self.allocator, .{ .stmt = lowered });
                            continue;
                        }
                        // Stage 3 creates this exact metadata binding in its
                        // static block. Flattening emits the declaration in
                        // the class IIFE, so transfer its SID before visiting
                        // any initializer or callback that reads it.
                        if (self.semantic_edit_enabled and self.ast.getNode(raw).tag == .variable_declaration) {
                            const declaration = self.ast.getNode(raw);
                            const start = self.readU32(declaration.data.extra, 1);
                            const len = self.readU32(declaration.data.extra, 2);
                            for (0..len) |i| {
                                const declarator: NodeIndex = @fromBackingInt(self.ast.extra_data.items[start + i]);
                                const binding = self.readNodeIdx(self.ast.getNode(declarator).data.extra, 0);
                                const identity = self.stage3_metadata_binding_ids.fetchRemove(@backingInt(binding)) orelse continue;
                                const sid = @backingInt(identity.value);
                                if (self.getSymbolIdAt(binding) != sid)
                                    return giveUp(self, "flattened Stage 3 metadata lost its producer identity", .{});
                                try self.relocateOutputSymbolAs(sid, output_scope, binding);
                            }
                        }
                        if (self.semantic_edit_enabled and self.ast.getNode(raw).tag == .block_statement) {
                            const body_scope = self.outputOwnedScope(raw) orelse return giveUp(self, "retained static body has no source owner", .{});
                            const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
                            const old_parent = scopes[body_scope.toIndex()].parent;
                            try self.reparentGeneratedBodyScopes(old_parent, output_scope, raw);
                        } else if (self.semantic_edit_enabled) {
                            const source_scope = self.outputOwnedScope(source_class) orelse return giveUp(self, "flattened static block has no source class owner", .{});
                            const strict_context = @import("../class_strict_context.zig");
                            try strict_context.moveInitializerScopes(self, raw, source_scope, source_scope, output_scope);
                            try strict_context.moveSourceReferences(self, raw, source_scope, source_scope, output_scope);
                        }
                        const visited = blk: {
                            const saved_scope = self.current_scope;
                            self.current_scope = output_scope;
                            defer self.current_scope = saved_scope;
                            break :blk try self.visitNode(raw);
                        };
                        for (self.pending_nodes.items[pending_top..]) |pending|
                            try new_elements.append(self.allocator, .{ .stmt = pending });
                        self.pending_nodes.shrinkRetainingCapacity(pending_top);
                        if (!visited.isNone()) {
                            try new_elements.append(self.allocator, .{ .stmt = visited });
                            try cm.flattened_statements.append(self.allocator, visited);
                        }
                        for (self.trailing_nodes.items[trailing_top..]) |trailing|
                            try new_elements.append(self.allocator, .{ .stmt = trailing });
                        self.trailing_nodes.shrinkRetainingCapacity(trailing_top);
                    },
                    else => try new_elements.append(self.allocator, elem),
                }
            }
            cm.static_elements.deinit(self.allocator);
            cm.static_elements = new_elements;
        }

        /// `cm.instance_inits` 의 deferred entry 를 source order 로 visit 해서 statement 를 빌드하고
        /// `cm.instance_fields` 에 push. caller 는 이 함수를 호출하기 전에 `setupPrivateFieldMappings` 로
        /// 매핑을 set 해 둬야 한다 — 이후 `this.#x` / `_x.get(this)` 등의 lowering 이 정확히 이루어진다.
        ///
        /// derived class 안의 instance field init 은 arrow this 캡처가 `_this` 별칭으로 lowering 되도록
        /// `super_call_this_alias` context 를 set 한다 (super class 가 있을 때만).
        pub fn emitInstanceInits(self: *Transformer, cm: *ClassifiedMembers, span: Span) Transformer.Error!void {
            if (cm.instance_inits.items.len == 0) return;

            const saved_field_alias = self.super_call_this_alias;
            const saved_needs_this = self.needs_this_var;
            // Deferred field initializers are visited after class traversal may
            // have returned to an enclosing static method. Their lexical super
            // base is always the instance prototype, regardless of that caller.
            const saved_super_is_static = self.current_super_is_static;
            const saved_method_is_static = self.current_method_is_static;
            self.current_super_is_static = false;
            self.current_method_is_static = false;
            const saved_new_target = self.new_target_ctx;
            self.new_target_ctx = .field_initializer;
            defer self.new_target_ctx = saved_new_target;
            if (self.current_super_class != null) {
                self.super_call_this_alias = true;
            }
            defer self.super_call_this_alias = saved_field_alias;
            // The fields get their values when `super()` has returned.
            const saved_ready = self.this_ready_after;
            self.this_ready_after = 0;
            defer self.this_ready_after = saved_ready;
            defer self.current_super_is_static = saved_super_is_static;
            defer self.current_method_is_static = saved_method_is_static;

            var group: std.ArrayList(NodeIndex) = .empty;
            defer group.deinit(self.allocator);
            var grouped: std.StringHashMapUnmanaged(void) = .empty;
            defer grouped.deinit(self.allocator);
            for (cm.instance_inits.items) |entry| {
                if (entry == .public_field) if (try fieldKey(self, entry.public_field.key)) |key| {
                    if (try hasPlainValue(self, entry.public_field.init)) {
                        if (grouped.contains(key)) {
                            try cm.instance_fields.append(self.allocator, try buildFieldGroup(self, group.items, span));
                            group.clearRetainingCapacity();
                            grouped.clearRetainingCapacity();
                        }
                        const property = try buildFieldProperty(self, key, entry.public_field.init, span);
                        if (self.needs_this_var and !saved_needs_this) cm.fields_need_this_alias = true;
                        self.needs_this_var = saved_needs_this;
                        try group.append(self.allocator, property);
                        try grouped.put(self.allocator, key, {});
                        continue;
                    }
                };
                if (group.items.len > 0) {
                    try cm.instance_fields.append(self.allocator, try buildFieldGroup(self, group.items, span));
                    group.clearRetainingCapacity();
                    grouped.clearRetainingCapacity();
                }
                const init_stmt = switch (entry) {
                    .private_field => |idx| blk: {
                        const pf = cm.private_fields.items[idx];
                        break :blk try buildPrivateFieldInit(self, pf.name, pf.symbol_id, pf.init, span);
                    },
                    .public_field => |pub_init| blk: {
                        const this_node = try self.ast.addNode(.{
                            .tag = .this_expression,
                            .span = span,
                            .data = .{ .none = 0 },
                        });
                        break :blk try buildFieldAssign(self, this_node, pub_init.key, pub_init.init, span);
                    },
                };
                if (self.needs_this_var and !saved_needs_this) {
                    cm.fields_need_this_alias = true;
                }
                self.needs_this_var = saved_needs_this;
                try cm.instance_fields.append(self.allocator, init_stmt);
            }
            if (group.items.len > 0) try cm.instance_fields.append(self.allocator, try buildFieldGroup(self, group.items, span));
        }

        /// The name of a field that can be written as the key of an object literal. Keys that
        /// are numbers change the order there, and `__proto__` is no property.
        fn fieldKey(self: *Transformer, key: NodeIndex) Transformer.Error!?[]const u8 {
            if (!self.options.use_define_for_class_fields) return null;
            const node = self.ast.getNode(key);
            if (node.tag != .identifier_reference and node.tag != .binding_identifier) return null;
            const name = self.ast.identifierNameText(node);
            for (name, 0..) |c, i| if (!std.ascii.isAlphabetic(c) and c != '_' and c != '$' and (i == 0 or !std.ascii.isDigit(c))) return null;
            if (name.len == 0 or std.mem.eql(u8, name, "__proto__")) return null;
            return try self.stableName(name);
        }

        /// Whether nobody can tell when `value` is evaluated: literals, functions, and arrays and
        /// objects of these.
        fn hasPlainValue(self: *Transformer, value: NodeIndex) Transformer.Error!bool {
            var stack: std.ArrayList(NodeIndex) = .empty;
            defer stack.deinit(self.allocator);
            try stack.append(self.allocator, value);
            while (stack.pop()) |index| {
                if (index.isNone()) continue;
                const node = self.ast.getNode(index);
                switch (node.tag) {
                    .null_literal, .boolean_literal, .numeric_literal, .string_literal => {},
                    .arrow_function_expression, .function_expression => {},
                    .parenthesized_expression => try stack.append(self.allocator, node.data.unary.operand),
                    // `void 0`, `-1`, `!0`
                    .unary_expression => if (self.ast.getNode(self.readNodeIdx(node.data.extra, 0)).tag != .numeric_literal) return false,
                    .array_expression => {
                        var items = self.ast.iterateExtraList(node.data.list);
                        while (items.next()) |item| try stack.append(self.allocator, item);
                    },
                    .object_expression => {
                        var properties = self.ast.iterateExtraList(node.data.list);
                        while (properties.next()) |property| {
                            const entry = self.ast.getNode(property);
                            if (entry.tag != .object_property or entry.data.binary.right.isNone()) return false;
                            switch (self.ast.getNode(entry.data.binary.left).tag) {
                                .identifier_reference, .binding_identifier, .string_literal, .numeric_literal => {},
                                else => return false,
                            }
                            try stack.append(self.allocator, entry.data.binary.right);
                        }
                    },
                    else => return false,
                }
            }
            return true;
        }

        /// `key: value`. An object literal names a function after its key.
        fn buildFieldProperty(self: *Transformer, key: []const u8, init: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const pe = @import("../parameter_environment.zig");
            const function = if (init.isNone()) null else pe.functionRoot(self, init);
            const name = if (function) |raw| self.parameter_inferred_names.fetchRemove(raw) else null;
            var value = if (init.isNone()) try es_helpers.makeVoidZero(self, span) else try self.visitNode(init);
            if (name) |entry| if (self.ast.getNode(value).tag != .function_expression) {
                value = try pe.nameValue(self, value, entry.value, span);
            };
            return self.ast.addNode(.{
                .tag = .object_property,
                .span = span,
                .data = .{ .binary = .{ .left = try es_helpers.makePropertyName(self, key), .right = value, .flags = 0 } },
            });
        }

        fn buildFieldGroup(self: *Transformer, properties: []const NodeIndex, span: Span) Transformer.Error!NodeIndex {
            self.runtime_helpers.public_field = true;
            const object = try self.ast.addNode(.{ .tag = .this_expression, .span = span, .data = .{ .none = 0 } });
            const fields = try self.ast.addNode(.{ .tag = .object_expression, .span = span, .data = .{ .list = try self.ast.addNodeList(properties) } });
            const callee = try es_helpers.makeRuntimeHelperRef(self, "__publicField");
            return es_helpers.makeExprStmt(self, try es_helpers.makeCallExpr(self, callee, &.{ object, fields }, span), span);
        }

        /// Field initializers execute in the constructor. Move only scopes
        /// reached from their original value expressions; computed keys and
        /// decorators still execute while defining the class.
        pub fn moveInstanceInitScopes(self: *Transformer, cm: *ClassifiedMembers, class_scope: @import("../../semantic/scope.zig").ScopeId, ctor_scope: @import("../../semantic/scope.zig").ScopeId) Transformer.Error!void {
            if (!self.semantic_edit_enabled) return;
            const scopes = if (self.semantic_editor) |*e| e.scopes.items else self.scopes;
            var stack: std.ArrayList(NodeIndex) = .empty;
            defer stack.deinit(self.allocator);
            var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer seen.deinit(self.allocator);
            var frontier: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer frontier.deinit(self.allocator);
            for (cm.instance_inits.items) |entry| {
                const init = switch (entry) {
                    .private_field => |index| cm.private_fields.items[index].init,
                    .public_field => |field| field.init,
                };
                if (!init.isNone()) {
                    try @import("../class_strict_context.zig").moveSourceReferences(self, init, class_scope, class_scope, ctor_scope);
                    try stack.append(self.allocator, init);
                }
            }
            while (stack.pop()) |idx| {
                if (idx.isNone()) continue;
                const raw = @backingInt(idx);
                if (seen.contains(raw)) continue;
                try seen.put(self.allocator, raw, {});
                const owner = self.transformed_scope_owner_map.get(raw) orelse
                    (if (self.semantic_editor) |*e| e.scope_owner_map.get(raw) else null) orelse self.scope_owner_map.get(raw);
                if (owner) |scope_raw| {
                    var cursor: @import("../../semantic/scope.zig").ScopeId = @fromBackingInt(@intCast(scope_raw));
                    var steps: usize = 0;
                    while (!cursor.isNone() and cursor != class_scope and steps < scopes.len) : (steps += 1) {
                        const parent = scopes[cursor.toIndex()].parent;
                        if (parent == class_scope) {
                            try frontier.put(self.allocator, cursor.toIndex(), {});
                            break;
                        }
                        cursor = parent;
                    }
                }
                var children = ast_walk.children(self.ast, self.ast.getNode(idx));
                while (children.next()) |child| try stack.append(self.allocator, child);
            }
            var roots = frontier.keyIterator();
            while (roots.next()) |raw| try self.reparentGeneratedScope(@fromBackingInt(@intCast(raw.*)), ctor_scope);
        }

        /// instance + static private field 매핑을 빌드하여 current_private_fields에 설정.
        /// 반환값: 매핑 총 개수 (defer에서 free 판단용).
        pub fn setupPrivateFieldMappings(
            self: *Transformer,
            cm: *ClassifiedMembers,
            name_span: Span,
            helper_scope: @import("../../semantic/scope.zig").ScopeId,
            declaration_span: Span,
        ) Transformer.Error!usize {
            const total = cm.private_fields.items.len + cm.static_private_fields.items.len;
            if (total == 0) return 0;

            var mappings = try self.allocator.alloc(Transformer.PrivateFieldMapping, total);
            for (cm.private_fields.items, 0..) |*pf, i| {
                if (self.semantic_edit_enabled) {
                    const binding = try es_helpers.makeExactSyntheticBinding(self, pf.name);
                    const id = try self.declareSyntheticInScope(binding, declaration_span, .variable_var, helper_scope) orelse
                        return giveUp(self, "private field helper has no direct SymbolId", .{});
                    pf.binding_node = binding;
                    pf.symbol_id = @backingInt(id);
                    try self.private_helper_symbol_ids.put(self.allocator, @backingInt(id), {});
                }
                mappings[i] = .{
                    .original_name = pf.original_name,
                    .var_name = pf.name,
                    .binding_node = pf.binding_node,
                    .symbol_id = pf.symbol_id,
                };
            }
            // 매핑은 방문 내내 보관된다 — 리네임된 이름(`string_table`)이면 조각이 옮겨질 수 있다(#4768).
            const class_name = try self.stableName(self.ast.getText(name_span));
            // 이 span 이 지금 낮추는 클래스 이름이면 그 바인딩 심볼을 참조에 물려준다 (#4760).
            const cls = self.current_class_name_node;
            const class_name_node: NodeIndex = if (!cls.isNone() and std.meta.eql(self.ast.getNode(cls).data.string_ref, name_span)) cls else .none;
            for (cm.static_private_fields.items, 0..) |*pf, i| {
                if (self.semantic_edit_enabled) {
                    const binding = try es_helpers.makeExactSyntheticBinding(self, pf.name);
                    const id = try self.declareSyntheticInScope(binding, declaration_span, .variable_var, helper_scope) orelse
                        return giveUp(self, "static private field helper has no direct SymbolId", .{});
                    pf.binding_node = binding;
                    pf.symbol_id = @backingInt(id);
                    try self.private_helper_symbol_ids.put(self.allocator, @backingInt(id), {});
                }
                mappings[cm.private_fields.items.len + i] = .{
                    .original_name = pf.original_name,
                    .var_name = pf.name,
                    .class_name = class_name,
                    .binding_node = pf.binding_node,
                    .symbol_id = pf.symbol_id,
                    .class_name_node = class_name_node,
                };
            }
            self.current_private_fields = mappings;
            return total;
        }

        pub fn classifyMembers(self: *Transformer, body_idx: NodeIndex, span: Span, class_name_span: Span) Transformer.Error!ClassifiedMembers {
            const body_node = self.ast.getNode(body_idx);
            const members_start = body_node.data.list.start;
            const members_len = body_node.data.list.len;

            var cm = ClassifiedMembers{
                .constructor_idx = null,
                .methods = .empty,
                .instance_fields = .empty,
                .static_elements = .empty,
                .accessors = .empty,
                .private_fields = .empty,
                .static_private_fields = .empty,
                .private_methods = .empty,
            };
            var private_names = try es_helpers.PrivateNameAllocator.initFor(self);
            defer private_names.deinit();

            // 분류 phase — visitNode 호출 없이 metadata 만 모은다. instance field init / accessor backing 의
            // 실제 statement build 는 caller 가 setupPrivateFieldMappings 로 매핑을 set 한 뒤
            // `emitInstanceInits` 로 한 번에 처리한다. 이 phase 분리로 init 안의 `this.#x` 참조가 항상
            // 완성된 매핑 (regular private + accessor backing 포함) 으로 lowering 된다.
            var m_loop: u32 = 0;
            while (m_loop < members_len) : (m_loop += 1) {
                const raw_idx = self.ast.extra_data.items[members_start + m_loop];
                const member = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));

                if (member.tag == .method_definition) {
                    const me = member.data.extra;
                    const key: NodeIndex = self.readNodeIdx(me, MethodExtra.key);
                    const flags = self.readU32(me, MethodExtra.flags);
                    const is_static = (flags & ast_mod.MethodFlags.is_static) != 0;
                    const is_abstract = (flags & ast_mod.MethodFlags.is_abstract) != 0;
                    const is_declare = (flags & ast_mod.MethodFlags.is_declare) != 0;
                    const pm_kind = es_helpers.privateMethodKindFromFlags(flags);
                    const kind = @backingInt(pm_kind);

                    // 본문 없는 메서드 스트리핑: abstract, declare, TS 오버로드 시그니처
                    const method_body: NodeIndex = @fromBackingInt(@intCast(self.readU32(me, MethodExtra.body)));
                    if (is_abstract or is_declare or method_body.isNone()) continue;

                    if (!is_static and es_helpers.isConstructorKey(self, key)) {
                        cm.constructor_idx = @fromBackingInt(@intCast(raw_idx));
                        continue;
                    }

                    // private method (#method) / private getter/setter → WeakSet + standalone function 분류.
                    // getter/setter 의 경우 kind 로 func_name suffix 구분 (_get / _set), WeakSet 은
                    // emit 시 name 기준 dedupe 되므로 같은 name 의 get/set 쌍이 하나의 WeakSet 공유 (#1523).
                    if (!key.isNone()) {
                        const key_node = self.ast.getNode(key);
                        if (key_node.tag == .private_identifier) {
                            const orig_name = self.ast.getText(key_node.span); // "#bar"

                            const names = try private_names.makePrivateMethodNames(orig_name, pm_kind);

                            try cm.private_methods.append(self.allocator, .{
                                .member_idx = @fromBackingInt(@intCast(raw_idx)),
                                .source_member_idx = @fromBackingInt(@intCast(self.scope_owner_origins.get(raw_idx) orelse raw_idx)),
                                .class_name = if (is_static) try self.stableName(self.ast.getText(class_name_span)) else null,
                                .class_name_node = self.current_class_name_node,
                                .original_name = orig_name,
                                .weakset_name = names.ws_name,
                                .func_name = names.fn_name,
                                .member_span = member.span,
                                .kind = pm_kind,
                            });
                            continue;
                        }
                    }

                    const member_idx = if (!key.isNone() and self.ast.getNode(key).tag == .computed_property_key) blk: {
                        const memo_key = try memoizeStaticComputedFieldKey(self, &cm, self.ast.getNode(key).data.unary.operand, member.span);
                        break :blk try es_helpers.replaceMethodDefinitionKey(self, @fromBackingInt(@intCast(raw_idx)), memo_key);
                    } else @as(NodeIndex, @fromBackingInt(@intCast(raw_idx)));
                    // Field computed-key prehoisting can already have copied this
                    // method before classification. Keep the analyzer's exact owner.
                    const source_member_idx: NodeIndex = @fromBackingInt(@intCast(self.scope_owner_origins.get(raw_idx) orelse raw_idx));

                    if (kind == 1 or kind == 2) {
                        try cm.accessors.append(self.allocator, .{
                            .member_idx = member_idx,
                            .source_member_idx = source_member_idx,
                            .is_static = is_static,
                            .is_getter = kind == 1,
                            .member_span = member.span,
                        });
                    } else {
                        try cm.methods.append(self.allocator, .{
                            .member_idx = member_idx,
                            .source_member_idx = source_member_idx,
                            .is_static = is_static,
                            .member_span = member.span,
                        });
                    }
                } else if (self.options.strip_types and self.ast.isTypeOnlyMember(member)) {
                    continue;
                } else if (member.tag == .property_definition) {
                    const pe = member.data.extra;
                    const key: NodeIndex = self.readNodeIdx(pe, PropertyExtra.key);
                    const init_val: NodeIndex = self.readNodeIdx(pe, PropertyExtra.init);
                    const flags = self.readU32(pe, PropertyExtra.flags);
                    const is_static = (flags & ast_mod.PropertyFlags.is_static) != 0;

                    // private field (#x) → cm.private_fields/static_private_fields 에 등록.
                    // instance 의 경우 source order 추적용으로 instance_inits 에도 entry 를 push —
                    // emitInstanceInits 가 매핑 set 후에 buildPrivateFieldInit 으로 statement 를 만든다.
                    const key_node = self.ast.getNode(key);
                    if (key_node.tag == .private_identifier) {
                        const orig_name_owned = try self.allocator.dupe(u8, self.ast.getText(key_node.span));
                        try cm.synthesized_private_names.append(self.allocator, orig_name_owned);
                        const field_info = PrivateFieldInfo{
                            .name = try private_names.makePrivateVarName(orig_name_owned),
                            .original_name = orig_name_owned,
                            .init = init_val,
                        };
                        if (is_static) {
                            try appendStaticPrivateField(self, &cm, field_info);
                        } else {
                            const idx = cm.private_fields.items.len;
                            try cm.private_fields.append(self.allocator, field_info);
                            try cm.instance_inits.append(self.allocator, .{ .private_field = idx });
                        }
                        continue;
                    }

                    if (is_static and (!init_val.isNone() or self.options.use_define_for_class_fields)) {
                        const static_key = if (key_node.tag == .computed_property_key)
                            try memoizeStaticComputedFieldKey(self, &cm, key_node.data.unary.operand, span)
                        else
                            key;
                        // Define semantics defines `static u;` too, as `undefined` (#5714).
                        const static_init = if (init_val.isNone()) try es_helpers.makeVoidZero(self, member.span) else init_val;
                        try cm.static_elements.append(self.allocator, .{ .field = .{ .key = static_key, .init = static_init } });
                    } else if (!is_static and (!init_val.isNone() or self.options.use_define_for_class_fields)) {
                        // 실제 statement build + visitNode 는 emitInstanceInits 가 매핑 set 후에 처리.
                        // init 이 없어도 define 의미론에선 필드가 **존재해야** 한다
                        // (`'u' in obj === true`) — `void 0` 으로 정의한다 (#4629).
                        try cm.instance_inits.append(self.allocator, .{ .public_field = .{ .key = key, .init = init_val } });
                    }
                } else if (member.tag == .static_block) {
                    const sb_body_idx = member.data.unary.operand;
                    // Only an actual source static-block environment owns this
                    // storage. Synthetic Stage3 metadata keeps its flattening
                    // protocol and is not disguised as a source environment.
                    const source_owner = self.outputOwnedScope(@fromBackingInt(raw_idx));
                    const source_scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
                    const owns_environment = if (source_owner) |owner| source_scopes[owner.toIndex()].kind == .class_static_block else !self.semantic_edit_enabled and raw_idx < self.parser_node_count;
                    if (owns_environment) {
                        try cm.static_elements.append(self.allocator, .{ .raw_stmt = @fromBackingInt(raw_idx) });
                        continue;
                    }
                    if (!sb_body_idx.isNone()) {
                        const sb_body = self.ast.getNode(sb_body_idx);
                        if (sb_body.tag == .block_statement) {
                            // 본문 visit 는 deferred — static block 안의 `this?.#x` 가 lowering 되려면
                            // private mapping 이 set 되어 있어야 하고, accessor backing 이 main loop 가
                            // 더 진행되며 cm.private_fields 에 추가된다. 둘이 끝난 뒤 visitDeferredStaticBlocks
                            // 가 .raw_stmt 를 visit 해 .stmt 로 대체.
                            // Enum outer declarations have real lexical AST
                            // storage. Keep their containing block as an actual
                            // output owner instead of erasing its environment.
                            var enum_stack: std.ArrayList(NodeIndex) = .empty;
                            defer enum_stack.deinit(self.allocator);
                            try enum_stack.append(self.allocator, sb_body_idx);
                            var contains_enum = false;
                            while (enum_stack.pop()) |candidate| {
                                if (candidate.isNone()) continue;
                                const child = self.ast.getNode(candidate);
                                if (child.tag == .ts_enum_declaration) {
                                    contains_enum = true;
                                    break;
                                }
                                switch (child.tag) {
                                    .function_declaration, .function_expression, .function, .arrow_function_expression, .method_definition, .class_declaration, .class_expression => continue,
                                    else => {},
                                }
                                var children = @import("../../parser/ast_walk.zig").children(self.ast, child);
                                while (children.next()) |descendant| try enum_stack.append(self.allocator, descendant);
                            }
                            if (contains_enum) {
                                try cm.static_elements.append(self.allocator, .{ .raw_stmt = sb_body_idx });
                                continue;
                            }
                            const sb_stmts_start = sb_body.data.list.start;
                            const sb_stmts_len = sb_body.data.list.len;
                            var i_loop: u32 = 0;
                            while (i_loop < sb_stmts_len) : (i_loop += 1) {
                                const sb_raw = self.ast.extra_data.items[sb_stmts_start + i_loop];
                                try cm.static_elements.append(self.allocator, .{ .raw_stmt = @fromBackingInt(@intCast(sb_raw)) });
                            }
                        }
                    }
                } else if (member.tag == .accessor_property) {
                    try classifyAccessorProperty(self, &cm, &private_names, member, span);
                } else {
                    return giveUp(self, "classifyMembers: unexpected member tag {s}", .{@tagName(member.tag)});
                }
            }

            return cm;
        }

        /// Bind memo temps and key reads after the class IIFE scope is known.
        /// Static computed fields use an explicit `var` inside that IIFE, so
        /// their temp must be removed from the enclosing function's later
        /// temp sweep.
        pub fn bindComputedKeyTempsForClass(self: *Transformer, cm: *ClassifiedMembers, scope: @import("../../semantic/scope.zig").ScopeId, span: Span, source_class: NodeIndex) Transformer.Error!void {
            for (cm.accessor_key_memos.items) |fragment| {
                try @import("../worklet_class_clone.zig").moveHoistedKeyReferences(self, source_class, fragment, scope);
                if (self.semantic_edit_enabled) {
                    const source_scope = self.outputOwnedScope(source_class) orelse
                        return giveUp(self, "computed class key lost its actual source class owner", .{});
                    if (scope.isNone()) return giveUp(self, "computed class key lost its reserved IIFE owner", .{});
                    // These exact memo declarations execute inside the class
                    // IIFE. Move only their source-scope reads/provenance, not
                    // method bodies, heritage arguments, or outer prehoists.
                    // Functions inside a key keep their own scopes and IDs;
                    // only their lexical root is reparented to the real IIFE.
                    const strict = @import("../class_strict_context.zig");
                    try strict.moveInitializerScopes(self, fragment, source_scope, source_scope, scope);
                    try strict.moveSourceReferences(self, fragment, source_scope, source_scope, scope);
                }
            }
            return bindComputedKeyTemps(self, cm, scope, span);
        }

        pub fn bindComputedKeyTemps(self: *Transformer, cm: *ClassifiedMembers, scope: @import("../../semantic/scope.zig").ScopeId, span: Span) Transformer.Error!void {
            if (!self.semantic_edit_enabled) return;
            if (scope.isNone() and (cm.computed_key_temp_bindings.items.len > 0 or
                cm.computed_accessor_key_bindings.items.len > 0 or cm.computed_key_temp_reads.items.len > 0))
                return giveUp(self, "computed class keys have no exact output IIFE scope", .{});

            for (cm.computed_key_temp_reads.items) |ref|
                _ = try es_helpers.trackKnownHoistedTempRef(self, ref, scope, .{ .read = true });

            for (cm.computed_key_temp_bindings.items) |memo| {
                const symbol = (try self.declareSyntheticTempInScope(memo.binding, span, scope)) orelse
                    return giveUp(self, "computed class key temp binding has no exact SymbolId", .{});
                try self.recordTempProducerSymbolId(memo.temp_producer_id, symbol);
                try self.registerHoistedTempProducerBinding(memo.binding, memo.temp_producer_id);
                try self.bindPendingTempProducerReferencesInScope(
                    memo.temp_producer_id,
                    symbol,
                    memo.temp_span,
                    scope,
                );
                if (!try self.trackKnownSyntheticTempReferenceByIdInScope(symbol, memo.computed_ref, scope, .{ .read = true }))
                    try self.addSyntheticRefInScope(memo.computed_ref, symbol, scope, .{ .read = true });
            }

            for (cm.computed_accessor_key_bindings.items) |memo| {
                const symbol = (try self.declareSyntheticInScope(memo.binding, span, .variable_var, scope)) orelse
                    return giveUp(self, "computed auto-accessor key has no direct SymbolId", .{});
                for (memo.references) |reference|
                    try self.addSyntheticRefInScope(reference, symbol, scope, .{ .read = true });
            }
        }

        pub fn flushComputedKeyTempProducerReferences(
            self: *Transformer,
            cm: *ClassifiedMembers,
            scope: @import("../../semantic/scope.zig").ScopeId,
        ) Transformer.Error!void {
            if (!self.semantic_edit_enabled) return;
            for (cm.computed_key_temp_bindings.items) |memo| {
                const producer_id = memo.temp_producer_id orelse
                    return giveUp(self, "computed class key temp has no producer ID", .{});
                const raw_symbol = self.getSymbolIdAt(memo.binding) orelse
                    return giveUp(self, "computed class key temp binding has no exact SymbolId", .{});
                if (self.temp_symbols_by_producer_id.get(producer_id) != raw_symbol)
                    return giveUp(self, "computed class key temp producer changed its exact SymbolId", .{});
                try self.bindPendingTempProducerReferencesInScope(
                    producer_id,
                    @fromBackingInt(@intCast(raw_symbol)),
                    memo.temp_span,
                    scope,
                );
            }
        }

        /// `accessor x = init;` → private backing + getter/setter. public / private / computed 키 모두 처리 (#1511).
        /// Stage 3 decorator 경로는 class_decorator.zig 가 처리하므로 여기선 decorator 없는 ES5 직접 경로만.
        fn classifyAccessorProperty(
            self: *Transformer,
            cm: *ClassifiedMembers,
            private_names: *es_helpers.PrivateNameAllocator,
            member: Node,
            span: Span,
        ) Transformer.Error!void {
            const pe = member.data.extra;
            const key_idx = self.readNodeIdx(pe, PropertyExtra.key);
            const init_idx = self.readNodeIdx(pe, PropertyExtra.init);
            const flags = self.readU32(pe, PropertyExtra.flags);
            const is_static = (flags & PropertyFlags.is_static) != 0;

            const key_node = self.ast.getNode(key_idx);
            if (key_node.tag == .private_identifier) {
                return classifyPrivateAccessorProperty(self, cm, private_names, key_node, init_idx, is_static, member.span, span);
            }
            if (key_node.tag == .computed_property_key) {
                return classifyComputedAccessorProperty(self, cm, private_names, key_idx, init_idx, is_static, member.span, span);
            }

            // `accessor 'a-b'` 나 `accessor 5` 의 이름은 변수 이름이 될 수 없다.
            const is_literal = key_node.tag == .string_literal or key_node.tag == .numeric_literal or key_node.tag == .bigint_literal;
            const storage_name_owned = try accessorStorageName(self, cm, if (is_literal) "" else self.ast.getText(key_node.span));
            const storage_span = try self.ast.addString(storage_name_owned);

            const pfi = PrivateFieldInfo{
                .name = try private_names.makePrivateVarName(storage_name_owned),
                .original_name = storage_name_owned,
                .init = init_idx,
            };
            if (is_static) {
                try appendStaticPrivateField(self, cm, pfi);
            } else {
                const idx = cm.private_fields.items.len;
                try cm.private_fields.append(self.allocator, pfi);
                try cm.instance_inits.append(self.allocator, .{ .private_field = idx });
            }

            const getter_idx = try buildAccessorGetter(self, try copyAccessorKey(self, key_node), storage_span, is_static, span);
            try cm.accessors.append(self.allocator, .{
                .member_idx = getter_idx,
                .is_static = is_static,
                .is_getter = true,
                // 동일 accessor_property 에서 파생된 getter/setter 는 같은 원본 span 공유 —
                // 둘이 paired 로 emit 되어 첫 번째(getter) 의 member_span 에서 한 번만 comment flush.
                .member_span = member.span,
            });

            const setter = try buildAccessorSetter(self, try copyAccessorKey(self, key_node), storage_span, is_static, span);
            try cm.accessors.append(self.allocator, .{
                .member_idx = setter.method,
                .generated_setter_parameter = setter.parameter,
                .generated_setter_value_reference = setter.value_reference,
                .is_static = is_static,
                .is_getter = false,
                .member_span = member.span,
            });
        }

        /// `accessor #x = init;` — decorator 없는 private accessor 는 plain private field 와 관찰 동치.
        /// 디코레이터 미지원 경로이므로 instance: 기존 WeakSet 기반 getter/setter 합성, static: 간단히
        /// static_private_field 로 등록 (spec-helper 가 이미 Foo-branded read/write 수행) (#1511).
        fn classifyPrivateAccessorProperty(
            self: *Transformer,
            cm: *ClassifiedMembers,
            private_names: *es_helpers.PrivateNameAllocator,
            key_node: Node,
            init_idx: NodeIndex,
            is_static: bool,
            member_span: Span,
            span: Span,
        ) Transformer.Error!void {
            const orig_name = self.ast.getText(key_node.span); // "#x"

            if (is_static) {
                // static private accessor 는 class-singleton — 별도 backing / synthesis 없이 그대로
                // static private field 로 등록하면 `this.#x` / `this.#x = v` 가 __classStaticPrivateFieldSpec(Get|Set) 로 lowering.
                const pfi = PrivateFieldInfo{
                    .name = try private_names.makePrivateVarName(orig_name),
                    .original_name = orig_name,
                    .init = init_idx,
                };
                try appendStaticPrivateField(self, cm, pfi);
                return;
            }

            const bare_private = orig_name[1..]; // "x" (# 제거)
            const storage_name_owned = try accessorStorageName(self, cm, bare_private);
            const storage_span = try self.ast.addString(storage_name_owned);

            const pfi = PrivateFieldInfo{
                .name = try private_names.makePrivateVarName(storage_name_owned),
                .original_name = storage_name_owned,
                .init = init_idx,
            };
            const idx = cm.private_fields.items.len;
            try cm.private_fields.append(self.allocator, pfi);
            try cm.instance_inits.append(self.allocator, .{ .private_field = idx });

            // getter/setter 의 key 는 동일 private_identifier "#x" 를 각각 새 노드로 생성 (AST 노드 공유 금지).
            const priv_key_get = try self.ast.addNode(.{
                .tag = .private_identifier,
                .span = key_node.span,
                .data = .{ .string_ref = key_node.span },
            });
            const getter_return = try makePrivateFieldAccess(self, storage_span, span);
            const getter_idx = try self.buildGetterMethod(priv_key_get, getter_return, false, span);
            if (self.semantic_edit_enabled) _ = try self.addGeneratedFunctionScope(self.current_scope, getter_idx);

            const priv_key_set = try self.ast.addNode(.{
                .tag = .private_identifier,
                .span = key_node.span,
                .data = .{ .string_ref = key_node.span },
            });
            const setter_target = try makePrivateFieldAccess(self, storage_span, span);
            const setter = try self.buildSetterMethodWithHandles(priv_key_set, setter_target, false, span);
            if (self.semantic_edit_enabled) {
                const setter_scope = try self.addGeneratedFunctionScope(self.current_scope, setter.method);
                const parameter_node = self.ast.getNode(setter.parameter);
                const value_symbol = (try self.declareSyntheticInScope(
                    setter.parameter,
                    parameter_node.span,
                    .parameter,
                    setter_scope,
                )) orelse return giveUp(self, "private accessor setter parameter has no direct SymbolId", .{});
                try self.addSyntheticRefInScope(setter.value_reference, value_symbol, setter_scope, .{ .read = true });
            }

            const get_names = try private_names.makePrivateMethodNames(orig_name, .getter);
            try cm.private_methods.append(self.allocator, .{
                .member_idx = getter_idx,
                .source_member_idx = getter_idx,
                .original_name = orig_name,
                .weakset_name = get_names.ws_name,
                .func_name = get_names.fn_name,
                .member_span = member_span,
                .kind = .getter,
            });

            const set_names = try private_names.makePrivateMethodNames(orig_name, .setter);
            try cm.private_methods.append(self.allocator, .{
                .member_idx = setter.method,
                .source_member_idx = setter.method,
                .original_name = orig_name,
                .weakset_name = set_names.ws_name,
                .func_name = set_names.fn_name,
                .member_span = member_span,
                .kind = .setter,
            });
        }

        /// `accessor [k] = init;` — 사이드이펙트 없는 key memoization 을 IIFE 범위에 var 선언으로 캐시,
        /// private backing `#_comp_N_acc` + computed get/set 를 accessors 에 등록 — emitMembers 가 computed
        /// 분기로 Object.defineProperty(proto, _k, { get, set }) 를 emit (#1524 공용 경로 재사용).
        fn classifyComputedAccessorProperty(
            self: *Transformer,
            cm: *ClassifiedMembers,
            private_names: *es_helpers.PrivateNameAllocator,
            key_idx: NodeIndex,
            init_idx: NodeIndex,
            is_static: bool,
            member_span: Span,
            span: Span,
        ) Transformer.Error!void {
            // 고유 backing 이름 — computed 는 바깥 관찰 가능 이름이 없으니 counter 로 unique.
            const seq = cm.synthesized_private_names.items.len;
            const storage_name_owned = try std.fmt.allocPrint(self.allocator, "#_comp_{d}_acc", .{seq});
            try cm.synthesized_private_names.append(self.allocator, storage_name_owned);
            const storage_span = try self.ast.addString(storage_name_owned);

            const pfi = PrivateFieldInfo{
                .name = try private_names.makePrivateVarName(storage_name_owned),
                .original_name = storage_name_owned,
                .init = init_idx,
            };
            if (is_static) {
                try appendStaticPrivateField(self, cm, pfi);
            } else {
                const idx = cm.private_fields.items.len;
                try cm.private_fields.append(self.allocator, pfi);
                try cm.instance_inits.append(self.allocator, .{ .private_field = idx });
            }

            // key memoization — IIFE body 앞에 `var _acc_key_N = <key_expr>;` 선언 추가, 이후 get/set 은
            // 이 변수를 computed_property_key 로 참조. emitMembers 는 computed 분기로 Object.defineProperty(proto, _acc_key_N, ...).
            const key_node = self.ast.getNode(key_idx);
            const inner_expr = key_node.data.unary.operand;
            const mem_var_base = try std.fmt.allocPrint(self.allocator, "_acc_key_{d}", .{seq});
            defer self.allocator.free(mem_var_base);
            const mem_var_name = try private_names.makeUniqueName(mem_var_base);
            try cm.synthesized_private_names.append(self.allocator, mem_var_name); // allocator 소유 보관용 재사용
            const mem_var_span = try self.ast.addString(mem_var_name);
            const mem_var_binding = try es_helpers.makeExactSyntheticBindingFromSpan(self, mem_var_span);
            const visited_inner = try self.visitNode(inner_expr);
            try cm.computed_key_temp_reads.append(self.allocator, visited_inner);
            const memo_declarator = try es_helpers.makeDeclarator(self, mem_var_binding, visited_inner, span);
            const var_decl = try es_helpers.makeVarDeclaration(self, &.{memo_declarator}, .@"var", span);
            try cm.accessor_key_memos.append(self.allocator, var_decl);

            // computed key 노드: computed_property_key(identifier_reference("_acc_key_N")) — getter/setter 각 1개씩.
            const getter_ref = try es_helpers.makeExactSyntheticRefFromSpan(self, mem_var_span);
            const getter_key = try es_helpers.makeComputedKeyRef(self, getter_ref, span);
            const getter_return = try makePrivateFieldAccess(self, storage_span, span);
            const getter_idx = try buildComputedAccessorGetter(self, getter_key, getter_return, is_static, span);
            try cm.accessors.append(self.allocator, .{
                .member_idx = getter_idx,
                .is_static = is_static,
                .is_getter = true,
                .member_span = member_span,
            });

            const setter_ref = try es_helpers.makeExactSyntheticRefFromSpan(self, mem_var_span);
            const setter_key = try es_helpers.makeComputedKeyRef(self, setter_ref, span);
            const setter_target = try makePrivateFieldAccess(self, storage_span, span);
            const setter = try buildComputedAccessorSetter(self, setter_key, setter_target, is_static, span);
            try cm.accessors.append(self.allocator, .{
                .member_idx = setter.method,
                .generated_setter_parameter = setter.parameter,
                .generated_setter_value_reference = setter.value_reference,
                .is_static = is_static,
                .is_getter = false,
                .member_span = member_span,
            });
            try cm.computed_accessor_key_bindings.append(self.allocator, .{
                .binding = mem_var_binding,
                .references = .{ getter_ref, setter_ref },
            });
        }

        fn memoizeStaticComputedFieldKey(self: *Transformer, cm: anytype, key_expr: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const memo = try es_helpers.memoizeComputedKey(self, key_expr, span, false);
            try cm.accessor_key_memos.append(self.allocator, memo.decl);
            try cm.computed_key_temp_bindings.append(self.allocator, memo);
            try cm.computed_key_temp_reads.append(self.allocator, memo.value_ref);
            return memo.computed_key;
        }

        /// computed accessor getter method_definition 생성. `get [_acc_key_N]() { return return_expr; }`.
        fn buildComputedAccessorGetter(self: *Transformer, computed_key: NodeIndex, return_expr: NodeIndex, is_static: bool, span: Span) Transformer.Error!NodeIndex {
            return self.buildGetterMethod(computed_key, return_expr, is_static, span);
        }

        /// computed accessor setter method_definition 생성. `set [_acc_key_N](value) { assign_target = value; }`.
        fn buildComputedAccessorSetter(self: *Transformer, computed_key: NodeIndex, assign_target: NodeIndex, is_static: bool, span: Span) Transformer.Error!GeneratedSetterHandles {
            return self.buildSetterMethodWithHandles(computed_key, assign_target, is_static, span);
        }

        /// 자동 접근자의 값을 담을 private 이름. `accessor x`, `static accessor x`, `accessor #x` 가
        /// 한 클래스에 같이 있을 수 있어 겹치면 번호를 붙인다. `cm` 이 문자열을 소유한다.
        fn accessorStorageName(self: *Transformer, cm: *ClassifiedMembers, base: []const u8) Transformer.Error![]const u8 {
            var name = try std.fmt.allocPrint(self.allocator, "#_{s}_acc", .{base});
            errdefer self.allocator.free(name);
            var suffix: usize = 2;
            while (for (cm.synthesized_private_names.items) |known| {
                if (std.mem.eql(u8, known, name)) break true;
            } else false) : (suffix += 1) {
                const next = try std.fmt.allocPrint(self.allocator, "#_{s}{d}_acc", .{ base, suffix });
                self.allocator.free(name);
                name = next;
            }
            try cm.synthesized_private_names.append(self.allocator, name);
            return name;
        }

        /// getter 와 setter 가 하나씩 갖는 이름. 따옴표나 숫자로 쓴 이름은 그 모양 그대로다.
        fn copyAccessorKey(self: *Transformer, key: Node) Transformer.Error!NodeIndex {
            return switch (key.tag) {
                .string_literal, .numeric_literal, .bigint_literal => self.ast.addNode(key),
                else => es_helpers.makePropertyNameFromSpan(self, key.span),
            };
        }

        /// `this.#storage` — private_field_expression 태그 필수 (static_member_expression으로 만들면
        /// transformer.zig:899의 private field WeakMap 변환 dispatch를 못 탄다 — silent drop).
        fn makePrivateFieldAccess(self: *Transformer, storage_span: Span, span: Span) Transformer.Error!NodeIndex {
            const this_node = try self.ast.addNode(.{
                .tag = .this_expression,
                .span = span,
                .data = .{ .none = 0 },
            });
            const storage_ref = try self.ast.addNode(.{
                .tag = .private_identifier,
                .span = storage_span,
                .data = .{ .string_ref = storage_span },
            });
            const extra = try self.ast.addExtras(&.{
                @backingInt(this_node), @backingInt(storage_ref), 0,
            });
            return self.ast.addNode(.{
                .tag = .private_field_expression,
                .span = span,
                .data = .{ .extra = extra },
            });
        }

        fn buildAccessorGetter(
            self: *Transformer,
            getter_key: NodeIndex,
            storage_span: Span,
            is_static: bool,
            span: Span,
        ) Transformer.Error!NodeIndex {
            const return_expr = try makePrivateFieldAccess(self, storage_span, span);
            return self.buildGetterMethod(getter_key, return_expr, is_static, span);
        }

        fn buildAccessorSetter(
            self: *Transformer,
            setter_key: NodeIndex,
            storage_span: Span,
            is_static: bool,
            span: Span,
        ) Transformer.Error!GeneratedSetterHandles {
            const assign_target = try makePrivateFieldAccess(self, storage_span, span);
            return self.buildSetterMethodWithHandles(setter_key, assign_target, is_static, span);
        }

        /// _x.set(this, init) expression_statement 생성.
        fn buildPrivateFieldInit(self: *Transformer, name: []const u8, raw_symbol_id: ?u32, init_idx: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const wm_ref = try es_helpers.makePrivateExactSyntheticRef(self, name, raw_symbol_id);
            const set_prop = try es_helpers.makePropertyName(self, "set");
            const callee = try es_helpers.makeStaticMember(self, wm_ref, set_prop, span);
            const this_node = try self.ast.addNode(.{
                .tag = .this_expression,
                .span = span,
                .data = .{ .none = 0 },
            });
            const new_init = if (!init_idx.isNone()) try self.visitNode(init_idx) else try es_helpers.makeVoidZero(self, span);
            const call = try es_helpers.makeCallExpr(self, callee, &.{ this_node, new_init }, span);

            return self.ast.addNode(.{
                .tag = .expression_statement,
                .span = span,
                .data = .{ .unary = .{ .operand = call, .flags = 0 } },
            });
        }

        /// obj.key = init 또는 obj[computedKey] = init expression_statement 생성.
        /// instance field: obj = this, static field: obj = ClassName identifier.
        fn buildFieldAssign(self: *Transformer, obj: NodeIndex, key_idx: NodeIndex, init_idx: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            try es_helpers.trackKnownHoistedComputedKeyRef(self, key_idx, self.current_scope);
            // define 의미론이면 own property 를 *정의*해야 한다 — 상위 클래스 setter 를
            // 타지 않고, 초기값 없는 필드도 존재해야 한다 (#4629). static 쪽은 예전부터
            // 같은 이유로 defineProperty 를 쓰고 있었다(buildStaticFieldDefineProperty).
            if (self.options.use_define_for_class_fields) {
                self.runtime_helpers.public_field = true;
                const key_arg = try es_helpers.buildDefinePropertyKeyArg(self, key_idx);
                const value = if (!init_idx.isNone()) try visitKeyedInit(self, key_idx, init_idx, span) else try es_helpers.makeVoidZero(self, span);
                const callee = try es_helpers.makeRuntimeHelperRef(self, "__publicField");
                const call = try es_helpers.makeCallExpr(self, callee, &.{ obj, key_arg, value }, span);
                return es_helpers.makeExprStmt(self, call, span);
            }
            const member = try es_helpers.makeMemberFromKeyIdx(self, obj, key_idx, span);
            const new_init = try visitKeyedInit(self, key_idx, init_idx, span);
            const assign = try self.ast.addNode(.{
                .tag = .assignment_expression,
                .span = span,
                .data = .{ .binary = .{ .left = member, .right = new_init, .flags = 0 } },
            });
            return self.ast.addNode(.{
                .tag = .expression_statement,
                .span = span,
                .data = .{ .unary = .{ .operand = assign, .flags = 0 } },
            });
        }

        /// `Object.defineProperty(Class, key, { configurable: true, enumerable: true, writable: true, value: init })`.
        /// 단순 `Class.key = init` 대입 대신 [[DefineOwnProperty]] 시맨틱이 필요한 이유 — TC39
        /// `ClassFieldDefinitionEvaluation` 은 항상 fresh data descriptor 를 install 한다. 예: `static name = "Custom"`
        /// 의 경우 Function.prototype 으로부터 상속된 `name` 슬롯이 non-writable 이라 단순 대입은 strict mode 에서 throw 한다.
        /// A field value named by a runtime computed key (#5527).
        fn visitKeyedInit(self: *Transformer, key_idx: NodeIndex, init_idx: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const pe = @import("../parameter_environment.zig");
            const bound = try pe.bindRuntimeKeyClass(self, key_idx, init_idx, key_idx);
            const value = try self.visitNode(init_idx);
            return namedByRuntimeKey(self, try pe.finishRuntimeKeyClass(self, bound, init_idx, value, false, self.current_scope, span), key_idx, init_idx, span);
        }

        fn namedByRuntimeKey(self: *Transformer, value: NodeIndex, key_idx: NodeIndex, init_idx: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const pe = @import("../parameter_environment.zig");
            if (!try pe.needsRuntimeKeyName(self, key_idx, init_idx)) return value;
            return pe.nameByRuntimeKey(self, value, key_idx, null, self.current_scope, span);
        }

        fn buildStaticFieldDefineProperty(self: *Transformer, obj: NodeIndex, key_idx: NodeIndex, init_idx: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const new_init = try visitKeyedInit(self, key_idx, init_idx, span);
            const config_prop = try buildBooleanProp(self, "configurable", true, span);
            const enumerable_prop = try buildBooleanProp(self, "enumerable", true, span);
            const writable_prop = try buildBooleanProp(self, "writable", true, span);
            const value_prop = try buildValueProp(self, new_init, span);
            const desc_list = try self.ast.addNodeList(&.{ config_prop, enumerable_prop, writable_prop, value_prop });
            const desc_obj = try self.ast.addNode(.{
                .tag = .object_expression,
                .span = span,
                .data = .{ .list = desc_list },
            });

            const obj_str_span = try self.ast.addString("Object");
            const dp_str_span = try self.ast.addString("defineProperty");
            const key_arg = try es_helpers.buildDefinePropertyKeyArg(self, key_idx);
            const call = try es_helpers.buildObjectDefinePropertyCall(self, obj_str_span, dp_str_span, obj, key_arg, desc_obj, span);
            return self.ast.addNode(.{
                .tag = .expression_statement,
                .span = span,
                .data = .{ .unary = .{ .operand = call, .flags = 0 } },
            });
        }

        pub fn buildStaticFieldDefinePropertyWithCtx(self: *Transformer, obj: NodeIndex, key_idx: NodeIndex, init_idx: NodeIndex, class_name_span: Span, span: Span, output_scope: @import("../../semantic/scope.zig").ScopeId) Transformer.Error!NodeIndex {
            const source_scope = self.current_scope;
            if (self.semantic_edit_enabled and !init_idx.isNone()) {
                // Capture the exact field handoff before the generic child
                // scope mover consumes its original unresolved use scope.
                try @import("../class_strict_context.zig").moveStaticFieldReferences(self, init_idx, source_scope, output_scope);
                try self.reparentGeneratedBodyScopes(source_scope, output_scope, init_idx);
                // The class scope already sits inside the output scope, so scopes
                // born under it still need to leave the class with the initializer.
                try @import("../class_strict_context.zig").moveInitializerScopes(self, init_idx, source_scope, source_scope, output_scope);
            }
            self.current_scope = output_scope;
            defer self.current_scope = source_scope;
            const saved_temps = self.initializer_temps;
            defer self.initializer_temps = saved_temps;
            self.initializer_temps = @import("../class_strict_context.zig").initializerTemps(self, output_scope, null);
            const static_ctx = try es_helpers.enterStaticInitContext(self, class_name_span);
            defer es_helpers.leaveStaticInitContext(self, static_ctx);
            return buildStaticFieldDefineProperty(self, obj, key_idx, init_idx, span);
        }
    };
}
