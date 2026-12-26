//! ES2025 다운레벨링: using / await using (Explicit Resource Management)
//!
//! --target < es2025 일 때 활성화.
//!
//! 변환 대상:
//! - `using x = expr;` → try-finally + __using/__callDispose
//! - `await using x = expr;` → async try-finally
//!
//! 변환 패턴 (esbuild 호환):
//!
//! 입력:
//! ```javascript
//! {
//!   stmt_before;
//!   using res = getResource();
//!   doSomething(res);
//! }
//! ```
//!
//! 출력:
//! ```javascript
//! {
//!   var _stack = [], _error = void 0, _hasError = false;
//!   try {
//!     stmt_before;
//!     const res = __using(_stack, getResource());
//!     doSomething(res);
//!   } catch (_) {
//!     _error = _;
//!     _hasError = true;
//!   } finally {
//!     __callDispose(_stack, _error, _hasError);
//!   }
//! }
//! ```
//!
//! await using:
//! - __using(_stack, expr, true) — 3번째 인수 true
//! - finally 블록에서 await __callDispose(...)
//!
//! 스펙:
//! - https://tc39.es/proposal-explicit-resource-management/
//!
//! 참고:
//! - esbuild: pkg/api/api_impl.go (using lowering)
//! - oxc: crates/oxc_transformer/src/es2025/

const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const ast_mod = @import("../parser/ast.zig");
const Node = ast_mod.Node;
const Tag = Node.Tag;
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const token_mod = @import("../lexer/token.zig");
const Span = token_mod.Span;
const es_helpers = @import("es_helpers.zig");
const VariableDeclarationKind = ast_mod.VariableDeclarationKind;
const module_parser = @import("../parser/module.zig");
const SymbolId = @import("../semantic/symbol.zig").SymbolId;
const SymbolKind = @import("../semantic/symbol.zig").SymbolKind;
const ReferenceFlags = @import("../semantic/symbol.zig").ReferenceFlags;
const ScopeId = @import("../semantic/scope.zig").ScopeId;

pub const UsingRewriteResult = struct {
    statements: NodeList,
    /// Exact constructor-owned region that a state collector must consume.
    disposal_try: NodeIndex = .none,
};

pub fn ES2025Using(comptime Transformer: type) type {
    return struct {
        const Self = @This();

        /// 문장 리스트에서 using/await using 선언이 있는지 스캔한다.
        /// 하나라도 있으면 true 반환 → lowerUsingInStatements 호출 필요.
        pub fn hasUsingDeclaration(self: *Transformer, start: u32, len: u32) bool {
            var i: u32 = 0;
            while (i < len) : (i += 1) {
                const raw_idx = self.ast.extra_data.items[start + i];
                const node = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
                if (node.tag == .variable_declaration) {
                    const e = node.data.extra;
                    if (self.ast.hasExtra(e, 3)) {
                        if (self.ast.variableDeclarationKind(node).isUsing()) return true;
                    }
                }
            }
            return false;
        }

        /// Native synchronous using keeps its source lexical binding and TDZ.
        /// Each resource owns one idempotent guard: normal module completion
        /// drains it in a final native block; abrupt completion uses the outer
        /// native registration. Async registrations cannot use this protocol:
        /// their later no-op disposal would still introduce an observable await.
        pub fn rewriteNativeModuleUsing(self: *Transformer, list: NodeList) Transformer.Error!?NodeList {
            var found = false;
            for (0..list.len) |i| {
                const stmt = self.ast.getNode(self.readNodeIdx(list.start, @intCast(i)));
                if (stmt.tag != .variable_declaration) continue;
                const kind = self.ast.variableDeclarationKind(stmt);
                if (kind == .await_using) return null;
                if (kind == .using) found = true;
            }
            if (!found) return null;
            var out: std.ArrayList(NodeIndex) = .empty;
            defer out.deinit(self.allocator);
            var end_decls: std.ArrayList(NodeIndex) = .empty;
            defer end_decls.deinit(self.allocator);
            const zero = Span{ .start = 0, .end = 0 };
            const end_block = try self.ast.addNode(.{ .tag = .block_statement, .span = zero, .data = .{ .list = try self.ast.addNodeList(&.{}) } });
            const end_scope = if (self.semantic_edit_enabled) try self.addGeneratedScope(self.current_scope, end_block, .block) else self.current_scope;
            self.runtime_helpers.using_ctx = true;
            for (0..list.len) |i| {
                const stmt_idx = self.readNodeIdx(list.start, @intCast(i));
                const stmt = self.ast.getNode(stmt_idx);
                if (stmt.tag != .variable_declaration or self.ast.variableDeclarationKind(stmt) != .using) {
                    try out.append(self.allocator, stmt_idx);
                    continue;
                }
                const decl_start = self.readU32(stmt.data.extra, 1);
                const decl_len = self.readU32(stmt.data.extra, 2);
                for (0..decl_len) |j| {
                    const decl = self.ast.getNode(self.readNodeIdx(decl_start, @intCast(j)));
                    const source_binding = self.readNodeIdx(decl.data.extra, 0);
                    var init = self.readNodeIdx(decl.data.extra, 2);
                    if (self.ast.isAnonymousFunctionDefinition(init)) {
                        // Keep the source binding's NamedEvaluation even though
                        // acquisition now passes through a helper call. A data
                        // property performs this without an extra binding/SID.
                        const source_name = self.ast.getNode(source_binding).data.string_ref;
                        const literal = try es_helpers.buildQuotedKeyLiteral(self, source_name);
                        const key = try self.ast.addNode(.{ .tag = .computed_property_key, .span = decl.span, .data = .{ .unary = .{ .operand = literal, .flags = 0 } } });
                        const property = try self.ast.addNode(.{ .tag = .object_property, .span = decl.span, .data = .{ .binary = .{ .left = key, .right = init, .flags = 0 } } });
                        const object = try self.ast.addNode(.{ .tag = .object_expression, .span = decl.span, .data = .{ .list = try self.ast.addNodeList(&.{property}) } });
                        init = try es_helpers.makeComputedMember(self, object, try es_helpers.buildQuotedKeyLiteral(self, source_name), decl.span);
                    }
                    const guard_name = try uniqueSynthName(self, "_moduleUsing", &self.using_head_counter);
                    const guard_span = try self.ast.addString(guard_name);
                    const guard = try es_helpers.makeExactSyntheticBindingFromSpan(self, guard_span);
                    const guard_id = if (self.semantic_edit_enabled) try self.declareSyntheticInScope(guard, zero, .variable_const, self.current_scope) else null;
                    const stack = try self.ast.addNode(.{ .tag = .array_expression, .span = zero, .data = .{ .list = try self.ast.addNodeList(&.{}) } });
                    const acquire = try es_helpers.makeCallExpr(self, try es_helpers.makeRuntimeHelperRef(self, "__using"), &.{ stack, init, try es_helpers.makeBoolLiteral(self, false), try es_helpers.makeBoolLiteral(self, true) }, stmt.span);
                    const acquisition_guard = try es_helpers.makeVarDeclaration(self, &.{try es_helpers.makeDeclarator(self, guard, acquire, zero)}, .using, zero);
                    try self.ast.preserve_lexical_declaration_indices.append(self.allocator, @backingInt(acquisition_guard));
                    try self.native_module_using_declaration_extras.put(self.allocator, self.ast.getNode(acquisition_guard).data.extra, .using);
                    try out.append(self.allocator, acquisition_guard);
                    const guard_read = try es_helpers.makeExactSyntheticRefFromSpan(self, guard_span);
                    try registerUsingRef(self, guard_read, guard_id, self.current_scope, .{ .read = true });
                    const value = try es_helpers.makeStaticMember(self, guard_read, try es_helpers.makePropertyName(self, "value"), zero);
                    const source_decl = try es_helpers.makeVarDeclaration(self, &.{try es_helpers.makeDeclarator(self, source_binding, value, decl.span)}, .@"const", stmt.span);
                    // Native module lexical bindings must not be demoted by the
                    // cycle output policy merely because their resource moved.
                    try self.ast.preserve_lexical_declaration_indices.append(self.allocator, @backingInt(source_decl));
                    try self.native_module_using_declaration_extras.put(self.allocator, self.ast.getNode(source_decl).data.extra, .@"const");
                    try out.append(self.allocator, source_decl);
                    const end_name = try uniqueSynthName(self, "_moduleUsingEnd", &self.using_head_counter);
                    const end_binding = try es_helpers.makeExactSyntheticBinding(self, end_name);
                    if (self.semantic_edit_enabled) _ = try self.declareSyntheticInScope(end_binding, zero, .variable_const, end_scope);
                    const end_ref = try es_helpers.makeExactSyntheticRefFromSpan(self, guard_span);
                    try registerUsingRef(self, end_ref, guard_id, end_scope, .{ .read = true });
                    const end_guard = try es_helpers.makeVarDeclaration(self, &.{try es_helpers.makeDeclarator(self, end_binding, end_ref, zero)}, .using, zero);
                    try self.ast.preserve_lexical_declaration_indices.append(self.allocator, @backingInt(end_guard));
                    try self.native_module_using_declaration_extras.put(self.allocator, self.ast.getNode(end_guard).data.extra, .using);
                    try end_decls.append(self.allocator, end_guard);
                }
            }
            self.ast.nodes.items[@backingInt(end_block)].data.list = try self.ast.addNodeList(end_decls.items);
            try out.append(self.allocator, end_block);
            return try self.ast.addNodeList(out.items);
        }

        /// 낮추는 문장 목록의 종류. 모듈 최상위는 `import`/`export` 가 try 안에 들어갈 수
        /// 없어 따로 다룬다.
        pub const ListKind = enum { program, body };

        const Names = struct {
            stack: Span,
            err: Span,
            has_err: Span,
            catch_param: Span,
            late_output_names: bool,
        };

        /// 안전한 standalone scope에서는 staging spelling만 정하고 최종 이름은 exact
        /// SymbolId 집합을 만든 뒤 선택한다. semantic-less/dynamic scope에서는 기존처럼
        /// 소스와 충돌하지 않는 spelling을 먼저 고른다 (#4730, #4819).
        fn allocNames(self: *Transformer) Transformer.Error!Names {
            const bases = [_][]const u8{ "_stack", "_error", "_hasError", "_" };
            if (es_helpers.canUseLateStandaloneOutputName(self, self.current_scope)) {
                // Multiple using regions in one function hoist their temps to
                // the same var scope. Keep their staging spellings distinct so
                // semantic registration can bind each producer to its own
                // SymbolId; the standalone pass still chooses final names by
                // those exact IDs.
                self.using_counter += 1;
                const n = self.using_counter;
                var bufs: [4][32]u8 = undefined;
                var names: [4][]const u8 = undefined;
                for (bases, 0..) |base, i| {
                    names[i] = if (n == 1)
                        base
                    else
                        std.fmt.bufPrint(&bufs[i], "{s}{d}", .{ base, n }) catch unreachable;
                }
                return .{
                    .stack = try self.ast.addString(try es_helpers.deferGeneratedOutputName(self, names[0])),
                    .err = try self.ast.addString(try es_helpers.deferGeneratedOutputName(self, names[1])),
                    .has_err = try self.ast.addString(try es_helpers.deferGeneratedOutputName(self, names[2])),
                    .catch_param = try self.ast.addString(try es_helpers.deferGeneratedOutputName(self, names[3])),
                    .late_output_names = true,
                };
            }

            // dynamic scope에서는 eval/with가 spelling을 관찰할 수 있으므로 기존 고유 이름을 유지한다.
            while (true) {
                self.using_counter += 1;
                const n = self.using_counter;
                var bufs: [4][32]u8 = undefined;
                var names: [4][]const u8 = undefined;
                var collide = false;
                for (bases, 0..) |b, k| {
                    names[k] = if (n == 1) b else std.fmt.bufPrint(&bufs[k], "{s}{d}", .{ b, n }) catch unreachable;
                    if (try es_helpers.nameAppearsInSource(self, names[k])) collide = true;
                    if (try nameVisibleToEval(self, names[k])) collide = true;
                }
                if (collide) continue;
                return .{
                    .stack = try self.ast.addString(names[0]),
                    .err = try self.ast.addString(names[1]),
                    .has_err = try self.ast.addString(names[2]),
                    .catch_param = try self.ast.addString(names[3]),
                    .late_output_names = false,
                };
            }
        }

        fn nameVisibleToEval(self: *Transformer, name: []const u8) Transformer.Error!bool {
            return if (self.current_scope.isNone())
                try es_helpers.nameAppearsInAnyDynamicEvalString(self, name)
            else
                try es_helpers.nameAppearsInDynamicEvalString(self, self.current_scope, name);
        }

        fn push(self: *Transformer, list: *std.ArrayList(NodeIndex), stmt: NodeIndex) Transformer.Error!void {
            try list.append(self.allocator, stmt);
        }

        /// using 낮추기: 재구성한 목록을 방문한다.
        pub fn lowerUsingInStatements(self: *Transformer, start: u32, len: u32, kind: ListKind) Transformer.Error!NodeList {
            const rewritten = try rewriteUsingStatements(self, start, len, kind);
            return self.visitExtraList(rewritten);
        }

        /// The same for a block. Its lexical bindings now live in the disposal
        /// `try`, so their TDZ reset is emitted there as well.
        pub fn lowerUsingInBlock(self: *Transformer, source: NodeIndex, start: u32, len: u32) Transformer.Error!NodeList {
            const rewritten = try rewriteUsingStatementsWithOwner(self, start, len, .body);
            const try_block = self.ast.getNode(rewritten.disposal_try).data.ternary.a;
            try @import("lexical_tdz.zig").moveBody(self, source, try_block);
            return self.visitExtraList(rewritten.statements);
        }

        /// `"use strict"` 같은 지시문은 목록 맨 앞에 남아야 한다 — try 안으로 들어가면
        /// 평범한 문자열 식이 되어 strict 모드가 풀린다.
        fn isDirective(node: Node) bool {
            return node.tag == .directive;
        }

        /// 문장 리스트를 try/catch/finally 로 감싼다 (esbuild 호환 형태).
        ///
        /// ```js
        /// var _stack = [], _error = void 0, _hasError = false;
        /// try { <문장들, using 은 __using(_stack, …)> }
        /// catch (_) { _error = _; _hasError = true; }
        /// finally { [await] __callDispose(_stack, _error, _hasError); }
        /// ```
        ///
        /// - **목록 전체**(지시문 제외)를 감싼다. 첫 `using` 부터만 감싸면 그 뒤의 함수 선언이
        ///   try 블록 안으로 들어가 앞쪽 문장에서 호출할 수 없게 된다 (#4730).
        /// - `_error`/`_hasError` 는 진입마다 초기화한다. 앞 블록(또는 이전 반복)의 에러가
        ///   남아 있으면 에러 없이 끝난 블록의 finally 가 옛 에러를 다시 던진다.
        /// - 함수 선언은 try 밖 앞쪽으로 끌어올린다 — 모듈 최상위는 `export function` 때문에,
        ///   es5 는 블록 안 함수 선언이 표준이 아니어서. (es5 는 let/const 가 var 가 되므로
        ///   끌어올린 함수도 try 안 선언을 본다.)
        /// - 모듈 최상위: import·re-export 는 try 밖에 두고, try 안의 let/const/class 는 var 로
        ///   바꿔 모듈 스코프에 남긴다. `export` 는 떼어 끝에 `export { … }` 로 모은다.
        ///
        /// 이 함수는 **방문하지 않고** 구조만 바꾼다 — 일반 목록은 결과를 그대로 방문하고,
        /// generator 상태 기계는 결과의 try 를 기존 try 수집으로 접는다.
        pub fn rewriteUsingStatements(self: *Transformer, start: u32, len: u32, kind: ListKind) Transformer.Error!NodeList {
            return (try rewriteUsingStatementsWithOwner(self, start, len, kind)).statements;
        }

        pub fn rewriteUsingStatementsWithOwner(self: *Transformer, start: u32, len: u32, kind: ListKind) Transformer.Error!UsingRewriteResult {
            var has_await_using = false;
            {
                var i: u32 = 0;
                while (i < len) : (i += 1) {
                    const node = self.ast.getNode(@fromBackingInt(@intCast(self.ast.extra_data.items[start + i])));
                    if (node.tag == .variable_declaration and self.ast.hasExtra(node.data.extra, 3) and
                        self.ast.variableDeclarationKind(node) == .await_using) has_await_using = true;
                }
            }

            var head: std.ArrayList(NodeIndex) = .empty; // 지시문 + try 밖으로 끌어올린 문장
            defer head.deinit(self.allocator);
            var body: std.ArrayList(NodeIndex) = .empty; // try 블록
            defer body.deinit(self.allocator);
            var tail: std.ArrayList(NodeIndex) = .empty; // try 뒤 (`export { … }`)
            defer tail.deinit(self.allocator);
            var export_specs: std.ArrayList(NodeIndex) = .empty;
            defer export_specs.deinit(self.allocator);

            self.runtime_helpers.using_ctx = true;
            const names = try allocNames(self);
            const zero_span = Span{ .start = 0, .end = 0 };
            const stack_binding = try makeUsingBinding(self, names.stack, names.late_output_names);
            const err_binding = try makeUsingBinding(self, names.err, names.late_output_names);
            const has_err_binding = try makeUsingBinding(self, names.has_err, names.late_output_names);
            const stack_id = try registerUsingVar(self, stack_binding, names.stack, zero_span, names.late_output_names);
            const err_id = try registerUsingVar(self, err_binding, names.err, zero_span, names.late_output_names);
            const has_err_id = try registerUsingVar(self, has_err_binding, names.has_err, zero_span, names.late_output_names);
            // This emitted region owns a lexical boundary before any helper
            // call/reference is created in its body.
            const try_block = try self.ast.addNode(.{ .tag = .block_statement, .span = zero_span, .data = .{ .list = try self.ast.addNodeList(&.{}) } });
            const try_scope = if (self.semantic_edit_enabled)
                try self.addGeneratedScope(self.current_scope, try_block, .block)
            else
                self.current_scope;
            const hoist_functions = kind == .program or self.options.unsupported.block_scoping;
            // 블록·함수 본문의 `using` 은 native let/const 가 되는 타겟이면 const 로 남긴다.
            const using_kind: VariableDeclarationKind = if (kind == .program or self.options.unsupported.block_scoping) .@"var" else .@"const";

            var i: u32 = 0;
            var in_prologue = true;
            while (i < len) : (i += 1) {
                const stmt: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[start + i]));
                const node = self.ast.getNode(stmt);
                if (in_prologue and isDirective(node)) {
                    try push(self, &head, stmt);
                    continue;
                }
                in_prologue = false;

                if (node.tag == .variable_declaration and self.ast.hasExtra(node.data.extra, 3)) {
                    const vkind = self.ast.variableDeclarationKind(node);
                    if (vkind.isUsing()) {
                        try transformUsingDeclarators(self, &body, self.readU32(node.data.extra, 1), self.readU32(node.data.extra, 2), vkind == .await_using, names.stack, stack_id, names.late_output_names, try_scope, using_kind, node.span);
                        continue;
                    }
                    if (kind == .program and (vkind == .let or vkind == .@"const")) {
                        try push(self, &body, try asVarDeclaration(self, node));
                        continue;
                    }
                }

                switch (node.tag) {
                    .function_declaration => if (hoist_functions) {
                        try push(self, &head, stmt);
                        continue;
                    },
                    else => {},
                }

                if (kind == .program) {
                    switch (node.tag) {
                        .import_declaration, .export_all_declaration => {
                            try push(self, &head, stmt);
                            continue;
                        },
                        .class_declaration => {
                            try push(self, &body, try classAsVar(self, stmt, node));
                            continue;
                        },
                        .export_named_declaration => {
                            const x = module_parser.readExportNamedExtras(self.ast, node.data.extra);
                            if (!x.source.isNone()) {
                                try push(self, &head, stmt);
                            } else if (x.decl.isNone()) {
                                try push(self, &tail, stmt);
                            } else {
                                const decl = self.ast.getNode(x.decl);
                                switch (decl.tag) {
                                    .variable_declaration => {
                                        try collectDeclNames(self, decl, &export_specs);
                                        try push(self, &body, try asVarDeclaration(self, decl));
                                    },
                                    .class_declaration => {
                                        const cname = self.readNodeIdx(decl.data.extra, ast_mod.ClassExtra.name);
                                        try export_specs.append(self.allocator, try makeExportSpec(self, self.ast.getText(self.ast.getNode(cname).span), cname, null, null));
                                        try push(self, &body, try classAsVar(self, x.decl, decl));
                                    },
                                    // `export function` 과 TS 전용 선언(enum/namespace 등)은 try 밖.
                                    else => try push(self, &head, stmt),
                                }
                            }
                            continue;
                        },
                        .export_default_declaration => {
                            const operand = node.data.unary.operand;
                            const on = self.ast.getNode(operand);
                            if (on.tag == .function_declaration) {
                                try push(self, &head, stmt);
                                continue;
                            }
                            const named_class = on.tag == .class_declaration and !self.readNodeIdx(on.data.extra, ast_mod.ClassExtra.name).isNone();
                            if (named_class) {
                                const cname = self.readNodeIdx(on.data.extra, ast_mod.ClassExtra.name);
                                try export_specs.append(self.allocator, try makeExportSpec(self, self.ast.getText(self.ast.getNode(cname).span), cname, "default", null));
                                try push(self, &body, try classAsVar(self, operand, on));
                            } else {
                                const default_name = try uniqueSourceName(self, "_default");
                                const value = if (on.tag == .class_declaration) try classExpressionOf(self, operand, on) else operand;
                                const binding = try es_helpers.makeSyntheticBinding(self, try self.ast.addString(default_name));
                                const default_symbol: ?SymbolId = if (self.semantic_edit_enabled) blk: {
                                    if (std.mem.eql(u8, default_name, "_default")) {
                                        const raw_id = self.getSymbolIdAt(stmt) orelse return giveUp(self, "default export facade has no SymbolId", .{});
                                        try self.setGeneratedSymbolId(binding, raw_id);
                                        try self.ensureSymbolDeclarationAtNode(raw_id, self.programScope(), binding);
                                        break :blk @fromBackingInt(@intCast(raw_id));
                                    }
                                    break :blk try self.declareSyntheticInScope(binding, node.span, .variable_var, self.programScope());
                                } else null;
                                const decl = try es_helpers.makeVarDeclaration(self, &.{try es_helpers.makeDeclarator(self, binding, value, node.span)}, .@"var", node.span);
                                try export_specs.append(self.allocator, try makeExportSpec(self, default_name, .none, "default", default_symbol));
                                try push(self, &body, decl);
                            }
                            continue;
                        },
                        else => {},
                    }
                }

                try push(self, &body, stmt);
            }

            // var _stack = [], _error = void 0, _hasError = false;
            const empty_array = try self.ast.addNode(.{ .tag = .array_expression, .span = zero_span, .data = .{ .list = .{ .start = 0, .len = 0 } } });
            const init_decl = try es_helpers.makeVarDeclaration(self, &.{
                try es_helpers.makeDeclarator(self, stack_binding, empty_array, zero_span),
                try es_helpers.makeDeclarator(self, err_binding, try es_helpers.makeVoidZero(self, zero_span), zero_span),
                try es_helpers.makeDeclarator(self, has_err_binding, try es_helpers.makeBoolLiteral(self, false), zero_span),
            }, .@"var", zero_span);

            self.ast.nodes.items[@backingInt(try_block)].data.list = try self.ast.addNodeList(body.items);
            try moveUsingRegionToScope(self, try_block, self.current_scope, try_scope, kind == .program or self.options.unsupported.block_scoping);
            const catch_clause = try buildCatchClause(self, names, zero_span, err_id, has_err_id, self.current_scope);
            const finally_block = try buildFinallyBlock(self, names, has_await_using, zero_span, stack_id, err_id, has_err_id, self.current_scope);
            const try_stmt = try self.ast.addNode(.{
                .tag = .try_statement,
                .span = zero_span,
                .data = .{ .ternary = .{ .a = try_block, .b = catch_clause, .c = finally_block } },
            });

            try head.append(self.allocator, init_decl);
            try head.append(self.allocator, try_stmt);
            try head.appendSlice(self.allocator, tail.items);
            if (export_specs.items.len > 0) {
                const specs = try self.ast.addNodeList(export_specs.items);
                const none = @backingInt(NodeIndex.none);
                try head.append(self.allocator, try self.addExtraNode(.export_named_declaration, zero_span, &.{ none, specs.start, specs.len, none, 0, 0 }));
            }
            return .{ .statements = try self.ast.addNodeList(head.items), .disposal_try = try_stmt };
        }

        /// `for ([await] using x of it) body` → `for (const _using of it) { [await] using x = _using; body }`.
        /// 루프 헤더의 using 은 어떤 경로에서도 낮춰지지 않았다 — es2015+ 에선 `using` 문법이
        /// 그대로 남고, es5 에선 dispose 없이 var 가 됐다 (#4730). 본문 블록으로 옮기면 블록
        /// 낮추기가 그대로 적용된다. 노드를 **제자리에서** 바꾸므로 모든 진입점(일반 방문,
        /// 라벨 붙은 루프, 상태 기계)이 같은 모양을 보고, 두 번째 호출은 아무 일도 안 한다.
        pub fn normalizeForOfUsingHead(self: *Transformer, idx: NodeIndex, bind_stable: bool) Transformer.Error!bool {
            if (!self.options.unsupported.using) return false;
            const node = self.ast.getNode(idx);
            if (node.tag != .for_of_statement and node.tag != .for_await_of_statement) return false;
            const left = node.data.ternary.a;
            if (left.isNone()) return false;
            const ln = self.ast.getNode(left);
            if (ln.tag != .variable_declaration or !self.ast.hasExtra(ln.data.extra, 3)) return false;
            const vkind = self.ast.variableDeclarationKind(ln);
            if (!vkind.isUsing()) return false;
            if (self.readU32(ln.data.extra, 2) != 1) return false;
            const d = self.ast.getNode(@fromBackingInt(@intCast(self.ast.extra_data.items[self.readU32(ln.data.extra, 1)])));
            const binding = self.readNodeIdx(d.data.extra, 0);

            const tmp_name = try uniqueSynthName(self, "_using", &self.using_head_counter);
            defer self.allocator.free(tmp_name);
            const tmp_span = try self.ast.addString(tmp_name);
            if (self.semantic_edit_enabled) try self.generated_temp_spans.append(self.allocator, tmp_span);
            const tmp_binding = try es_helpers.makeSyntheticBinding(self, tmp_span);
            const tmp_ref = try es_helpers.makeSyntheticRefFromSpan(self, tmp_span);
            // All callers bind the generated loop head and its initializer
            // reference at the source loop owner. Prepasses can move the loop
            // into a generated callback, so keep a relocation record unless
            // the ordinary for-of visitor will retain the owner in place.
            if (self.semantic_edit_enabled) {
                const loop_scope = self.outputOwnedScope(idx) orelse return giveUp(self, "missing using for-of scope", .{});
                const symbol = try self.declareSyntheticInScope(tmp_binding, ln.span, .variable_const, loop_scope);
                es_helpers.markStandaloneLateSyntheticTemp(self, symbol, loop_scope);
                try self.addSyntheticRefInScope(tmp_ref, symbol, loop_scope, .{ .read = true });
                const stable_owner = bind_stable and node.tag == .for_of_statement and self.pending_loop_extraction_depth == 0;
                if (!stable_owner) try self.trackGeneratorStateReference(tmp_ref, symbol, loop_scope, .{ .read = true });
            }
            const new_left = try es_helpers.makeVarDeclaration(self, &.{
                try es_helpers.makeDeclarator(self, tmp_binding, .none, ln.span),
            }, .@"const", ln.span);
            const using_decl = try es_helpers.makeVarDeclaration(self, &.{
                try es_helpers.makeDeclarator(self, binding, tmp_ref, d.span),
            }, vkind, ln.span);
            const new_body = try self.ast.addNode(.{ .tag = .block_statement, .span = node.span, .data = .{
                .list = try self.ast.addNodeList(&.{ using_decl, node.data.ternary.c }),
            } });
            self.ast.nodes.items[@backingInt(idx)].data.ternary.a = new_left;
            self.ast.nodes.items[@backingInt(idx)].data.ternary.c = new_body;
            return true;
        }

        /// `let`/`const` 선언을 같은 declarator 들의 `var` 선언으로 (모듈 최상위 전용).
        fn asVarDeclaration(self: *Transformer, decl: Node) Transformer.Error!NodeIndex {
            return self.addExtraNode(.variable_declaration, decl.span, &.{
                @backingInt(VariableDeclarationKind.@"var"),
                self.readU32(decl.data.extra, 1),
                self.readU32(decl.data.extra, 2),
            });
        }

        fn classExpressionOf(self: *Transformer, source_idx: NodeIndex, decl: Node) Transformer.Error!NodeIndex {
            // The declaration name owns the outer source SID. Its expression
            // copy needs a distinct physical name leaf for the existing self
            // SID, plus independent extra slots so later class visits cannot
            // rewrite the source declaration's name edge.
            var slots: [8]u32 = undefined;
            for (0..slots.len) |i| slots[i] = self.ast.extra_data.items[decl.data.extra + i];
            const class_name = self.readNodeIdx(decl.data.extra, ast_mod.ClassExtra.name);
            const self_symbol = self.class_self_symbol_map.get(@backingInt(source_idx));
            if (!class_name.isNone()) {
                const name = try self.ast.addNode(self.ast.getNode(class_name));
                slots[ast_mod.ClassExtra.name] = @backingInt(name);
                if (self_symbol) |sid| {
                    if (self.semantic_edit_enabled) {
                        const owner = self.outputOwnedScope(source_idx) orelse return giveUp(self, "using class expression lost its actual self owner", .{});
                        if (!try self.bindClassSelfStorage(source_idx, name, owner))
                            return giveUp(self, "using class expression lost its existing self identity", .{});
                    } else try self.rebindOutputBinding(name, sid);
                }
            }
            const expression = try self.ast.addNode(.{ .tag = .class_expression, .span = decl.span, .data = .{ .extra = try self.ast.addExtras(&slots) } });
            try self.remapCopiedScopeOwner(source_idx, expression);
            if (self_symbol) |sid| try self.class_self_symbol_map.put(self.allocator, @backingInt(expression), sid);
            return expression;
        }

        /// `class C {}` → `var C = class C {}` — 모듈 스코프에 남아 끌어올린 함수·export 가 본다.
        fn classAsVar(self: *Transformer, source_idx: NodeIndex, decl: Node) Transformer.Error!NodeIndex {
            const cname = self.readNodeIdx(decl.data.extra, ast_mod.ClassExtra.name);
            const name_span = try self.ast.addString(self.ast.getText(self.ast.getNode(cname).span));
            const binding = try self.makeUserBinding(name_span, cname);
            return es_helpers.makeVarDeclaration(self, &.{try es_helpers.makeDeclarator(self, binding, try classExpressionOf(self, source_idx, decl), decl.span)}, .@"var", decl.span);
        }

        fn collectDeclNames(self: *Transformer, decl: Node, specs: *std.ArrayList(NodeIndex)) Transformer.Error!void {
            const BlockScoping = @import("es2015_block_scoping.zig").ES2015BlockScoping(Transformer);
            const ds = self.readU32(decl.data.extra, 1);
            const dl = self.readU32(decl.data.extra, 2);
            var j: u32 = 0;
            while (j < dl) : (j += 1) {
                const d = self.ast.getNode(@fromBackingInt(@intCast(self.ast.extra_data.items[ds + j])));
                if (d.tag != .variable_declarator) continue;
                var bindings: std.ArrayList(NodeIndex) = .empty;
                defer bindings.deinit(self.allocator);
                try BlockScoping.collectBindingNodes(self, self.readNodeIdx(d.data.extra, 0), &bindings);
                for (bindings.items) |b| try specs.append(self.allocator, try makeExportSpec(self, self.ast.getText(self.ast.getNode(b).span), b, null, null));
            }
        }

        /// `local as exported` 지정자. exported 가 null 이면 local 과 같은 이름. `local_origin` 은
        /// local 의 원래 바인딩(합성 `_default` 면 `.none`) — 심볼을 물려준다 (#4760).
        fn makeExportSpec(self: *Transformer, local: []const u8, local_origin: NodeIndex, exported: ?[]const u8, local_symbol: ?SymbolId) Transformer.Error!NodeIndex {
            const local_ref = if (local_origin.isNone()) blk: {
                if (self.semantic_edit_enabled) {
                    const symbol = local_symbol orelse return giveUp(self, "generated default export has no exact SymbolId", .{});
                    break :blk try self.makeSyntheticRefForSymbol(symbol, self.programScope(), .{ .read = true });
                }
                break :blk try es_helpers.makeSyntheticRef(self, local);
            } else blk: {
                const ref = try self.makeIdentifierRefWithSymbol(try self.ast.addString(local), local_origin);
                if (self.semantic_edit_enabled) try self.trackUserReadFromBinding(ref, local_origin, self.programScope());
                break :blk ref;
            };
            const exported_ref = if (exported) |e| try es_helpers.makePropertyName(self, e) else local_ref;
            return self.ast.addNode(.{ .tag = .export_specifier, .span = Span{ .start = 0, .end = 0 }, .data = .{ .binary = .{ .left = local_ref, .right = exported_ref, .flags = 0 } } });
        }

        /// 소스와 겹치지 않고, 이전에 같은 `counter` 로 만든 이름과도 겹치지 않는 이름.
        fn uniqueSynthName(self: *Transformer, base: []const u8, counter: *u32) Transformer.Error![]const u8 {
            while (true) {
                counter.* += 1;
                const n = counter.*;
                const name = if (n == 1) try self.allocator.dupe(u8, base) else try std.fmt.allocPrint(self.allocator, "{s}{d}", .{ base, n });
                const in_source = try es_helpers.nameAppearsInSource(self, name);
                const visible_to_eval = try nameVisibleToEval(self, name);
                if (!in_source and !visible_to_eval) return name;
                self.allocator.free(name);
            }
        }

        fn uniqueSourceName(self: *Transformer, base: []const u8) Transformer.Error![]const u8 {
            var n: u32 = 1;
            while (true) : (n += 1) {
                const name = if (n == 1) try self.allocator.dupe(u8, base) else try std.fmt.allocPrint(self.allocator, "{s}{d}", .{ base, n });
                const in_source = try es_helpers.nameAppearsInSource(self, name);
                const visible_to_eval = try nameVisibleToEval(self, name);
                if (!in_source and !visible_to_eval) return name;
                self.allocator.free(name);
            }
        }

        /// using 선언의 각 declarator 를 `<kind> x = __using(_stack, expr [, true])` 로.
        fn transformUsingDeclarators(
            self: *Transformer,
            out: *std.ArrayList(NodeIndex),
            decl_start: u32,
            decl_len: u32,
            is_await: bool,
            stack_span: Span,
            stack_id: ?SymbolId,
            late_output_names: bool,
            reference_scope: ScopeId,
            decl_kind: VariableDeclarationKind,
            span: Span,
        ) Transformer.Error!void {
            const saved_scope = self.current_scope;
            self.current_scope = reference_scope;
            defer self.current_scope = saved_scope;
            var j: u32 = 0;
            while (j < decl_len) : (j += 1) {
                const raw = self.ast.extra_data.items[decl_start + j];
                const decl = self.ast.getNode(@fromBackingInt(@intCast(raw)));
                if (decl.tag != .variable_declarator) continue;

                const de = decl.data.extra;
                const name_idx = self.readNodeIdx(de, 0);
                const init_idx = self.readNodeIdx(de, 2);

                // 방문은 호출자(목록 방문 또는 상태 기계)가 한다.
                const new_name = name_idx;
                const new_init = if (!init_idx.isNone())
                    init_idx
                else
                    // using은 항상 초기화가 필요하지만 방어적으로 void 0 사용
                    try es_helpers.makeVoidZero(self, span);

                const stack_ref = try makeUsingRef(self, stack_span, late_output_names);
                try registerUsingRef(self, stack_ref, stack_id, reference_scope, .{ .read = true });
                const using_ref = try es_helpers.makeRuntimeHelperRef(self, "__using");
                const using_call = if (is_await)
                    try es_helpers.makeCallExpr(self, using_ref, &.{ stack_ref, new_init, try es_helpers.makeBoolLiteral(self, true) }, span)
                else
                    try es_helpers.makeCallExpr(self, using_ref, &.{ stack_ref, new_init }, span);

                const none = @backingInt(NodeIndex.none);
                const new_decl = try self.addExtraNode(.variable_declarator, decl.span, &.{
                    @backingInt(new_name), none, @backingInt(using_call),
                });
                try out.append(self.allocator, try es_helpers.makeVarDeclaration(self, &.{new_decl}, decl_kind, span));
            }
        }

        /// catch (_) { _error = _; _hasError = true; }
        fn buildCatchClause(self: *Transformer, names: Names, span: Span, err_id: ?SymbolId, has_err_id: ?SymbolId, parent_scope: ScopeId) Transformer.Error!NodeIndex {
            const catch_param = try makeUsingBinding(self, names.catch_param, names.late_output_names);
            const err_target = try makeUsingRef(self, names.err, names.late_output_names);
            const caught_ref = try makeUsingRef(self, names.catch_param, names.late_output_names);
            const has_err_target = try makeUsingRef(self, names.has_err, names.late_output_names);
            const set_err = try es_helpers.makeExprStmt(self, try self.ast.addNode(.{ .tag = .assignment_expression, .span = span, .data = .{ .binary = .{
                .left = err_target,
                .right = caught_ref,
                .flags = 0,
            } } }), span);
            const set_has = try es_helpers.makeExprStmt(self, try self.ast.addNode(.{ .tag = .assignment_expression, .span = span, .data = .{ .binary = .{
                .left = has_err_target,
                .right = try es_helpers.makeBoolLiteral(self, true),
                .flags = 0,
            } } }), span);
            const body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = try self.ast.addNodeList(&.{ set_err, set_has }) } });
            const clause = try self.ast.addNode(.{
                .tag = .catch_clause,
                .span = span,
                .data = .{ .binary = .{ .left = catch_param, .right = body, .flags = 0 } },
            });
            if (self.semantic_edit_enabled) {
                const catch_scope = try self.addGeneratedScope(parent_scope, clause, .catch_clause);
                const body_scope = try self.addGeneratedScope(catch_scope, body, .block);
                const catch_id = try self.declareSyntheticInScope(catch_param, span, .catch_binding, catch_scope);
                if (names.late_output_names) es_helpers.markStandaloneLateSyntheticTemp(self, catch_id, catch_scope);
                try registerUsingRef(self, err_target, err_id, body_scope, .{ .write = true });
                // The catch binding already has an exact SymbolId and scope.
                // Do not defer this use as a hoisted temp during state-machine
                // collection: it belongs to this generated catch clause.
                try self.addSyntheticRefInScope(caught_ref, catch_id, body_scope, .{ .read = true });
                try registerUsingRef(self, has_err_target, has_err_id, body_scope, .{ .write = true });
            }
            return clause;
        }

        /// finally { [await] __callDispose(_stack, _error, _hasError); }
        fn buildFinallyBlock(self: *Transformer, names: Names, has_await: bool, span: Span, stack_id: ?SymbolId, err_id: ?SymbolId, has_err_id: ?SymbolId, reference_scope: ScopeId) Transformer.Error!NodeIndex {
            const body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = try self.ast.addNodeList(&.{}) } });
            const body_scope = if (self.semantic_edit_enabled) try self.addGeneratedScope(reference_scope, body, .block) else reference_scope;
            const saved_scope = self.current_scope;
            self.current_scope = body_scope;
            defer self.current_scope = saved_scope;
            const stack_ref = try makeUsingRef(self, names.stack, names.late_output_names);
            const err_ref = try makeUsingRef(self, names.err, names.late_output_names);
            const has_err_ref = try makeUsingRef(self, names.has_err, names.late_output_names);
            try registerUsingRef(self, stack_ref, stack_id, body_scope, .{ .read = true });
            try registerUsingRef(self, err_ref, err_id, body_scope, .{ .read = true });
            try registerUsingRef(self, has_err_ref, has_err_id, body_scope, .{ .read = true });
            const call = try es_helpers.makeCallExpr(self, try es_helpers.makeRuntimeHelperRef(self, "__callDispose"), &.{
                stack_ref,
                err_ref,
                has_err_ref,
            }, span);
            const expr = if (has_await) try es_helpers.makeAwaitExpression(self, call, span) else call;
            const expr_stmt = try es_helpers.makeExprStmt(self, expr, span);
            self.ast.nodes.items[@backingInt(body)].data.list = try self.ast.addNodeList(&.{expr_stmt});
            return body;
        }
    };
}

fn makeUsingBinding(self: anytype, name_span: Span, late_output_name: bool) !NodeIndex {
    return if (late_output_name)
        es_helpers.makeExactSyntheticBindingFromSpan(self, name_span)
    else
        es_helpers.makeSyntheticBinding(self, name_span);
}

fn makeUsingRef(self: anytype, name_span: Span, late_output_name: bool) !NodeIndex {
    return if (late_output_name)
        es_helpers.makeExactSyntheticRefFromSpan(self, name_span)
    else
        es_helpers.makeSyntheticRefFromSpan(self, name_span);
}

fn registerUsingVar(self: anytype, binding: NodeIndex, name_span: Span, declaration_span: Span, late_output_name: bool) !?SymbolId {
    if (!self.semantic_edit_enabled) return null;
    const owner_scope = self.nearestVarScope(self.current_scope);
    const id = if (self.state_machine_depth > 0)
        try self.registerGeneratedWrapperTemp(binding, name_span, declaration_span, owner_scope)
    else
        try self.declareSyntheticInScope(binding, declaration_span, SymbolKind.variable_var, owner_scope);
    if (late_output_name) es_helpers.markStandaloneLateSyntheticTemp(self, id, self.current_scope);
    return id;
}

fn registerUsingRef(self: anytype, ref: NodeIndex, id: ?SymbolId, scope: ScopeId, flags: ReferenceFlags) !void {
    if (!self.semantic_edit_enabled) return;
    const symbol = id orelse return giveUp(self, "using temp reference has no producer SymbolId", .{});
    if (self.state_machine_depth > 0) {
        if (!self.options.unsupported.generator)
            return giveUp(self, "using temp reference entered a state machine without generator lowering", .{});
        try self.trackGeneratorStateReference(ref, symbol, scope, flags);
        return;
    }
    try self.addSyntheticRefInScope(ref, symbol, scope, flags);
}

test "#4819 standalone using locals defer their names to exact SymbolIds" {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const SemanticAnalyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    const TransformOptions = @import("transformer.zig").TransformOptions;
    const Transformer = @import("transformer.zig").Transformer;
    const Using = ES2025Using(Transformer);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "var _stack = 0, _error = 0, _hasError = 0, _ = 0; export {};");
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".mjs");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
        .defer_runtime_helper_name_resolution = true,
    });
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.semantic_edit_enabled = true;
    transformer.current_scope = transformer.programScope();

    const names = try Using.allocNames(&transformer);
    try std.testing.expect(names.late_output_names);
    try std.testing.expectEqual(@as(usize, 4), transformer.late_output_name_bases.count());
    try std.testing.expectEqualStrings("_stack2", transformer.ast.getText(names.stack));
    try std.testing.expectEqualStrings("_error2", transformer.ast.getText(names.err));
    try std.testing.expectEqualStrings("_hasError2", transformer.ast.getText(names.has_err));
    try std.testing.expectEqualStrings("_2", transformer.ast.getText(names.catch_param));

    const owner_scope = transformer.nearestVarScope(transformer.current_scope);
    const spans = [_]Span{ names.stack, names.err, names.has_err };
    var ids: [3]SymbolId = undefined;
    for (spans, 0..) |name_span, i| {
        const binding = try makeUsingBinding(&transformer, name_span, names.late_output_names);
        try std.testing.expectEqualStrings(transformer.ast.getText(name_span), transformer.ast.getText(transformer.ast.getNode(binding).span));
        ids[i] = (try registerUsingVar(&transformer, binding, name_span, .EMPTY, names.late_output_names)) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(?u32, @backingInt(ids[i])), transformer.getSymbolIdAt(binding));
    }

    // A second using region in the same owner must get fresh staging names;
    // otherwise registering the hoisted `_stack`/`_error`/`_hasError` locals
    // fails with DuplicateBinding before exact-ID final naming can run.
    const second_names = try Using.allocNames(&transformer);
    try std.testing.expect(second_names.late_output_names);
    try std.testing.expectEqual(@as(usize, 8), transformer.late_output_name_bases.count());
    const second_spans = [_]Span{ second_names.stack, second_names.err, second_names.has_err };
    var second_ids: [3]SymbolId = undefined;
    for (second_spans, 0..) |name_span, i| {
        const binding = try makeUsingBinding(&transformer, name_span, second_names.late_output_names);
        second_ids[i] = (try registerUsingVar(&transformer, binding, name_span, .EMPTY, second_names.late_output_names)) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(?u32, @backingInt(second_ids[i])), transformer.getSymbolIdAt(binding));
        try std.testing.expect(!std.mem.eql(u8, transformer.ast.getText(name_span), transformer.ast.getText(spans[i])));
        try std.testing.expect(second_ids[i] != ids[i]);
    }

    const editor = if (transformer.semantic_editor) |*value| value else return error.TestUnexpectedResult;
    for (ids) |id| {
        const symbol = editor.symbols.items[@backingInt(id)];
        try std.testing.expectEqual(owner_scope, symbol.scope_id);
        try std.testing.expectEqual(@as(?@import("../semantic/symbol.zig").SyntheticKind, .standalone_temp_binding), symbol.synthetic_kind);
    }

    const stack_ref = try makeUsingRef(&transformer, names.stack, names.late_output_names);
    try std.testing.expectEqualStrings(transformer.ast.getText(names.stack), transformer.ast.getText(transformer.ast.getNode(stack_ref).span));
    try registerUsingRef(&transformer, stack_ref, ids[0], owner_scope, .{ .read = true });
    const stack_reference = (try editor.referenceForNode(stack_ref)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(ids[0], stack_reference.symbol_id);
    try std.testing.expect(stack_reference.flags.read);

    const catch_clause = try Using.buildCatchClause(&transformer, names, .EMPTY, ids[1], ids[2], owner_scope);
    const catch_node = transformer.ast.getNode(catch_clause);
    const catch_binding = catch_node.data.binary.left;
    try std.testing.expectEqualStrings(transformer.ast.getText(names.catch_param), transformer.ast.getText(transformer.ast.getNode(catch_binding).span));
    const catch_raw_id = transformer.getSymbolIdAt(catch_binding) orelse return error.TestUnexpectedResult;
    const catch_id: SymbolId = @fromBackingInt(@intCast(catch_raw_id));
    const catch_symbol = editor.symbols.items[catch_raw_id];
    try std.testing.expectEqual(@as(?@import("../semantic/symbol.zig").SyntheticKind, .standalone_temp_binding), catch_symbol.synthetic_kind);
    try std.testing.expectEqual(
        @import("../semantic/scope.zig").ScopeKind.catch_clause,
        editor.scopes.items[catch_symbol.scope_id.toIndex()].kind,
    );

    const catch_body = transformer.ast.getNode(catch_node.data.binary.right);
    const catch_statements = catch_body.data.list;
    const set_error_stmt: NodeIndex = @fromBackingInt(@intCast(transformer.ast.extra_data.items[catch_statements.start]));
    const set_error = transformer.ast.getNode(transformer.ast.getNode(set_error_stmt).data.unary.operand);
    const caught_ref = set_error.data.binary.right;
    try std.testing.expectEqualStrings(transformer.ast.getText(names.catch_param), transformer.ast.getText(transformer.ast.getNode(caught_ref).span));
    const caught_reference = (try editor.referenceForNode(caught_ref)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(catch_id, caught_reference.symbol_id);
    try std.testing.expect(caught_reference.flags.read);
    try std.testing.expect(!caught_reference.flags.write);

    // A dynamic scope must keep the old source-safe spelling path.
    editor.scopes.items[transformer.current_scope.toIndex()].subtree_has_direct_eval = true;
    const dynamic_names = try Using.allocNames(&transformer);
    try std.testing.expect(!dynamic_names.late_output_names);
}

test "#6003 using fallback skips decoded names visible through direct eval" {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const SemanticAnalyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    const TransformOptions = @import("transformer.zig").TransformOptions;
    const Transformer = @import("transformer.zig").Transformer;
    const Using = ES2025Using(Transformer);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "function run() { " ++
        "eval('typeof \\\\u005fstack'); " ++
        "eval('typeof \\\\u005ferror'); " ++
        "eval('typeof \\\\u005fhasError'); " ++
        "eval('typeof \\\\u005f'); }";
    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".mjs");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
        .defer_runtime_helper_name_resolution = true,
    });
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.semantic_edit_enabled = true;
    transformer.current_scope = transformer.programScope();

    const names = try Using.allocNames(&transformer);
    try std.testing.expect(!names.late_output_names);
    try std.testing.expectEqualStrings("_stack2", transformer.ast.getText(names.stack));
    try std.testing.expectEqualStrings("_error2", transformer.ast.getText(names.err));
    try std.testing.expectEqualStrings("_hasError2", transformer.ast.getText(names.has_err));
    try std.testing.expectEqualStrings("_2", transformer.ast.getText(names.catch_param));

    transformer.using_counter = 0;
    transformer.current_scope = .none;
    const unscoped_names = try Using.allocNames(&transformer);
    try std.testing.expect(!unscoped_names.late_output_names);
    try std.testing.expectEqualStrings("_stack2", transformer.ast.getText(unscoped_names.stack));
}

test "#4819 generator using refs retain their producer SymbolId" {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const SemanticAnalyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    const TransformOptions = @import("transformer.zig").TransformOptions;
    const Transformer = @import("transformer.zig").Transformer;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "export {};");
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".mjs");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
    });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.semantic_edit_enabled = true;

    const none = @backingInt(ast_mod.NodeIndex.none);
    const empty_list = try transformer.ast.addNodeList(&.{});
    const owner_params = try transformer.ast.addFormalParameters(empty_list, .EMPTY);
    const owner_body = try transformer.ast.addNode(.{
        .tag = .block_statement,
        .span = .EMPTY,
        .data = .{ .list = empty_list },
    });
    const owner_extra = try transformer.ast.addExtras(&.{ none, @backingInt(owner_params), @backingInt(owner_body), 0, none });
    const owner = try transformer.ast.addNode(.{
        .tag = .function_expression,
        .span = .EMPTY,
        .data = .{ .extra = owner_extra },
    });
    const owner_scope = try transformer.addGeneratedFunctionScope(transformer.programScope(), owner);
    transformer.current_scope = owner_scope;
    transformer.state_machine_depth = 1;
    defer transformer.state_machine_depth = 0;

    const name_span = try transformer.ast.addString("_stack");
    const binding = try es_helpers.makeSyntheticBinding(&transformer, name_span);
    const id = (try transformer.registerGeneratedWrapperTemp(binding, name_span, .EMPTY, owner_scope)) orelse
        return error.TestUnexpectedResult;
    const reference = try es_helpers.makeExactSyntheticRefFromSpan(&transformer, name_span);
    try registerUsingRef(&transformer, reference, id, owner_scope, .{ .read = true });

    try std.testing.expectEqual(@as(usize, 1), transformer.generator_state_semantic_refs.items.len);
    try std.testing.expectEqual(@as(u32, @backingInt(id)), transformer.generator_state_semantic_refs.items[0].symbol_id);
    try std.testing.expectEqual(@as(?u32, @backingInt(id)), transformer.getSymbolIdAt(reference));
    try std.testing.expectEqual(@as(usize, 0), transformer.pending_temp_ref_chains.count());
    try std.testing.expectEqual(@as(usize, 0), transformer.pending_temp_refs.items.len);

    const statement = try transformer.ast.addNode(.{
        .tag = .expression_statement,
        .span = .EMPTY,
        .data = .{ .unary = .{ .operand = reference, .flags = 0 } },
    });
    const callback_body_list = try transformer.ast.addNodeList(&.{statement});
    const callback_body = try transformer.ast.addNode(.{
        .tag = .block_statement,
        .span = .EMPTY,
        .data = .{ .list = callback_body_list },
    });
    const state_name = try transformer.ast.addString("_state");
    const state_parameter = try es_helpers.makeSyntheticBinding(&transformer, state_name);
    const callback_params_list = try transformer.ast.addNodeList(&.{state_parameter});
    const callback_params = try transformer.ast.addFormalParameters(callback_params_list, .EMPTY);
    const callback_extra = try transformer.ast.addExtras(&.{ none, @backingInt(callback_params), @backingInt(callback_body), 0, none });
    const callback = try transformer.ast.addNode(.{
        .tag = .function_expression,
        .span = .EMPTY,
        .data = .{ .extra = callback_extra },
    });
    try transformer.bindGeneratedState(owner_scope, owner_scope, callback, state_parameter, 0, &.{}, &.{}, .EMPTY);

    try std.testing.expectEqual(@as(usize, 0), transformer.generator_state_semantic_refs.items.len);
    try std.testing.expectEqual(@as(usize, 0), transformer.pending_temp_ref_chains.count());
    try std.testing.expectEqual(@as(?u32, @backingInt(id)), transformer.getSymbolIdAt(reference));
    const editor = if (transformer.semantic_editor) |*value| value else return error.TestUnexpectedResult;
    const reference_record = (try editor.referenceForNode(reference)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(id, reference_record.symbol_id);
    try std.testing.expectEqual(editor.scope_owner_map.get(@backingInt(callback)).?, @backingInt(reference_record.scope_id));
}

// readU32 헬퍼: Transformer에 이미 정의된 것을 사용 (mixin 패턴)

fn moveUsingRegionToScope(self: anytype, root: NodeIndex, source: ScopeId, target: ScopeId, preserve_storage: bool) !void {
    if (!self.semantic_edit_enabled or source == target) return;
    try self.reparentGeneratedBodyScopes(source, target, root);
    const editor = &self.semantic_editor.?;
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    try stack.append(self.allocator, root);
    while (stack.pop()) |node| {
        if (node.isNone()) continue;
        const n = self.ast.getNode(node);
        if (n.tag == .binding_identifier and !preserve_storage) {
            if (self.getSymbolIdAt(node)) |raw| {
                const symbol = editor.symbols.items[raw];
                if (symbol.scope_id == source and symbol.kind != .variable_var and symbol.kind != .parameter and symbol.kind != .import_binding)
                    try self.relocateOutputSymbolAs(raw, target, node);
            }
        }
        const maybe = editor.referenceForNode(node) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return giveUp(self, "using region lost a source reference: {s}", .{@errorName(err)}),
        };
        if (maybe) |reference| {
            if (!reference.flags.declare and reference.scope_id == source) {
                if (self.tracked_runtime_helper_ref_index.contains(@backingInt(node)))
                    try self.relocateRuntimeHelperRef(node, target)
                else
                    editor.moveReference(node, target, reference.stmt_idx, reference.scope_stmt_idx) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return giveUp(self, "using region cannot move a source reference: {s}", .{@errorName(err)}),
                    };
            }
        }
        var children = @import("../parser/ast_walk.zig").children(self.ast, n);
        while (children.next()) |child| try stack.append(self.allocator, child);
    }
}

test "using class expression handoff preserves distinct source outer and actual self storage" {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const Analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    const Transformer = @import("transformer.zig").Transformer;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "export class Item { static value = 2; }");
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".mjs");
    _ = try parser.parse();
    var analyzer = Analyzer.init(a, &parser.ast);
    analyzer.is_module = true;
    analyzer.enable_exact_declaration_anchors = true;
    analyzer.enable_source_external_origins = true;
    analyzer.collect_unresolved_reference_nodes = true;
    try analyzer.analyze();
    var source: NodeIndex = .none;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag == .class_declaration) source = @fromBackingInt(@as(u32, @intCast(raw)));
    }
    try std.testing.expect(!source.isNone());
    const original = parser.ast.getNode(source);
    const name = parser.ast.readExtraNode(original.data.extra, ast_mod.ClassExtra.name);
    const outer = analyzer.symbol_ids.items[@backingInt(name)].?;
    const inner = analyzer.class_self_symbol_map.get(@backingInt(source)).?;
    const scope = analyzer.scope_owner_map.get(@backingInt(source)).?;
    try std.testing.expect(outer != inner);
    var transformer = try Transformer.init(a, &parser.ast, .{});
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.scope_history = analyzer.scope_history;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    const output = try ES2025Using(Transformer).classExpressionOf(&transformer, source, original);
    const expression = transformer.ast.getNode(output);
    const self_name = transformer.ast.readExtraNode(expression.data.extra, ast_mod.ClassExtra.name);
    try std.testing.expectEqual(ast_mod.Node.Tag.class_expression, expression.tag);
    try std.testing.expect(expression.data.extra != original.data.extra);
    try std.testing.expect(self_name != name);
    try std.testing.expectEqual(name, transformer.ast.readExtraNode(original.data.extra, ast_mod.ClassExtra.name));
    try std.testing.expectEqual(@as(?u32, outer), transformer.getSymbolIdAt(name));
    try std.testing.expectEqual(@as(?u32, outer), transformer.semantic_editor.?.symbol_ids.items[@backingInt(name)]);
    try std.testing.expectEqual(@as(?u32, inner), transformer.getSymbolIdAt(self_name));
    try std.testing.expectEqual(@as(?u32, inner), transformer.semantic_editor.?.symbol_ids.items[@backingInt(self_name)]);
    try std.testing.expectEqual(@as(?u32, inner), transformer.class_self_symbol_map.get(@backingInt(output)));
    try std.testing.expectEqual(@as(?u32, scope), if (transformer.outputOwnedScope(output)) |owner| @backingInt(owner) else null);
}

test "using class expression handoff preserves module disposal exports and runtime self reads" {
    const compat = @import("compat.zig");
    const helpers = @import("../bundler/tests/test_helpers.zig");
    for ([_]compat.ESTarget{ .es2015, .es2017 }) |target| {
        for ([_]bool{ false, true }) |minify| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try helpers.writeFile(tmp.dir, "entry.mjs", "import value,{read,number,Item} from './lib.mjs';console.log(read(),number,Item.value,Item.self()===Item,value,globalThis.LOG.join());");
            try helpers.writeFile(tmp.dir, "lib.mjs", "const log=(globalThis.LOG=[]);const resource=(value)=>({[Symbol.dispose](){log.push('d'+value);}});export function read(){return 'g'+number;}using active=resource(1);export const number=1;export class Item{static value=2;static self(){return Item;}}export default 7;");
            const entry = try helpers.absPath(&tmp, "entry.mjs");
            defer std.testing.allocator.free(entry);
            var bundler = @import("../bundler/composition.zig").Bundler.init(std.testing.allocator, .{
                .entry_points = &.{entry},
                .format = .iife,
                .platform = .node,
                .unsupported = compat.fromESTarget(target),
                .minify_identifiers = minify,
                .minify_syntax = minify,
                .minify_whitespace = minify,
            });
            defer bundler.deinit();
            const result = try bundler.bundle(std.testing.io);
            defer result.deinit(std.testing.allocator);
            try std.testing.expect(!result.hasErrors());
            try helpers.writeFile(tmp.dir, "output.cjs", result.output);
            const output = try helpers.absPath(&tmp, "output.cjs");
            defer std.testing.allocator.free(output);
            const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", output } });
            if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, actual.stdout, "g1 1 2 true 7 d1\n"))
                std.debug.print("using class target={s} minify={any} stdout={s} stderr={s}\n{s}\n", .{ @tagName(target), minify, actual.stdout, actual.stderr, result.output });
            try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
            try std.testing.expectEqualStrings("g1 1 2 true 7 d1\n", actual.stdout);
        }
    }
}
