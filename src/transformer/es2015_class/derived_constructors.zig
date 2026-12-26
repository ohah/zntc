//! Derived-constructor body and `this` alias helpers for ES2015 class lowering.

const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const ast_mod = @import("../../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const token_mod = @import("../../lexer/token.zig");
const Span = token_mod.Span;
const ScopeId = @import("../../semantic/scope.zig").ScopeId;
const es_helpers = @import("../es_helpers.zig");

pub fn DerivedConstructors(comptime Transformer: type) type {
    return struct {
        fn makeThisAliasRef(self: *Transformer) Transformer.Error!NodeIndex {
            const ref = try es_helpers.makeSyntheticRef(self, "_this");
            if (self.semantic_edit_enabled and self.capture_frame != 0) {
                try self.trackLexicalCaptureRef(ref, .none, .this_value);
                if (self.active_derived_constructor_new_target) |owner| {
                    if (owner.capture_frame == self.capture_frame) {
                        const id = owner.this_symbol_id orelse return giveUp(self, "derived initializer has no reserved this SID", .{});
                        if (self.getSymbolIdAt(ref) != @as(u32, @backingInt(id))) return giveUp(self, "reserved derived capture lost its exact SID", .{});
                    }
                }
            }
            return ref;
        }

        /// The end of a `super()` that is a statement of the constructor body itself. What stands
        /// behind it runs only after it, functions that are made there included.
        pub fn thisReadyAfter(self: *Transformer, body: NodeIndex) ?u32 {
            if (body.isNone()) return null;
            const node = self.ast.getNode(body);
            if (node.tag != .block_statement and node.tag != .function_body) return null;
            var statements = self.ast.iterateExtraList(node.data.list);
            while (statements.next()) |statement| {
                const expression = self.ast.getNode(statement);
                if (expression.tag != .expression_statement) continue;
                const call = self.ast.getNode(es_helpers.unwrapTransparentWrappers(self, expression.data.unary.operand));
                if (call.tag == .call_expression and @import("super_props.zig").SuperProps(Transformer).isSuperCall(self, call)) return expression.span.end;
            }
            return null;
        }

        /// `super()` as a statement of the constructor body, if nothing else in the constructor
        /// can call it. It runs once, and `this` is not set before.
        pub fn onlySuperCall(self: *Transformer, constructor: NodeIndex, body: NodeIndex) @import("../failure.zig").Error!NodeIndex {
            const after = thisReadyAfter(self, body) orelse return .none;
            const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
            const scope = self.outputOwnedScope(constructor) orelse return .none;
            if (scope.toIndex() >= scopes.len or scopes[scope.toIndex()].subtree_has_direct_eval) return .none;
            var found: NodeIndex = .none;
            var stack: std.ArrayList(NodeIndex) = .empty;
            defer stack.deinit(self.allocator);
            try stack.append(self.allocator, constructor);
            while (stack.pop()) |index| {
                if (index.isNone()) continue;
                const node = self.ast.getNode(index);
                if (node.tag == .call_expression and @import("super_props.zig").SuperProps(Transformer).isSuperCall(self, node)) {
                    if (!found.isNone()) return .none;
                    found = index;
                }
                var children = @import("../../parser/ast_walk.zig").children(self.ast, node);
                while (children.next()) |child| try stack.append(self.allocator, child);
            }
            return if (!found.isNone() and self.ast.getNode(found).span.end <= after) found else .none;
        }

        fn thisIsReady(self: *const Transformer, span: Span) bool {
            const after = self.this_ready_after orelse return false;
            return after == 0 or (span.start & ast_mod.Ast.STRING_TABLE_BIT == 0 and span.start >= after);
        }

        /// `this` of a derived constructor or of one of its fields.
        pub fn buildDerivedThis(self: *Transformer, span: Span) Transformer.Error!NodeIndex {
            return if (thisIsReady(self, span)) makeThisAliasRef(self) else buildAssertThisInitialized(self, span);
        }

        pub fn buildAssertThisInitialized(self: *Transformer, span: Span) Transformer.Error!NodeIndex {
            const helper = try es_helpers.makeRuntimeHelperRef(self, "__assertThisInitialized");
            const this_ref = try makeThisAliasRef(self);
            self.runtime_helpers.derived_constructor = true;
            return es_helpers.makeCallExpr(self, helper, &.{this_ref}, span);
        }

        fn buildPossibleConstructorReturn(self: *Transformer, value: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const helper = try es_helpers.makeRuntimeHelperRef(self, "__possibleConstructorReturn");
            const this_ref = try makeThisAliasRef(self);
            self.runtime_helpers.derived_constructor = true;
            return es_helpers.makeCallExpr(self, helper, &.{ value, this_ref }, span);
        }

        /// derived constructor의 직접 return을 `__possibleConstructorReturn(value, _this)`로 감싼다.
        /// 중첩 함수/클래스의 return은 별도 this 바인딩이므로 건드리지 않는다.
        pub fn transformDerivedConstructorReturns(self: *Transformer, idx: NodeIndex) Transformer.Error!void {
            if (idx.isNone()) return;
            const saved_scope = self.current_scope;
            if (self.semantic_edit_enabled) {
                if (self.outputOwnedScope(idx)) |scope| self.current_scope = scope;
            }
            defer self.current_scope = saved_scope;
            const node = self.ast.getNode(idx);

            switch (node.tag) {
                .function_expression,
                .function_declaration,
                .function,
                .arrow_function_expression,
                .class_expression,
                .class_declaration,
                .method_definition,
                => return,
                .return_statement => {
                    const operand = node.data.unary.operand;
                    const replacement = if (operand.isNone())
                        try buildDerivedThis(self, node.span)
                    else
                        try buildPossibleConstructorReturn(self, operand, node.span);
                    self.ast.nodes.items[@backingInt(idx)].data.unary.operand = replacement;
                    return;
                },
                else => {},
            }

            switch (node.tag.dataKind()) {
                .leaf => return,
                .unary => {
                    try transformDerivedConstructorReturns(self, node.data.unary.operand);
                },
                .binary => {
                    try transformDerivedConstructorReturns(self, node.data.binary.left);
                    try transformDerivedConstructorReturns(self, node.data.binary.right);
                },
                .ternary => {
                    try transformDerivedConstructorReturns(self, node.data.ternary.a);
                    try transformDerivedConstructorReturns(self, node.data.ternary.b);
                    try transformDerivedConstructorReturns(self, node.data.ternary.c);
                },
                .list => {
                    var iter = self.ast.iterateExtraList(node.data.list);
                    while (iter.next()) |child| {
                        try transformDerivedConstructorReturns(self, child);
                    }
                },
                .extra => {
                    const e = node.data.extra;
                    for (node.tag.extraChildOffsets()) |offset| {
                        try transformDerivedConstructorReturns(self, self.ast.readExtraNode(e, offset));
                    }
                    for (node.tag.extraListOffsets()) |list_offset| {
                        const start = self.ast.readExtra(e, list_offset[0]);
                        const len = self.ast.readExtra(e, list_offset[1]);
                        var iter = self.ast.iterateExtraList(.{ .start = start, .len = len });
                        while (iter.next()) |child| {
                            try transformDerivedConstructorReturns(self, child);
                        }
                    }
                },
            }
        }

        /// derived constructor body를 후처리:
        /// 1. body 앞에 var _this; 선언 추가
        /// 2. super() 직후에 instance fields 삽입
        /// 3. 나머지 constructor body
        /// 4. body 끝에 return __assertThisInitialized(_this); 추가
        ///
        /// ES6 스펙: class fields는 super() 직후, constructor body 이전에 초기화.
        /// lowerSuperCall이 _this = __callSuper(...) 대입식을 생성하므로,
        /// 해당 대입식을 포함하는 statement를 찾아 그 직후에 fields를 삽입한다.
        pub fn postProcessDerivedConstructorBody(self: *Transformer, body: NodeIndex, param_stmts: []const NodeIndex, instance_fields: []const NodeIndex, span: Span) Transformer.Error!NodeIndex {
            const body_node = self.ast.getNode(body);
            if (body_node.tag != .block_statement) return body;
            // The caller can pass a slice of scratch; field rebuilding and body
            // assembly both grow it. Keep the authoritative fragment stable.
            const stable_fields = try self.allocator.dupe(NodeIndex, instance_fields);
            defer self.allocator.free(stable_fields);
            var use_exact_sites = self.semantic_edit_enabled;
            for (stable_fields) |field| {
                if (self.ast.getNode(field).tag != .expression_statement) use_exact_sites = false;
            }

            const stmts_list = body_node.data.list;
            // extra_data.items slice를 먼저 캡처하면, buildVarDecl 등이 extra_data를
            // grow시켜 재할당하면 dangling pointer가 됨.
            // 따라서 인덱스만 저장하고, 사용할 때 다시 접근한다.
            const stmts_start = stmts_list.start;
            const stmts_len = stmts_list.len;

            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);

            // The exact handle was reserved before visiting the explicit
            // constructor body so every lowered super() can carry its SID.
            // Emit that same binding here, before body statements.
            const new_target = self.active_derived_constructor_new_target orelse
                return giveUp(self, "derived constructor body has no _newTarget handle", .{});
            const new_target_decl = try es_helpers.makeVarDeclaration(
                self,
                &.{try es_helpers.makeDeclarator(
                    self,
                    new_target.binding,
                    try es_helpers.makeThisDotConstructor(self, span),
                    span,
                )},
                .@"var",
                span,
            );
            try self.scratch.append(self.allocator, new_target_decl);

            // var _this; (초기화 없는 선언) — extra_data grow 가능
            const this_capture = if (!new_target.this_declaration.isNone()) new_target.this_declaration else legacy: {
                if (self.semantic_edit_enabled) return giveUp(self, "derived constructor this declaration was not reserved", .{});
                break :legacy try self.buildVarDecl("_this", .none, span);
            };
            try self.scratch.append(self.allocator, this_capture);

            // `arguments` captured by an arrow in a parameter default must
            // be initialized before that default runs. A derived constructor
            // never records `_this = this` here: this remains uninitialized
            // until super() and reads use __assertThisInitialized(_this).
            var param_capture_iter = self.ast.iterateExtraList(.{ .start = stmts_start, .len = stmts_len });
            while (param_capture_iter.next()) |stmt_idx| {
                if (self.parameter_capture_statements.contains(@backingInt(stmt_idx)))
                    try self.scratch.append(self.allocator, stmt_idx);
            }

            for (param_stmts) |stmt| {
                if (!use_exact_sites and containsSuperCallAssignment(self, stmt)) {
                    try self.scratch.append(self.allocator, try insertInstanceFieldsAfterSuper(self, stmt, stable_fields, span));
                } else {
                    try self.scratch.append(self.allocator, stmt);
                }
            }

            // realloc-safe 순회 — 위 line 2527 의 "인덱스만 저장, 사용 시 재접근" 정책 적용 (#2422).
            var stmts_iter = self.ast.iterateExtraList(.{ .start = stmts_start, .len = stmts_len });
            while (stmts_iter.next()) |stmt_idx| {
                if (self.parameter_capture_statements.contains(@backingInt(stmt_idx))) continue;
                if (!use_exact_sites and containsSuperCallAssignment(self, stmt_idx)) {
                    try self.scratch.append(self.allocator, try insertInstanceFieldsAfterSuper(self, stmt_idx, stable_fields, span));
                } else {
                    try self.scratch.append(self.allocator, stmt_idx);
                }
            }

            // return __assertThisInitialized(_this);
            try self.scratch.append(self.allocator, try self.ast.addNode(.{
                .tag = .return_statement,
                .span = span,
                .data = .{ .unary = .{ .operand = if (self.this_ready_after != null) try makeThisAliasRef(self) else try buildAssertThisInitialized(self, span), .flags = 0 } },
            }));

            const new_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            const assembled = try self.ast.addNode(.{
                .tag = .block_statement,
                .span = span,
                .data = .{ .list = new_list },
            });
            if (!use_exact_sites) return assembled;
            const fields = try self.allocator.alloc(NodeIndex, stable_fields.len);
            defer self.allocator.free(fields);
            for (stable_fields, fields) |field, *normalized| normalized.* = try replaceThisWithThisAlias(self, field, span);
            return self.insertLoweredSuperInitializers(assembled, fields);
        }

        fn appendInstanceFields(self: *Transformer, instance_fields: []const NodeIndex, span: Span) Transformer.Error!void {
            for (instance_fields) |field_stmt| {
                try self.scratch.append(self.allocator, try replaceThisWithThisAlias(self, field_stmt, span));
            }
        }

        /// instance fields는 `super()`가 실제 실행된 경로에서만 초기화되어야 한다.
        /// 따라서 `if (cond) super();` 같은 분기에서는 if 바깥이 아니라 super() statement
        /// 바로 뒤의 같은 control-flow 경로에 삽입한다.
        fn insertInstanceFieldsAfterSuper(self: *Transformer, stmt_idx: NodeIndex, instance_fields: []const NodeIndex, span: Span) Transformer.Error!NodeIndex {
            if (stmt_idx.isNone() or instance_fields.len == 0) return stmt_idx;
            const stmt = self.ast.getNode(stmt_idx);

            if (isSuperCallAssignmentStatement(self, stmt_idx)) {
                const scratch_top = self.scratch.items.len;
                defer self.scratch.shrinkRetainingCapacity(scratch_top);

                try self.scratch.append(self.allocator, stmt_idx);
                try appendInstanceFields(self, instance_fields, span);

                const new_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
                return self.ast.addNode(.{
                    .tag = .block_statement,
                    .span = stmt.span,
                    .data = .{ .list = new_list },
                });
            }

            switch (stmt.tag) {
                .block_statement => {
                    const list = stmt.data.list;
                    const scratch_top = self.scratch.items.len;
                    defer self.scratch.shrinkRetainingCapacity(scratch_top);

                    var iter = self.ast.iterateExtraList(list);
                    while (iter.next()) |child_idx| {
                        if (isSuperCallAssignmentStatement(self, child_idx)) {
                            try self.scratch.append(self.allocator, child_idx);
                            try appendInstanceFields(self, instance_fields, span);
                        } else if (containsSuperCallAssignment(self, child_idx)) {
                            try self.scratch.append(self.allocator, try insertInstanceFieldsAfterSuper(self, child_idx, instance_fields, span));
                        } else {
                            try self.scratch.append(self.allocator, child_idx);
                        }
                    }

                    const new_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
                    return self.ast.addNode(.{
                        .tag = .block_statement,
                        .span = stmt.span,
                        .data = .{ .list = new_list },
                    });
                },
                .if_statement => {
                    const consequent = if (containsSuperCallAssignment(self, stmt.data.ternary.b))
                        try insertInstanceFieldsAfterSuper(self, stmt.data.ternary.b, instance_fields, span)
                    else
                        stmt.data.ternary.b;
                    const alternate = if (containsSuperCallAssignment(self, stmt.data.ternary.c))
                        try insertInstanceFieldsAfterSuper(self, stmt.data.ternary.c, instance_fields, span)
                    else
                        stmt.data.ternary.c;

                    return self.ast.addNode(.{
                        .tag = .if_statement,
                        .span = stmt.span,
                        .data = .{ .ternary = .{
                            .a = stmt.data.ternary.a,
                            .b = consequent,
                            .c = alternate,
                        } },
                    });
                },
                // Keep the declaration in its original lexical scope. A new
                // block would hide `const result` from following statements
                // when the output is analyzed again for identifier minifying.
                // The fields also run before the rest of the initializer,
                // e.g. `const result = (super(), readInitializedFields())`.
                .variable_declaration => {
                    const e = stmt.data.extra;
                    const kind = self.ast.readExtra(e, 0);
                    const declarations = ast_mod.NodeList{
                        .start = self.ast.readExtra(e, 1),
                        .len = self.ast.readExtra(e, 2),
                    };
                    const scratch_top = self.scratch.items.len;
                    defer self.scratch.shrinkRetainingCapacity(scratch_top);
                    var iter = self.ast.iterateExtraList(declarations);
                    while (iter.next()) |declaration| {
                        var declarator = self.ast.getNode(declaration);
                        const de = declarator.data.extra;
                        const binding = self.ast.readExtra(de, 0);
                        const annotation = self.ast.readExtra(de, 1);
                        const init = self.ast.readExtraNode(de, 2);
                        const new_init = try injectInstanceFieldsAfterSuperExpr(self, init, instance_fields, span);
                        if (new_init == init) {
                            try self.scratch.append(self.allocator, declaration);
                        } else {
                            declarator.data.extra = try self.ast.addExtras(&.{ binding, annotation, @backingInt(new_init) });
                            try self.scratch.append(self.allocator, try self.ast.addNode(declarator));
                        }
                    }
                    const list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
                    return self.ast.addNode(.{
                        .tag = .variable_declaration,
                        .span = stmt.span,
                        .data = .{ .extra = try self.ast.addExtras(&.{ kind, list.start, list.len }) },
                    });
                },
                .return_statement => {
                    return self.ast.addNode(.{
                        .tag = .return_statement,
                        .span = stmt.span,
                        .data = .{ .unary = .{
                            .operand = try injectInstanceFieldsAfterSuperExpr(self, stmt.data.unary.operand, instance_fields, span),
                            .flags = 0,
                        } },
                    });
                },
                else => return stmt_idx,
            }
        }

        // NOTE: 모든 list iteration 은 인덱스 기반 (`while (i < len)`) — 재귀
        // injectInstanceFieldsAfterSuperExpr 호출이 addNode/addExtras 로 extra_data 를
        // grow 시킬 수 있어 캡처된 slice 가 realloc 후 invalid 해진다 (#2422).
        fn injectInstanceFieldsAfterSuperExpr(self: *Transformer, expr_idx: NodeIndex, instance_fields: []const NodeIndex, span: Span) Transformer.Error!NodeIndex {
            if (expr_idx.isNone() or instance_fields.len == 0) return expr_idx;
            // sub-tree 안에 super-call 이 없으면 AST 재구성 비용을 들일 필요가 없다.
            // `containsSuperCallAssignment` 는 read-only 라 비용이 작다.
            if (!containsSuperCallAssignment(self, expr_idx)) return expr_idx;
            const node = self.ast.getNode(expr_idx);

            if (self.generated_super_call_assignments.contains(@backingInt(expr_idx))) {
                const scratch_top = self.scratch.items.len;
                defer self.scratch.shrinkRetainingCapacity(scratch_top);

                try self.scratch.append(self.allocator, expr_idx);
                for (instance_fields) |field_stmt| {
                    const replaced = try replaceThisWithThisAlias(self, field_stmt, span);
                    const field_node = self.ast.getNode(replaced);
                    if (field_node.tag == .expression_statement) {
                        try self.scratch.append(self.allocator, field_node.data.unary.operand);
                    } else {
                        try self.scratch.append(self.allocator, replaced);
                    }
                }
                try self.scratch.append(self.allocator, try makeThisAliasRef(self));

                const list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
                const seq = try self.ast.addNode(.{
                    .tag = .sequence_expression,
                    .span = node.span,
                    .data = .{ .list = list },
                });
                // sequence paren 은 precedence 재유도가 처리 (#4042 PR8)
                return seq;
            }

            switch (node.tag) {
                // 이미 parenthesized_expression 인 입력의 inner 만 재귀 변환 후 반환.
                // paren 은 precedence 재유도가 처리 (#4042 PR8)
                .parenthesized_expression => return try injectInstanceFieldsAfterSuperExpr(self, node.data.unary.operand, instance_fields, span),
                .sequence_expression, .array_expression => {
                    const scratch_top = self.scratch.items.len;
                    defer self.scratch.shrinkRetainingCapacity(scratch_top);
                    var iter = self.ast.iterateExtraList(node.data.list);
                    while (iter.next()) |child| {
                        try self.scratch.append(self.allocator, try injectInstanceFieldsAfterSuperExpr(self, child, instance_fields, span));
                    }
                    const new_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
                    return self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = .{ .list = new_list } });
                },
                .call_expression, .new_expression => {
                    const e = node.data.extra;
                    const callee = self.ast.readExtra(e, 0);
                    const args_start = self.ast.readExtra(e, 1);
                    const args_len = self.ast.readExtra(e, 2);
                    const flags = self.ast.readExtra(e, 3);
                    const scratch_top = self.scratch.items.len;
                    defer self.scratch.shrinkRetainingCapacity(scratch_top);
                    var iter = self.ast.iterateExtraList(.{ .start = args_start, .len = args_len });
                    while (iter.next()) |arg| {
                        try self.scratch.append(self.allocator, try injectInstanceFieldsAfterSuperExpr(self, arg, instance_fields, span));
                    }
                    const args = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
                    const new_extra = try self.ast.addExtras(&.{ callee, args.start, args.len, flags });
                    return self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = .{ .extra = new_extra } });
                },
                .static_member_expression, .computed_member_expression => {
                    const e = node.data.extra;
                    const new_obj = try injectInstanceFieldsAfterSuperExpr(self, self.ast.readExtraNode(e, 0), instance_fields, span);
                    const new_prop = try injectInstanceFieldsAfterSuperExpr(self, self.ast.readExtraNode(e, 1), instance_fields, span);
                    const member_flags = self.ast.readExtra(e, 2);
                    const new_extra = try self.ast.addExtras(&.{
                        @backingInt(new_obj),
                        @backingInt(new_prop),
                        member_flags,
                    });
                    return self.ast.addNode(.{ .tag = node.tag, .span = node.span, .data = .{ .extra = new_extra } });
                },
                .object_expression => {
                    const scratch_top = self.scratch.items.len;
                    defer self.scratch.shrinkRetainingCapacity(scratch_top);
                    var iter = self.ast.iterateExtraList(node.data.list);
                    while (iter.next()) |prop_idx| {
                        // 부작용 없는 prop 은 그대로 통과 — 매번 복제하면 N props 중 1 개만 super 가 있어도
                        // 전체 list 가 새로 만들어지는 낭비가 발생.
                        if (!containsSuperCallAssignment(self, prop_idx)) {
                            try self.scratch.append(self.allocator, prop_idx);
                            continue;
                        }
                        try self.scratch.append(self.allocator, try injectInstanceFieldsAfterSuperExpr(self, prop_idx, instance_fields, span));
                    }
                    const new_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
                    return self.ast.addNode(.{ .tag = .object_expression, .span = node.span, .data = .{ .list = new_list } });
                },
                .object_property => return self.ast.addNode(.{
                    .tag = .object_property,
                    .span = node.span,
                    .data = .{ .binary = .{
                        .left = try injectInstanceFieldsAfterSuperExpr(self, node.data.binary.left, instance_fields, span),
                        .right = try injectInstanceFieldsAfterSuperExpr(self, node.data.binary.right, instance_fields, span),
                        .flags = node.data.binary.flags,
                    } },
                }),
                .logical_expression => return self.ast.addNode(.{
                    .tag = .logical_expression,
                    .span = node.span,
                    .data = .{ .binary = .{
                        .left = try injectInstanceFieldsAfterSuperExpr(self, node.data.binary.left, instance_fields, span),
                        .right = try injectInstanceFieldsAfterSuperExpr(self, node.data.binary.right, instance_fields, span),
                        .flags = node.data.binary.flags,
                    } },
                }),
                .assignment_expression => return self.ast.addNode(.{
                    .tag = .assignment_expression,
                    .span = node.span,
                    .data = .{ .binary = .{
                        .left = try injectInstanceFieldsAfterSuperExpr(self, node.data.binary.left, instance_fields, span),
                        .right = try injectInstanceFieldsAfterSuperExpr(self, node.data.binary.right, instance_fields, span),
                        .flags = node.data.binary.flags,
                    } },
                }),
                .spread_element, .computed_property_key => return self.ast.addNode(.{
                    .tag = node.tag,
                    .span = node.span,
                    .data = .{ .unary = .{
                        .operand = try injectInstanceFieldsAfterSuperExpr(self, node.data.unary.operand, instance_fields, span),
                        .flags = node.data.unary.flags,
                    } },
                }),
                .conditional_expression => return self.ast.addNode(.{
                    .tag = .conditional_expression,
                    .span = node.span,
                    .data = .{ .ternary = .{
                        .a = node.data.ternary.a,
                        .b = try injectInstanceFieldsAfterSuperExpr(self, node.data.ternary.b, instance_fields, span),
                        .c = try injectInstanceFieldsAfterSuperExpr(self, node.data.ternary.c, instance_fields, span),
                    } },
                }),
                else => return expr_idx,
            }
        }

        fn isSuperCallAssignmentStatement(self: *Transformer, node_idx: NodeIndex) bool {
            if (node_idx.isNone()) return false;
            const node = self.ast.getNode(node_idx);
            if (node.tag != .expression_statement) return false;
            return containsSuperCallAssignment(self, node.data.unary.operand);
        }

        /// A statement contains a lowered source `super()` only when its tree
        /// includes the exact assignment node recorded by `lowerSuperCall`.
        fn containsSuperCallAssignment(self: *Transformer, node_idx: NodeIndex) bool {
            if (node_idx.isNone()) return false;
            if (self.generated_super_call_assignments.contains(@backingInt(node_idx))) return true;
            const node = self.ast.getNode(node_idx);

            switch (node.tag) {
                .expression_statement => {
                    const expr_idx = node.data.unary.operand;
                    if (expr_idx.isNone()) return false;
                    return containsSuperCallAssignment(self, expr_idx);
                },
                .return_statement => {
                    return containsSuperCallAssignment(self, node.data.unary.operand);
                },
                .parenthesized_expression => {
                    return containsSuperCallAssignment(self, node.data.unary.operand);
                },
                .sequence_expression, .array_expression => {
                    const list = node.data.list;
                    for (self.ast.extra_data.items[list.start .. list.start + list.len]) |raw_idx| {
                        if (containsSuperCallAssignment(self, @fromBackingInt(@intCast(raw_idx)))) return true;
                    }
                    return false;
                },
                .variable_declaration => {
                    const start = self.ast.extra_data.items[node.data.extra + 1];
                    const len = self.ast.extra_data.items[node.data.extra + 2];
                    for (self.ast.extra_data.items[start .. start + len]) |raw_idx| {
                        if (containsSuperCallAssignment(self, @fromBackingInt(@intCast(raw_idx)))) return true;
                    }
                    return false;
                },
                .variable_declarator => {
                    const init: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[node.data.extra + 2]));
                    return containsSuperCallAssignment(self, init);
                },
                .call_expression, .new_expression => {
                    const e = node.data.extra;
                    const callee: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
                    if (containsSuperCallAssignment(self, callee)) return true;
                    const args_start = self.ast.extra_data.items[e + 1];
                    const args_len = self.ast.extra_data.items[e + 2];
                    for (self.ast.extra_data.items[args_start .. args_start + args_len]) |raw_idx| {
                        if (containsSuperCallAssignment(self, @fromBackingInt(@intCast(raw_idx)))) return true;
                    }
                    return false;
                },
                .static_member_expression, .computed_member_expression => {
                    const e = node.data.extra;
                    return containsSuperCallAssignment(self, @fromBackingInt(@intCast(self.ast.extra_data.items[e]))) or
                        containsSuperCallAssignment(self, @fromBackingInt(@intCast(self.ast.extra_data.items[e + 1])));
                },
                .object_expression => {
                    const list = node.data.list;
                    for (self.ast.extra_data.items[list.start .. list.start + list.len]) |raw_idx| {
                        if (containsSuperCallAssignment(self, @fromBackingInt(@intCast(raw_idx)))) return true;
                    }
                    return false;
                },
                // object_property: key(left) 와 value(right) 둘 다 super-call 을 품을 수 있다
                // (`{ [super(1)]: 'x' }` 처럼 computed key 안에 들어간 경우 포함).
                .object_property => {
                    return containsSuperCallAssignment(self, node.data.binary.left) or
                        containsSuperCallAssignment(self, node.data.binary.right);
                },
                .logical_expression => {
                    return containsSuperCallAssignment(self, node.data.binary.left) or
                        containsSuperCallAssignment(self, node.data.binary.right);
                },
                .spread_element, .computed_property_key => {
                    return containsSuperCallAssignment(self, node.data.unary.operand);
                },
                .assignment_expression => {
                    return containsSuperCallAssignment(self, node.data.binary.left) or
                        containsSuperCallAssignment(self, node.data.binary.right);
                },
                .if_statement, .conditional_expression => {
                    if (containsSuperCallAssignment(self, node.data.ternary.b)) return true;
                    if (containsSuperCallAssignment(self, node.data.ternary.c)) return true;
                    return false;
                },
                .block_statement => {
                    const list = node.data.list;
                    for (self.ast.extra_data.items[list.start .. list.start + list.len]) |raw_idx| {
                        if (containsSuperCallAssignment(self, @fromBackingInt(@intCast(raw_idx)))) return true;
                    }
                    return false;
                },
                else => return false,
            }
        }

        /// extends가 있고 constructor가 없을 때 기본 constructor 생성:
        /// instance_fields가 없으면: function Child() { var _newTarget = this.constructor; return __callSuper(_super, arguments, _newTarget); }
        /// instance_fields가 있으면: function Child() { var _newTarget = this.constructor; var _this = __callSuper(_super, arguments, _newTarget); <fields on _this>; return _this; }
        pub fn buildDefaultSuperConstructor(
            self: *Transformer,
            name: NodeIndex,
            super_class_span: Span,
            function_scope: ScopeId,
            instance_fields: []const NodeIndex,
            span: Span,
        ) Transformer.Error!NodeIndex {
            // The constructor scope is already reserved by the class lowering
            // caller. Give the generated NewTarget binding its exact identity
            // here, then carry that handle to its only use below.
            const output_name = try es_helpers.resolveScopedSyntheticOutputNameWithGraph(self, "_newTarget", function_scope);
            const new_target_name = output_name.name;
            const new_target_binding = try es_helpers.makeExactSyntheticBinding(self, new_target_name);
            const new_target_name_span = self.ast.getNode(new_target_binding).data.string_ref;
            const new_target_symbol = try self.declareSyntheticInScope(
                new_target_binding,
                span,
                .variable_var,
                function_scope,
            );
            if (output_name.late) {
                const symbol_id = new_target_symbol orelse return giveUp(self, "late default class _newTarget binding has no SymbolId", .{});
                es_helpers.markScopedLateSyntheticSymbol(
                    self,
                    symbol_id,
                    function_scope,
                    .new_target_capture_binding,
                    "_newTarget",
                );
            }
            const call_super_ref = try es_helpers.makeRuntimeHelperRef(self, "__callSuper");
            const parent_ref = try self.makeCurrentClassSuperRef(super_class_span, self.current_super_class_old_idx, function_scope);
            const args_ref = try self.makeNativeArgumentsRef(function_scope, function_scope, span);
            if (self.semantic_edit_enabled) {
                const id = self.getSymbolIdAt(args_ref) orelse return giveUp(self, "default constructor arguments have no engine SID", .{});
                try @import("../native_constructor_guard.zig").recordReference(self, args_ref, @fromBackingInt(id), .{ .read = true });
                try @import("../native_constructor_timing.zig").registerPlacementOwner(self, function_scope);
            }
            const new_target_ref = try es_helpers.makeExactSyntheticRefFromSpan(self, new_target_name_span);
            try self.addSyntheticRefInScope(new_target_ref, new_target_symbol, function_scope, .{ .read = true });
            const call_super = try es_helpers.makeCallExpr(self, call_super_ref, &.{ parent_ref, args_ref, new_target_ref }, span);

            self.runtime_helpers.call_super = true;

            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);

            // var _newTarget = this.constructor;
            // multi-level chain 에서도 항상 top NewTarget 으로 평가 → prototype propagation 정확.
            const new_target_init = try es_helpers.makeThisDotConstructor(self, span);
            const new_target_decl = try es_helpers.makeVarDeclaration(
                self,
                &.{try es_helpers.makeDeclarator(self, new_target_binding, new_target_init, span)},
                .@"var",
                span,
            );
            try self.scratch.append(self.allocator, new_target_decl);

            if (instance_fields.len > 0) {
                // var _this = __callSuper(_super, arguments, _newTarget);
                const this_capture = try self.buildVarDecl("_this", call_super, span);
                try self.bindLexicalCapture(this_capture, .this_value);
                try self.scratch.append(self.allocator, this_capture);

                // instance fields: this → _this 치환된 버전 사용
                // instance_fields는 이미 this.x = ... 형태로 생성되었으므로
                // this_expression을 _this로 교체해야 한다.
                // 현재는 transformer가 this_expression을 직접 생성하므로
                // _this 식별자로 새로 생성한다.
                for (instance_fields) |field_stmt| {
                    try self.scratch.append(self.allocator, try replaceThisWithThisAlias(self, field_stmt, span));
                }

                // return _this;
                const this_ref = try makeThisAliasRef(self);
                try self.scratch.append(self.allocator, try self.ast.addNode(.{
                    .tag = .return_statement,
                    .span = span,
                    .data = .{ .unary = .{ .operand = this_ref, .flags = 0 } },
                }));
            } else {
                // return __callSuper(_super, arguments, _newTarget);
                try self.scratch.append(self.allocator, try self.ast.addNode(.{
                    .tag = .return_statement,
                    .span = span,
                    .data = .{ .unary = .{ .operand = call_super, .flags = 0 } },
                }));
            }

            const body_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            const body = try self.ast.addNode(.{
                .tag = .block_statement,
                .span = span,
                .data = .{ .list = body_list },
            });

            const empty_params = try self.ast.addNodeList(&.{});
            const empty_params_node = try self.ast.addFormalParameters(empty_params, span);
            const none = @backingInt(NodeIndex.none);
            const func_extra = try self.ast.addExtras(&.{
                @backingInt(name),
                @backingInt(empty_params_node),
                @backingInt(body),
                0,
                none,
            });
            return self.ast.addNode(.{
                .tag = .function_declaration,
                .span = span,
                .data = .{ .extra = func_extra },
            });
        }

        /// statement 안의 this_expression을 _this identifier로 교체한 복사본 생성.
        /// instance field init에서 사용: this.x = v → _this.x = v
        fn replaceThisWithThisAlias(self: *Transformer, stmt_idx: NodeIndex, span: Span) Transformer.Error!NodeIndex {
            _ = span;
            const stmt = self.ast.getNode(stmt_idx);
            if (stmt.tag != .expression_statement) return stmt_idx;

            const expr_idx = stmt.data.unary.operand;
            if (expr_idx.isNone()) return stmt_idx;
            const expr = self.ast.getNode(expr_idx);

            // assignment: this.x = v → _this.x = v (값에 this가 있으면 _this로 교체)
            if (expr.tag == .assignment_expression) {
                const left = expr.data.binary.left;
                const right = expr.data.binary.right;
                const new_left = try replaceThisInExpr(self, left);
                const new_right = try replaceThisInExpr(self, right);
                if (@backingInt(new_left) == @backingInt(left) and @backingInt(new_right) == @backingInt(right)) return stmt_idx;
                const new_assign = try self.ast.addNode(.{
                    .tag = .assignment_expression,
                    .span = expr.span,
                    .data = .{ .binary = .{ .left = new_left, .right = new_right, .flags = expr.data.binary.flags } },
                });
                return self.ast.addNode(.{
                    .tag = .expression_statement,
                    .span = stmt.span,
                    .data = .{ .unary = .{ .operand = new_assign, .flags = 0 } },
                });
            }

            // call: __classPrivateMethodInit(this, ...) → __classPrivateMethodInit(_this, ...)
            if (expr.tag == .call_expression) {
                const new_call = try replaceThisInExpr(self, expr_idx);
                if (@backingInt(new_call) == @backingInt(expr_idx)) return stmt_idx;
                return self.ast.addNode(.{
                    .tag = .expression_statement,
                    .span = stmt.span,
                    .data = .{ .unary = .{ .operand = new_call, .flags = 0 } },
                });
            }

            return stmt_idx;
        }

        /// Each super path needs its own lexical-capture uses. Initializers
        /// have already been visited, so `this` inside their values can be an
        /// `_this` capture rather than a this_expression. Copy those exact
        /// references and their containing expressions without entering a
        /// nested function/class, which owns a separate lexical boundary.
        fn replaceThisInExpr(self: *Transformer, idx: NodeIndex) Transformer.Error!NodeIndex {
            if (idx.isNone()) return idx;
            const node = self.ast.getNode(idx);

            if (node.tag == .this_expression) {
                return makeThisAliasRef(self);
            }

            if (node.tag == .identifier_reference or node.tag == .assignment_target_identifier) {
                const raw = @backingInt(idx);
                const origin = self.reference_origin_map.get(raw) orelse raw;
                if (self.capture_ref_by_origin.contains(origin)) return es_helpers.cloneNode(self, idx);
            }

            var copy = node;
            switch (node.tag.dataKind()) {
                .unary => {
                    copy.data.unary.operand = try replaceThisInExpr(self, node.data.unary.operand);
                    if (copy.data.unary.operand != node.data.unary.operand) return self.ast.addNode(copy);
                },
                .binary => {
                    copy.data.binary.left = try replaceThisInExpr(self, node.data.binary.left);
                    copy.data.binary.right = try replaceThisInExpr(self, node.data.binary.right);
                    if (copy.data.binary.left != node.data.binary.left or copy.data.binary.right != node.data.binary.right)
                        return self.ast.addNode(copy);
                },
                .ternary => {
                    copy.data.ternary.a = try replaceThisInExpr(self, node.data.ternary.a);
                    copy.data.ternary.b = try replaceThisInExpr(self, node.data.ternary.b);
                    copy.data.ternary.c = try replaceThisInExpr(self, node.data.ternary.c);
                    if (copy.data.ternary.a != node.data.ternary.a or copy.data.ternary.b != node.data.ternary.b or copy.data.ternary.c != node.data.ternary.c)
                        return self.ast.addNode(copy);
                },
                .list => {
                    const scratch_top = self.scratch.items.len;
                    defer self.scratch.shrinkRetainingCapacity(scratch_top);
                    var changed = false;
                    var iter = self.ast.iterateExtraList(node.data.list);
                    while (iter.next()) |child| {
                        const new_child = try replaceThisInExpr(self, child);
                        changed = changed or new_child != child;
                        try self.scratch.append(self.allocator, new_child);
                    }
                    if (changed) {
                        copy.data.list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
                        return self.ast.addNode(copy);
                    }
                },
                .leaf, .extra => {},
            }

            // member expression: extra = [object, property, flags]
            if (node.tag == .static_member_expression or node.tag == .computed_member_expression) {
                const e = node.data.extra;
                const obj_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
                const new_obj = try replaceThisInExpr(self, obj_idx);
                const prop: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + 1]));
                const new_prop = if (node.tag == .computed_member_expression) try replaceThisInExpr(self, prop) else prop;
                if (new_obj == obj_idx and new_prop == prop) return idx;
                const flags = self.ast.extra_data.items[e + 2];
                const new_extra = try self.ast.addExtras(&.{
                    @backingInt(new_obj), @backingInt(new_prop), flags,
                });
                return self.ast.addNode(.{
                    .tag = node.tag,
                    .span = node.span,
                    .data = .{ .extra = new_extra },
                });
            }

            // call_expression: extra = [callee, args_start, args_len, flags]
            // __classPrivateMethodInit(this, _bark) → __classPrivateMethodInit(_this, _bark)
            if (node.tag == .call_expression or node.tag == .new_expression) {
                const e = node.data.extra;
                const callee: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
                const args_start = self.ast.extra_data.items[e + 1];
                const args_len = self.ast.extra_data.items[e + 2];
                const flags = self.ast.extra_data.items[e + 3];

                // callee와 인자 중 this_expression을 _this로 교체
                const new_callee = try replaceThisInExpr(self, callee);
                const scratch_top = self.scratch.items.len;
                defer self.scratch.shrinkRetainingCapacity(scratch_top);
                var changed = @backingInt(new_callee) != @backingInt(callee);
                for (0..args_len) |i| {
                    const raw_arg = self.ast.extra_data.items[args_start + i];
                    const arg_idx: NodeIndex = @fromBackingInt(@intCast(raw_arg));
                    const new_arg = try replaceThisInExpr(self, arg_idx);
                    if (@backingInt(new_arg) != @backingInt(arg_idx)) changed = true;
                    try self.scratch.append(self.allocator, new_arg);
                }
                if (!changed) return idx;
                const new_args = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
                const new_extra = try self.ast.addExtras(&.{
                    @backingInt(new_callee), new_args.start, new_args.len, flags,
                });
                return self.ast.addNode(.{
                    .tag = node.tag,
                    .span = node.span,
                    .data = .{ .extra = new_extra },
                });
            }

            if (node.tag == .unary_expression or node.tag == .update_expression) {
                const operand = self.ast.readExtraNode(node.data.extra, 0);
                const replacement = try replaceThisInExpr(self, operand);
                if (replacement == operand) return idx;
                const flags = self.ast.readExtra(node.data.extra, 1);
                copy.data.extra = try self.ast.addExtras(&.{ @backingInt(replacement), flags });
                return self.ast.addNode(copy);
            }

            if (node.tag == .tagged_template_expression) {
                const tag = self.ast.readExtraNode(node.data.extra, 0);
                const template = self.ast.readExtraNode(node.data.extra, 1);
                const new_tag = try replaceThisInExpr(self, tag);
                const new_template = try replaceThisInExpr(self, template);
                if (new_tag == tag and new_template == template) return idx;
                const flags = self.ast.readExtra(node.data.extra, 2);
                copy.data.extra = try self.ast.addExtras(&.{ @backingInt(new_tag), @backingInt(new_template), flags });
                return self.ast.addNode(copy);
            }

            return idx;
        }
    };
}
