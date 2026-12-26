//! ES2015 다운레벨링: arrow function
//!
//! --target < es2015 일 때 활성화.
//! () => expr       → function() { return expr; }
//! () => { stmts }  → function() { stmts }
//! (x) => x + 1     → function(x) { return x + 1; }
//! x => x + 1       → function(x) { return x + 1; }
//!
//! 파서에서 arrow의 params 슬롯은 세 가지 형태:
//!   1. NodeIndex.none → 빈 파라미터 (() => ...)
//!   2. binding_identifier → 단일 파라미터 (x => ...)
//!   3. formal_parameters(list) → 괄호 형태 ((x, y) => ...)
//!
//! this/arguments 캡처:
//!   arrow body 안의 this → _this, arguments → _arguments로 치환.
//!   외부 함수(visitFunction)에서 var _this = this; / var _arguments = arguments; 삽입.
//!   중첩 arrow는 같은 _this를 공유, 내부 일반 함수는 별도 스코프.
//!
//! 스펙:
//! - https://tc39.es/ecma262/#sec-arrow-function-definitions (ES2015)
//!
//! 참고:
//! - SWC: crates/swc_ecma_compat_es2015/src/arrow.rs (~253줄)
//! - ZNTC ES2017: es2017.zig lowerAsyncArrow

const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const ast_mod = @import("../parser/ast.zig");
const ast_walk = @import("../parser/ast_walk.zig");
const Scanner = @import("../lexer/scanner.zig").Scanner;
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const Tag = Node.Tag;
const es_helpers = @import("es_helpers.zig");
const es2015_params = @import("es2015_params.zig");
const FunctionInfo = @import("ast_plugin.zig").FunctionInfo;

pub const LexicalCaptureInfo = struct {
    this_value: bool = false,
    arguments_value: bool = false,
    new_target_value: bool = false,
    super_value: bool = false,

    pub fn any(self: LexicalCaptureInfo) bool {
        return self.this_value or self.arguments_value or self.new_target_value or self.super_value;
    }
};

pub fn ES2015Arrow(comptime Transformer: type) type {
    return struct {
        /// Dynamic `with` lookup can intercept generated lexical-capture aliases.
        /// Scan nested arrows and class expressions in outer-evaluated positions,
        /// while skipping ordinary functions and method bodies with their own values.
        pub fn lexicalCaptures(self: *Transformer, source_owner: NodeIndex) @import("failure.zig").Error!LexicalCaptureInfo {
            var stack: std.ArrayList(NodeIndex) = .empty;
            defer stack.deinit(self.allocator);
            var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer seen.deinit(self.allocator);
            var captures: LexicalCaptureInfo = .{};
            try stack.append(self.allocator, source_owner);

            while (stack.pop()) |idx| {
                if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) continue;
                const raw = @backingInt(idx);
                if (seen.contains(raw)) continue;
                try seen.put(self.allocator, raw, {});
                const node = self.ast.getNode(idx);
                if (idx != source_owner and isLexicalValueBoundary(node.tag)) continue;
                if (idx != source_owner) switch (node.tag) {
                    // A method owns `this` in its parameters and body, but its
                    // computed key and decorators are evaluated outside it.
                    .method_definition => {
                        try stack.append(self.allocator, self.readNodeIdx(node.data.extra, ast_mod.MethodExtra.key));
                        try pushDecorators(self, &stack, node.data.extra, ast_mod.MethodExtra.deco_start, ast_mod.MethodExtra.deco_len);
                        continue;
                    },
                    // Class field initializers have class/instance `this`; a
                    // computed field key and decorators evaluate in the outer scope.
                    .property_definition, .accessor_property => {
                        try stack.append(self.allocator, self.readNodeIdx(node.data.extra, ast_mod.PropertyExtra.key));
                        try pushDecorators(self, &stack, node.data.extra, ast_mod.PropertyExtra.deco_start, ast_mod.PropertyExtra.deco_len);
                        continue;
                    },
                    .static_block => continue,
                    else => {},
                };

                switch (node.tag) {
                    .this_expression => captures.this_value = true,
                    .super_expression => captures.super_value = true,
                    .meta_property => if (node.data.none == 1) {
                        captures.new_target_value = true;
                    },
                    .identifier_reference => {
                        const raw_name = self.ast.identifierNameText(node);
                        var decode_buffer: [64]u8 = undefined;
                        const name = if (std.mem.indexOfScalar(u8, raw_name, '\\') != null)
                            Scanner.decodeIdentifierEscapesInto(raw_name, &decode_buffer) orelse raw_name
                        else
                            raw_name;
                        if (std.mem.eql(u8, name, "arguments")) captures.arguments_value = true;
                    },
                    else => {},
                }

                if (node.tag == .class_declaration or node.tag == .class_expression) {
                    try pushDecorators(self, &stack, node.data.extra, ast_mod.ClassExtra.deco_start, ast_mod.ClassExtra.deco_len);
                }

                var children = ast_walk.children(self.ast, node);
                while (children.next()) |child| try stack.append(self.allocator, child);
            }
            return captures;
        }

        /// Retention is intentional, but the private-lowering output contract
        /// still forbids raw private syntax for this target. Diagnose the exact
        /// retained subtree rather than weakening the codegen invariant.
        pub fn noteRetainedPrivateSyntax(self: *Transformer, root: NodeIndex) @import("failure.zig").Error!void {
            if (!self.options.unsupported.requiresPrivateDownlevel() or self.unsupported_arrow_private_scope_span != null) return;
            const live = try ast_walk.collectReachableNodeIndicesFrom(self.allocator, self.ast, root);
            defer self.allocator.free(live);
            for (live) |raw| {
                const node = self.ast.nodes.items[raw];
                if (node.tag != .private_identifier and node.tag != .private_field_expression) continue;
                self.unsupported_arrow_private_scope_span = if (node.span.end <= self.ast.source.len and node.span.end > node.span.start)
                    node.span
                else
                    self.ast.getNode(root).span;
                return;
            }
        }

        const WithCaptureWork = struct {
            node: NodeIndex,
            in_with: bool,
            arrow_scope: @import("../semantic/scope.zig").ScopeId,
        };

        fn arrowLexicalRoot(self: *Transformer, owner: NodeIndex) @import("../semantic/scope.zig").ScopeId {
            const params = self.readNodeIdx(self.ast.getNode(owner).data.extra, 0);
            return (if (!params.isNone()) self.outputOwnedScope(params) else null) orelse
                self.outputOwnedScope(owner) orelse .none;
        }

        fn argumentsCaptureNeeded(self: *Transformer, node: NodeIndex, arrow_scope: @import("../semantic/scope.zig").ScopeId) bool {
            if (!self.semantic_edit_enabled or arrow_scope.isNone()) return true;
            const id = self.getSymbolIdAt(node) orelse return true;
            const symbols = if (self.semantic_editor) |*editor| editor.symbols.items else self.symbols;
            const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
            var cursor = symbols[id].scope_id;
            while (!cursor.isNone()) {
                if (cursor == arrow_scope) return false;
                cursor = scopes[cursor.toIndex()].parent;
            }
            return true;
        }

        fn pushWithDecorators(self: *Transformer, stack: *std.ArrayList(WithCaptureWork), work: WithCaptureWork, extra: u32, start_slot: u32, len_slot: u32) @import("failure.zig").Error!void {
            const start = self.readU32(extra, start_slot);
            const len = self.readU32(extra, len_slot);
            for (self.ast.extra_data.items[start .. start + len]) |raw| {
                var child = work;
                child.node = @fromBackingInt(raw);
                try stack.append(self.allocator, child);
            }
        }

        /// Only captures evaluated in an arrow's inner with-body can have
        /// generated aliases intercepted. Its object expression, ordinary
        /// function bodies, and class-owned initializers use other contexts.
        pub fn lexicalCapturesInWith(self: *Transformer, source_owner: NodeIndex) @import("failure.zig").Error!LexicalCaptureInfo {
            if (self.outputOwnedScope(source_owner)) |scope| {
                const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
                if (scope.toIndex() < scopes.len and !scopes[scope.toIndex()].subtree_has_with) return .{};
            }
            // Property names may carry identifier_reference tags too. Reuse
            // the runtime-edge visitor so `object.arguments` is not a capture.
            const runtime_references = try @import("../semantic/reference_walk.zig").collectIdentifierReferences(self.allocator, self.ast, source_owner);
            defer self.allocator.free(runtime_references);
            var reference_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer reference_nodes.deinit(self.allocator);
            for (runtime_references) |reference| try reference_nodes.put(self.allocator, @backingInt(reference), {});
            var stack: std.ArrayList(WithCaptureWork) = .empty;
            defer stack.deinit(self.allocator);
            var seen: std.AutoHashMapUnmanaged(WithCaptureWork, void) = .empty;
            defer seen.deinit(self.allocator);
            var captures: LexicalCaptureInfo = .{};
            try stack.append(self.allocator, .{ .node = source_owner, .in_with = false, .arrow_scope = arrowLexicalRoot(self, source_owner) });
            while (stack.pop()) |entry| {
                const idx = entry.node;
                if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len or seen.contains(entry)) continue;
                try seen.put(self.allocator, entry, {});
                const node = self.ast.getNode(idx);
                if (idx != source_owner and isLexicalValueBoundary(node.tag)) continue;
                var work = entry;
                if (node.tag == .arrow_function_expression) work.arrow_scope = arrowLexicalRoot(self, idx);
                if (idx != source_owner) switch (node.tag) {
                    .method_definition, .property_definition, .accessor_property => {
                        work.node = self.readNodeIdx(node.data.extra, 0);
                        try stack.append(self.allocator, work);
                        const method = node.tag == .method_definition;
                        try pushWithDecorators(self, &stack, entry, node.data.extra, if (method) ast_mod.MethodExtra.deco_start else ast_mod.PropertyExtra.deco_start, if (method) ast_mod.MethodExtra.deco_len else ast_mod.PropertyExtra.deco_len);
                        continue;
                    },
                    .static_block => continue,
                    else => {},
                };
                if (node.tag == .with_statement) {
                    work.node = node.data.binary.left;
                    try stack.append(self.allocator, work);
                    work.node = node.data.binary.right;
                    work.in_with = true;
                    try stack.append(self.allocator, work);
                    continue;
                }
                if (work.in_with) switch (node.tag) {
                    .this_expression => captures.this_value = true,
                    .super_expression => captures.super_value = true,
                    .meta_property => if (node.data.none == 1) {
                        captures.new_target_value = true;
                    },
                    .identifier_reference => {
                        const raw_name = self.ast.identifierNameText(node);
                        var decode_buffer: [64]u8 = undefined;
                        const name = if (std.mem.indexOfScalar(u8, raw_name, '\\') != null)
                            Scanner.decodeIdentifierEscapesInto(raw_name, &decode_buffer) orelse raw_name
                        else
                            raw_name;
                        if (reference_nodes.contains(@backingInt(idx)) and std.mem.eql(u8, name, "arguments") and argumentsCaptureNeeded(self, idx, work.arrow_scope)) captures.arguments_value = true;
                    },
                    else => {},
                };
                if (node.tag == .class_declaration or node.tag == .class_expression)
                    try pushWithDecorators(self, &stack, work, node.data.extra, ast_mod.ClassExtra.deco_start, ast_mod.ClassExtra.deco_len);
                var children = ast_walk.children(self.ast, node);
                while (children.next()) |child| {
                    work.node = child;
                    try stack.append(self.allocator, work);
                }
            }
            return captures;
        }

        /// A direct eval argument that is not a statically written string can
        /// observe any generated lexical-capture binding in this arrow's
        /// closure. Preserve the arrow instead of guessing synthetic names.
        /// Scan through nested functions too: their eval calls can see aliases
        /// created by an enclosing lowered arrow.
        pub fn hasDynamicEvalArgument(self: *Transformer, root: NodeIndex) @import("failure.zig").Error!bool {
            if (root.isNone() or @backingInt(root) >= self.ast.nodes.items.len) return false;

            // The analyzer propagates direct-eval presence through ancestor
            // scopes, so most arrows can avoid a second AST walk. If ownership
            // is unavailable, scan and fail closed on malformed scope data.
            if (self.outputOwnedScope(root)) |scope_id| {
                const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
                if (scope_id.toIndex() >= scopes.len) return true;
                if (!scopes[scope_id.toIndex()].subtree_has_direct_eval) return false;
            }

            const reachable = try ast_walk.collectReachableNodeIndicesFrom(self.allocator, self.ast, root);
            defer self.allocator.free(reachable);
            const extras = self.ast.extra_data.items;
            for (reachable) |raw| {
                if (raw >= self.ast.nodes.items.len) return true;
                const node = self.ast.nodes.items[raw];
                if (node.tag != .call_expression) continue;
                const e = node.data.extra;
                if (e > extras.len or extras.len - e < 4) return true;
                if ((extras[e + 3] & ast_mod.CallFlags.optional_chain) != 0) continue;

                const callee_idx = self.ast.readExtraNode(e, 0);
                if (!isDirectEvalCallee(self.ast, callee_idx)) continue;

                const args_start = extras[e + 1];
                const args_len = extras[e + 2];
                if (args_len == 0) continue;
                if (args_start >= extras.len or args_len > extras.len - args_start) return true;
                const arg_raw = extras[args_start];
                if (arg_raw >= self.ast.nodes.items.len) return true;

                var arg_idx: NodeIndex = @fromBackingInt(@intCast(arg_raw));
                while (!arg_idx.isNone() and @backingInt(arg_idx) < self.ast.nodes.items.len) {
                    const arg = self.ast.getNode(arg_idx);
                    if (arg.tag == .parenthesized_expression or ast_mod.Node.Tag.isTransparentTypeWrapper(arg.tag)) {
                        arg_idx = arg.data.unary.operand;
                    } else {
                        if (arg.tag != .string_literal) return true;
                        break;
                    }
                }
            }
            return false;
        }

        /// Downleveling a class erases the method home-object context required
        /// by a preserved arrow's lexical `super`. Keep the whole class when a
        /// `with` body can make that preservation necessary.
        pub fn hasLexicalSuperArrow(self: *Transformer, root: NodeIndex) @import("failure.zig").Error!bool {
            return hasLexicalSuperArrowMode(self, root, false);
        }

        pub fn hasLexicalSuperArrowInWith(self: *Transformer, root: NodeIndex) @import("failure.zig").Error!bool {
            return hasLexicalSuperArrowMode(self, root, true);
        }

        fn hasLexicalSuperArrowMode(self: *Transformer, root: NodeIndex, inner_with_only: bool) @import("failure.zig").Error!bool {
            var stack: std.ArrayList(NodeIndex) = .empty;
            defer stack.deinit(self.allocator);
            var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer seen.deinit(self.allocator);
            try stack.append(self.allocator, root);

            while (stack.pop()) |idx| {
                if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) continue;
                const raw = @backingInt(idx);
                if (seen.contains(raw)) continue;
                try seen.put(self.allocator, raw, {});
                const node = self.ast.getNode(idx);
                if (idx != root and isLexicalValueBoundary(node.tag)) continue;

                if (node.tag == .arrow_function_expression) {
                    const captures = if (inner_with_only) try lexicalCapturesInWith(self, idx) else try lexicalCaptures(self, idx);
                    if (captures.super_value) return true;
                }
                if (node.tag == .class_declaration or node.tag == .class_expression) {
                    try pushDecorators(self, &stack, node.data.extra, ast_mod.ClassExtra.deco_start, ast_mod.ClassExtra.deco_len);
                } else if (node.tag == .method_definition) {
                    try pushDecorators(self, &stack, node.data.extra, ast_mod.MethodExtra.deco_start, ast_mod.MethodExtra.deco_len);
                } else if (node.tag == .property_definition or node.tag == .accessor_property) {
                    try pushDecorators(self, &stack, node.data.extra, ast_mod.PropertyExtra.deco_start, ast_mod.PropertyExtra.deco_len);
                }

                var children = ast_walk.children(self.ast, node);
                while (children.next()) |child| try stack.append(self.allocator, child);
            }
            return false;
        }

        /// arrow_function_expression → function_expression 변환.
        /// arrow body 안의 this → _this, arguments → _arguments 치환을 위해
        /// arrow_this_depth를 증가시킨 상태로 body를 방문한다.
        pub fn lowerArrowFunction(self: *Transformer, source_owner: NodeIndex, node: Node) Transformer.Error!NodeIndex {
            const e = node.data.extra;
            if (e + 2 >= self.ast.extra_data.items.len) return NodeIndex.none;

            const params_idx: NodeIndex = self.readNodeIdx(e, 0);
            const body_idx: NodeIndex = self.readNodeIdx(e, 1);
            const flags = self.readU32(e, ast_mod.ArrowExtra.flags);
            const arrow_has_lowered_params = es2015_params.ES2015Params(Transformer).hasDefaultOrRest(
                self,
                self.ast.functionParamsList(node),
            );
            const saved_native_parameter_list_retained = self.native_parameter_list_retained_for_dynamic_lookup;
            defer self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameter_list_retained;

            const native_capture = try enterNativeParameterArrow(self, source_owner, node.span);
            defer native_capture.leave(self);

            const saved_outermost_arrow = self.outermost_lowered_arrow_scope;
            if (self.arrow_this_depth == 0) self.outermost_lowered_arrow_scope = self.current_scope;
            defer self.outermost_lowered_arrow_scope = saved_outermost_arrow;
            const parameter_temp_start = self.temp_var_counter;
            const visited = blk: {
                // Defaults and body share the arrow's lexical this/arguments.
                self.arrow_this_depth += 1;
                defer self.arrow_this_depth -= 1;
                const parameter_visit = blk_params: {
                    if (self.options.unsupported.default_params and arrow_has_lowered_params) {
                        const parameter_environment = @import("parameter_environment.zig");
                        const params_dynamic_lookup = try parameter_environment.nodeHasDynamicLookup(self, params_idx);
                        const function_scope = self.outputOwnedScope(source_owner) orelse self.current_scope;
                        const body_dynamic_lookup = try parameter_environment.functionBodyHasDynamicLookup(self, function_scope, body_idx);
                        self.native_parameter_list_retained_for_dynamic_lookup =
                            params_dynamic_lookup or body_dynamic_lookup;
                    }
                    const retained = self.native_parameter_list_retained_for_dynamic_lookup;
                    const params = blk_list: {
                        const saved_parameter_scope = self.current_scope;
                        defer self.current_scope = saved_parameter_scope;
                        if (self.outputOwnedScope(params_idx)) |parameter_scope| self.current_scope = parameter_scope;
                        break :blk_list try arrowParamsToList(self, params_idx);
                    };
                    self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameter_list_retained;
                    break :blk_params .{ .params = params, .retained = retained };
                };
                self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameter_list_retained;
                const body_temps = self.temp_var_counter;
                const body = try self.visitBodyWorkletAware(body_idx);
                break :blk .{
                    .params = parameter_visit.params,
                    .body_temps = body_temps,
                    .body = body,
                    .native_params_retained = parameter_visit.retained,
                };
            };
            const param_list = visited.params;
            const body_temp_start = visited.body_temps;
            const new_body = visited.body;

            // expression body → { return expr; }
            var func_body = blk: {
                if (new_body.isNone()) break :blk new_body;
                const body_node = self.ast.getNode(new_body);
                if (body_node.tag != .block_statement and body_node.tag != .function_body) {
                    const ret = try self.ast.addNode(.{
                        .tag = .return_statement,
                        .span = node.span,
                        .data = .{ .unary = .{ .operand = new_body, .flags = 0 } },
                    });
                    const list = try self.ast.addNodeList(&.{ret});
                    break :blk try self.ast.addNode(.{
                        .tag = .block_statement,
                        .span = node.span,
                        .data = .{ .list = list },
                    });
                }
                break :blk new_body;
            };
            func_body = try self.hoistArrowBodyTemps(func_body, body_temp_start, node.span, source_owner);
            const after_parameter_temps = body_temp_start;
            self.native_parameter_list_retained_for_dynamic_lookup = visited.native_params_retained;
            func_body = try self.hoistOwnParameterTempsAndRestore(
                func_body,
                parameter_temp_start,
                after_parameter_temps,
                node.span,
            );
            self.native_parameter_list_retained_for_dynamic_lookup = saved_native_parameter_list_retained;

            // function_expression: extra = [name(0), params(1), body(2), flags(3), return_type(4)]
            const func_flags: u32 = if (flags & ast_mod.ArrowFlags.is_async != 0)
                ast_mod.FunctionFlags.is_async
            else
                0;

            const none = @backingInt(NodeIndex.none);
            const params_node = try self.ast.addFormalParameters(param_list, node.span);
            if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(params_idx, params_node);
            const new_extra = try self.ast.addExtras(&.{
                none, // name (anonymous)
                @backingInt(params_node),
                @backingInt(func_body),
                func_flags,
                none, // return_type
            });

            var result = try self.ast.addNode(.{
                .tag = .function_expression,
                .span = node.span,
                .data = .{ .extra = new_extra },
            });

            // Plugin dispatch: worklet 등 AST 플러그인 적용
            const is_auto_worklet = self.plugins.worklet.auto_next;
            if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(source_owner, result);
            if (try self.dispatchFunctionPlugins(result, .{
                .node_idx = result,
                .node_tag = .function_expression,
                .name = null,
                .body_idx = func_body,
                .params = param_list,
                // pre-visit body 사용: __initData.code는 ES5 헬퍼 없이 생성되어야 함.
                // Hermes UI runtime이 spread/rest를 네이티브 지원하므로 ES5 변환 불필요.
                // ES5 헬퍼(예: __toConsumableArray)는 worklet이 아닌 일반 함수라
                // UI thread에서 remote function으로 직렬화되어 동기 호출 불가.
                .original_params = param_list,
                .original_body_idx = body_idx,
                .flags = func_flags,
                .source_path = self.options.jsx_filename,
                .is_auto_worklet = is_auto_worklet,
            }, self.functionListInsertionScope(source_owner))) |replacement| {
                result = replacement;
            }

            return native_capture.wrap(self, source_owner, result, node.span);
        }

        /// arrow params (단일 NodeIndex) → function params (NodeList) 변환.
        /// lowerAsyncArrowToStateMachine 등에서 arrow를 function으로 변환할 때 사용.
        /// visitNode로 자식을 방문한다.
        pub fn arrowParamsToList(self: *Transformer, params_idx: NodeIndex) Transformer.Error!NodeList {
            return arrowParamsToListRaw(self, params_idx);
        }

        /// `formals` is the scope that declares the parameters. It is the function's own
        /// scope, or a separate one around the body when a parameter has a default.
        fn visitArrowParameter(self: *Transformer, idx: NodeIndex, formals: @import("../semantic/scope.zig").ScopeId) Transformer.Error!NodeIndex {
            const node = self.ast.getNode(idx);
            // Cover grammar uses assignment-target leaves for actual arrow
            // formals. Publish their binding role before emitting an ordinary
            // function; they must not become synthetic value references.
            if (node.tag == .assignment_target_identifier or node.tag == .identifier_reference) {
                const binding = try self.makeUserBinding(node.data.string_ref, idx);
                if (self.semantic_edit_enabled) {
                    const sid = self.getSymbolIdAt(idx) orelse return giveUp(self, "arrow formal lost its source SID", .{});
                    const symbols = if (self.semantic_editor) |*editor| editor.symbols.items else self.symbols;
                    if (sid >= symbols.len or symbols[sid].kind != .parameter or symbols[sid].scope_id != formals)
                        return giveUp(self, "arrow formal has no exact parameter environment", .{});
                    const owner_scope = symbols[sid].scope_id;
                    // The public rebind operation initializes a lazy editor
                    // while preserving the already selected source identity.
                    try self.rebindOutputBinding(binding, sid);
                    const editor = &self.semantic_editor.?;
                    editor.ensureDeclarationAtNode(@fromBackingInt(sid), owner_scope, binding) catch return giveUp(self, "arrow formal declaration handoff failed", .{});
                }
                return self.visitParameterNode(binding);
            }
            if (node.tag != .assignment_expression or node.data.binary.flags != @backingInt(@import("../lexer/token.zig").Kind.eq))
                return self.visitParameterNode(idx);
            // Cover-grammar defaults need their parameter role before visiting
            // the initializer, including its NamedEvaluation context.
            const pattern = try self.ast.addNode(.{ .tag = .assignment_pattern, .span = node.span, .data = .{ .binary = .{ .left = node.data.binary.left, .right = node.data.binary.right, .flags = 0 } } });
            return self.visitParameterNode(pattern);
        }

        fn visitArrowParameterList(self: *Transformer, list: NodeList, formals: @import("../semantic/scope.zig").ScopeId) Transformer.Error!NodeList {
            const top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(top);
            var index: u32 = 0;
            while (index < list.len) : (index += 1) {
                const parameter: NodeIndex = @fromBackingInt(self.ast.extra_data.items[list.start + index]);
                try self.scratch.append(self.allocator, try visitArrowParameter(self, parameter, formals));
            }
            return self.ast.addNodeList(self.scratch.items[top..]);
        }

        fn arrowParamsToListRaw(self: *Transformer, params_idx: NodeIndex) Transformer.Error!NodeList {
            if (params_idx.isNone()) return self.ast.addNodeList(&.{});
            const params_node = self.ast.getNode(params_idx);
            const formals = self.outputOwnedScope(params_idx) orelse self.current_scope;
            return switch (params_node.tag) {
                .formal_parameters => visitArrowParameterList(self, params_node.data.list, formals),
                .parenthesized_expression => blk: {
                    const inner_idx = params_node.data.unary.operand;
                    if (inner_idx.isNone()) break :blk try self.ast.addNodeList(&.{});
                    const inner = self.ast.getNode(inner_idx);
                    if (inner.tag == .sequence_expression) {
                        break :blk try visitArrowParameterList(self, inner.data.list, formals);
                    }
                    const new_param = try visitArrowParameter(self, inner_idx, formals);
                    break :blk try self.ast.addNodeList(if (!new_param.isNone()) &.{new_param} else &.{});
                },
                else => blk: {
                    const new_param = try visitArrowParameter(self, params_idx, formals);
                    break :blk try self.ast.addNodeList(if (!new_param.isNone()) &.{new_param} else &.{});
                },
            };
        }
    };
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

fn pushDecorators(self: anytype, stack: *std.ArrayList(NodeIndex), extra: u32, start_offset: u32, len_offset: u32) @import("failure.zig").Error!void {
    const list = ast_mod.NodeList{
        .start = self.readU32(extra, start_offset),
        .len = self.readU32(extra, len_offset),
    };
    if (list.start > self.ast.extra_data.items.len or list.len > self.ast.extra_data.items.len - list.start) return;
    var decorators = self.ast.iterateExtraList(list);
    while (decorators.next()) |decorator| try stack.append(self.allocator, decorator);
}

fn isLexicalValueBoundary(tag: Tag) bool {
    return switch (tag) {
        .function_declaration,
        .function_expression,
        .function,
        => true,
        else => false,
    };
}

fn findLexicalParameterCaptureNode(
    self: anytype,
    root: NodeIndex,
    comptime kind: enum { this_value, new_target_value, arguments_value },
) @import("failure.zig").Error!?NodeIndex {
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(self.allocator);
    try stack.append(self.allocator, root);
    while (stack.pop()) |idx| {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) continue;
        const raw = @backingInt(idx);
        if (seen.contains(raw)) continue;
        try seen.put(self.allocator, raw, {});
        const node = self.ast.getNode(idx);
        switch (kind) {
            // `super.x` reads the property for the current `this`.
            .this_value => if (node.tag == .this_expression or node.tag == .super_expression) return idx,
            .new_target_value => if (node.tag == .meta_property and node.data.none == 1) return idx,
            .arguments_value => if (node.tag == .identifier_reference and readsNativeArguments(self, idx)) return idx,
        }
        if (idx != root and isLexicalValueBoundary(node.tag)) continue;
        if (idx != root) switch (node.tag) {
            .method_definition => {
                try stack.append(self.allocator, self.readNodeIdx(node.data.extra, ast_mod.MethodExtra.key));
                try pushDecorators(self, &stack, node.data.extra, ast_mod.MethodExtra.deco_start, ast_mod.MethodExtra.deco_len);
                continue;
            },
            .property_definition, .accessor_property => {
                try stack.append(self.allocator, self.readNodeIdx(node.data.extra, ast_mod.PropertyExtra.key));
                try pushDecorators(self, &stack, node.data.extra, ast_mod.PropertyExtra.deco_start, ast_mod.PropertyExtra.deco_len);
                continue;
            },
            .static_block => continue,
            else => {},
        };
        if (node.tag == .class_declaration or node.tag == .class_expression)
            try pushDecorators(self, &stack, node.data.extra, ast_mod.ClassExtra.deco_start, ast_mod.ClassExtra.deco_len);
        var children = ast_walk.children(self.ast, node);
        while (children.next()) |child| try stack.append(self.allocator, child);
    }
    return null;
}

fn readsNativeArguments(self: anytype, idx: NodeIndex) bool {
    const id = self.getSymbolIdAt(idx) orelse return false;
    const symbols = if (self.semantic_editor) |*editor| editor.symbols.items else self.symbols;
    return id < symbols.len and symbols[id].synthetic_kind == .implicit_arguments;
}

fn isDirectDefaultArrow(self: anytype, source_owner: NodeIndex) bool {
    if (self.native_parameter_default_root.isNone()) return false;
    var root = self.native_parameter_default_root;
    while (!root.isNone() and self.ast.getNode(root).tag == .parenthesized_expression) {
        root = self.ast.getNode(root).data.unary.operand;
    }
    return root == source_owner;
}

/// The capture state of one arrow in a native parameter default. Such a default
/// cannot see the function body, so the arrow receives `this`, `new.target` and
/// `arguments` through a function called in the default itself.
pub const NativeParameterArrow = struct {
    plan: ?NativeParameterArrowPlan,
    parent_target: ?es_helpers.TempIdentityCapture,
    parent_this: ?es_helpers.NativeParameterThisCapture,
    parent_arguments: ?es_helpers.TempIdentityCapture,

    pub fn leave(state: *const NativeParameterArrow, self: anytype) void {
        self.native_parameter_arrow_capture = state.parent_target;
        self.native_parameter_arrow_this_capture = state.parent_this;
        self.native_parameter_arrow_arguments_capture = state.parent_arguments;
    }

    pub fn wrap(state: *const NativeParameterArrow, self: anytype, source_owner: NodeIndex, lowered_arrow: NodeIndex, span: @import("../lexer/token.zig").Span) !NodeIndex {
        const plan = state.plan orelse return lowered_arrow;
        return wrapNativeParameterArrow(self, source_owner, lowered_arrow, span, plan, state.parent_target, state.parent_this, state.parent_arguments);
    }
};

pub fn enterNativeParameterArrow(self: anytype, source_owner: NodeIndex, span: @import("../lexer/token.zig").Span) !NativeParameterArrow {
    var state: NativeParameterArrow = .{
        .plan = null,
        .parent_target = self.native_parameter_arrow_capture,
        .parent_this = self.native_parameter_arrow_this_capture,
        .parent_arguments = self.native_parameter_arrow_arguments_capture,
    };
    if (!self.options.unsupported.arrow or
        (self.options.unsupported.default_params and !self.native_parameter_list_retained_for_dynamic_lookup) or
        self.capture_frame == 0 or self.native_parameter_initializer_frame != self.capture_frame) return state;
    const target_node = try findLexicalParameterCaptureNode(self, source_owner, .new_target_value);
    const target_span = if (target_node) |target| self.ast.getNode(target).span else null;
    var this_source = if (self.native_parameter_this_snapshot_allowed and !self.super_call_this_alias)
        (try findLexicalParameterCaptureNode(self, source_owner, .this_value)) orelse NodeIndex.none
    else
        NodeIndex.none;
    if (!this_source.isNone() and self.ast.getNode(this_source).tag == .super_expression)
        this_source = try self.ast.addNode(.{ .tag = .this_expression, .span = self.ast.getNode(this_source).span, .data = .{ .none = 0 } });
    const arguments_source = (try findLexicalParameterCaptureNode(self, source_owner, .arguments_value)) orelse NodeIndex.none;
    if (target_span != null or !this_source.isNone() or !arguments_source.isNone()) {
        state.plan = try prepareNativeParameterArrow(self, source_owner, span, target_span, this_source, arguments_source);
        if (self.native_parameter_property_capture_context) |*context| {
            if (context.source == source_owner) context.capture_created = true;
        }
    }
    self.native_parameter_arrow_capture = if (state.plan) |plan| plan.capture else null;
    self.native_parameter_arrow_this_capture = if (state.plan) |plan| if (plan.this_capture) |identity| .{ .identity = identity, .frame = self.capture_frame, .needs_this_before = self.needs_this_var } else null else null;
    self.native_parameter_arrow_arguments_capture = if (state.plan) |plan| plan.arguments_capture else null;
    return state;
}

const NativeParameterArrowPlan = struct {
    wrapper: NodeIndex,
    extra: u32,
    callsite_scope: @import("../semantic/scope.zig").ScopeId,
    target_span: ?@import("../lexer/token.zig").Span,
    this_source: NodeIndex,
    arguments_source: NodeIndex,
    capture: ?es_helpers.TempIdentityCapture,
    this_capture: ?es_helpers.TempIdentityCapture,
    arguments_capture: ?es_helpers.TempIdentityCapture,
};

fn prepareNativeParameterArrow(self: anytype, source_owner: NodeIndex, span: @import("../lexer/token.zig").Span, target_span: ?@import("../lexer/token.zig").Span, this_source: NodeIndex, arguments_source: NodeIndex) !NativeParameterArrowPlan {
    const arrow_scope = self.outputOwnedScope(source_owner) orelse self.current_scope;
    const source = self.ast.getNode(source_owner);
    const source_parameters = self.ast.readExtraNode(source.data.extra, 0);
    const parameter_scope = self.outputOwnedScope(source_parameters) orelse arrow_scope;
    const lexical_root = if (parameter_scope != arrow_scope) parameter_scope else arrow_scope;
    const callsite_scope = self.outputScopeParent(lexical_root);
    const names = [_][]const u8{ "_this", "_newTarget", "_arguments" };
    const kinds = [_]@import("../semantic/symbol.zig").SyntheticKind{ .this_capture_binding, .new_target_capture_binding, .arguments_capture_binding };
    const present = [_]bool{ !this_source.isNone(), target_span != null, !arguments_source.isNone() };
    var output_names: [names.len]es_helpers.ScopedSyntheticOutputName = undefined;
    var bindings: [names.len]NodeIndex = @splat(.none);
    var parameter_nodes: [names.len]NodeIndex = undefined;
    var parameter_count: usize = 0;
    for (names, 0..) |name, i| {
        if (!present[i]) continue;
        output_names[i] = if (self.semantic_edit_enabled)
            try es_helpers.resolveScopedSyntheticOutputNameWithGraph(self, name, arrow_scope)
        else
            .{ .name = try es_helpers.resolveSyntheticName(self, name), .late = false };
        bindings[i] = try es_helpers.makeExactSyntheticBinding(self, output_names[i].name);
        parameter_nodes[parameter_count] = bindings[i];
        parameter_count += 1;
    }
    const parameters = try self.ast.addFormalParameters(try self.ast.addNodeList(parameter_nodes[0..parameter_count]), span);
    const empty_body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = try self.ast.addNodeList(&.{}) } });
    const extra = try self.ast.addExtras(&.{ @backingInt(NodeIndex.none), @backingInt(parameters), @backingInt(empty_body), 0, @backingInt(NodeIndex.none) });
    const wrapper = try self.ast.addNode(.{ .tag = .function_expression, .span = span, .data = .{ .extra = extra } });
    const wrapper_scope = try self.addGeneratedFunctionScope(callsite_scope, wrapper);
    try self.reparentGeneratedScope(lexical_root, wrapper_scope);
    var identities: [names.len]?es_helpers.TempIdentityCapture = @splat(null);
    for (names, 0..) |name, i| {
        if (!present[i]) continue;
        const symbol = try self.declareSyntheticInScope(bindings[i], span, .parameter, wrapper_scope);
        if (output_names[i].late) {
            es_helpers.markScopedLateSyntheticSymbol(self, symbol orelse return giveUp(self, "native parameter capture has no SymbolId", .{}), arrow_scope, kinds[i], name);
        }
        identities[i] = .{ .span = self.ast.getNode(bindings[i]).data.string_ref, .symbol_id = symbol, .owner_scope = wrapper_scope };
    }
    if (self.semantic_edit_enabled) {
        const editor = &self.semantic_editor.?;
        editor.scopes.items[wrapper_scope.toIndex()].subtree_has_direct_eval = editor.scopes.items[lexical_root.toIndex()].subtree_has_direct_eval;
        editor.scopes.items[wrapper_scope.toIndex()].subtree_has_with = editor.scopes.items[lexical_root.toIndex()].subtree_has_with;
    }
    return .{ .wrapper = wrapper, .extra = extra, .callsite_scope = callsite_scope, .target_span = target_span, .this_source = this_source, .arguments_source = arguments_source, .capture = identities[1], .this_capture = identities[0], .arguments_capture = identities[2] };
}

fn wrapNativeParameterArrow(self: anytype, source_owner: NodeIndex, lowered_arrow: NodeIndex, span: @import("../lexer/token.zig").Span, plan: NativeParameterArrowPlan, parent_capture: ?es_helpers.TempIdentityCapture, parent_this_capture: ?es_helpers.NativeParameterThisCapture, parent_arguments_capture: ?es_helpers.TempIdentityCapture) !NodeIndex {
    var return_value = lowered_arrow;
    if (isDirectDefaultArrow(self, source_owner)) {
        if (self.native_parameter_name_hint) |inferred_name| {
            const key = if (std.mem.eql(u8, inferred_name, "__proto__")) blk: {
                const text = try es_helpers.buildStringNode(self, "\"__proto__\"", span);
                break :blk try self.ast.addNode(.{ .tag = .computed_property_key, .span = span, .data = .{ .unary = .{ .operand = text, .flags = 0 } } });
            } else try es_helpers.makePropertyName(self, inferred_name);
            const property = try self.ast.addNode(.{ .tag = .object_property, .span = span, .data = .{ .binary = .{ .left = key, .right = lowered_arrow, .flags = 0 } } });
            const object = try self.ast.addNode(.{ .tag = .object_expression, .span = span, .data = .{ .list = try self.ast.addNodeList(&.{property}) } });
            return_value = try es_helpers.makeStaticMember(self, object, try es_helpers.makePropertyName(self, inferred_name), span);
        }
    }
    const return_stmt = try self.ast.addNode(.{ .tag = .return_statement, .span = span, .data = .{ .unary = .{ .operand = return_value, .flags = 0 } } });
    const body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = try self.ast.addNodeList(&.{return_stmt}) } });
    self.ast.extra_data.items[plan.extra + 2] = @backingInt(body);
    try self.remapCopiedScopeOwner(source_owner, lowered_arrow);
    const saved_scope = self.current_scope;
    self.current_scope = plan.callsite_scope;
    defer self.current_scope = saved_scope;
    var values: [3]NodeIndex = undefined;
    var value_count: usize = 0;
    if (plan.this_capture != null) {
        const lexical_parent = if (parent_this_capture) |parent|
            if (parent.frame == self.capture_frame) parent else null
        else
            null;
        const saved_capture = self.native_parameter_arrow_this_capture;
        self.native_parameter_arrow_this_capture = lexical_parent;
        defer self.native_parameter_arrow_this_capture = saved_capture;
        values[value_count] = if (lexical_parent) |parent| blk: {
            var use = parent.identity;
            use.reference_scope = plan.callsite_scope;
            break :blk try es_helpers.makeTempRefFromIdentity(self, use, span, .{ .read = true });
        } else try self.visitNode(plan.this_source);
        value_count += 1;
    }
    if (plan.capture != null) {
        values[value_count] = if (parent_capture) |parent| blk: {
            var use = parent;
            use.reference_scope = plan.callsite_scope;
            break :blk try es_helpers.makeTempRefFromIdentity(self, use, span, .{ .read = true });
        } else blk: {
            if (self.options.unsupported.new_target and (self.isClassLowered() or self.new_target_ctx != .constructor))
                break :blk try self.lowerNewTarget(span);
            break :blk try self.ast.addNode(.{ .tag = .meta_property, .span = plan.target_span.?, .data = .{ .none = 1 } });
        };
        value_count += 1;
    }
    if (plan.arguments_capture != null) {
        values[value_count] = if (parent_arguments_capture) |parent| blk: {
            var use = parent;
            use.reference_scope = plan.callsite_scope;
            break :blk try es_helpers.makeTempRefFromIdentity(self, use, span, .{ .read = true });
        } else try self.makeUserRefNamedAtScope("arguments", plan.arguments_source, plan.callsite_scope);
        value_count += 1;
    }
    return es_helpers.makeCallExpr(self, plan.wrapper, values[0..value_count], span);
}

test "ES2015 arrow module compiles" {
    _ = ES2015Arrow;
}
