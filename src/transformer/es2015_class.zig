//! ES2015 다운레벨링: class → function + prototype
//!
//! --target < es2015 일 때 활성화.
//!
//! class Foo { constructor(x) { this.x = x; } method() {} }
//! → function Foo(x) { this.x = x; }
//!   __classMethods(Foo.prototype, { method: function() {} });
//!
//! static method() {} → __classMethods(Foo, { method: function() {} });
//!
//! extends/super:
//!   class Child extends Parent { constructor(x) { super(x); } }
//!   → function Child(x) { Parent.call(this, x); }
//!     __extends(Child, Parent);
//!
//!   super.method() → Parent.prototype.method.call(this)
//!
//! getter/setter:
//!   get prop() {} / set prop(v) {}
//!   → __classMethods(Foo.prototype, { get prop() {}, set prop(v) {} })
//!
//! 제한사항:
//!   - class expression: 미지원 (declaration만)
//!   - static blocks: 무시 (ES2022 변환이 먼저 처리)
//!
//! 스펙:
//! - https://tc39.es/ecma262/#sec-class-definitions (ES2015)
//!
//! 참고:
//! - SWC: crates/swc_ecma_compat_es2015/src/classes/ (~1620줄)
//! - esbuild: pkg/js_parser/js_parser_lower_class.go (~2578줄)

const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const lost = @import("failure.zig").lost;
const ast_mod = @import("../parser/ast.zig");
const ast_walk = @import("../parser/ast_walk.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const NodeList = ast_mod.NodeList;
const token_mod = @import("../lexer/token.zig");
const Span = token_mod.Span;
const es_helpers = @import("es_helpers.zig");
const es2015_params = @import("es2015_params.zig");
const class_constructors = @import("es2015_class/constructors.zig");
const class_methods = @import("es2015_class/methods.zig");
const class_members = @import("es2015_class/members.zig");
const class_private_fields = @import("es2015_class/private_fields.zig");
const class_super_props = @import("es2015_class/super_props.zig");
// #1752: 공용 helper 이름 모듈 (transformer → bundler 역의존 회피).

const MethodExtra = ast_mod.MethodExtra;
const PropertyExtra = ast_mod.PropertyExtra;

pub fn ES2015Class(comptime Transformer: type) type {
    return struct {
        const ClassSuperParameterName = struct {
            name: []const u8,
            late: bool,
        };

        fn classSuperParameterName(self: *Transformer, output_scope: @import("../semantic/scope.zig").ScopeId) Transformer.Error!ClassSuperParameterName {
            const late = es_helpers.canUseLateStandaloneOutputName(self, output_scope) or
                es_helpers.canUseLateGraphOutputName(self, output_scope);
            const name = if (late)
                try es_helpers.deferSyntheticOutputName(self, "_super")
            else
                try es_helpers.resolveSyntheticNameAvoidingDynamicEval(self, "_super", output_scope);
            return .{ .name = name, .late = late };
        }

        fn markLateClassSuperParameter(self: *Transformer, symbol_id: @import("../semantic/symbol.zig").SymbolId) void {
            const editor = if (self.semantic_editor) |*existing| existing else return lost(self, {}, "late class super parameter has no semantic editor", .{});
            const raw = @backingInt(symbol_id);
            if (raw >= editor.symbols.items.len) return lost(self, {}, "late class super parameter has an invalid SymbolId", .{});
            const symbol = &editor.symbols.items[raw];
            symbol.synthetic_kind = .class_super_parameter;
            if (self.options.emit_runtime_helper_imports) symbol.output_name_hint = "_super";
        }

        /// A source class-name use is identified by its inner SymbolId. The
        /// descriptor is private to the emitted class wrapper and makes every
        /// assignment form use JavaScript's ordinary getter/setter sequencing.
        pub fn classSelfAccess(self: *Transformer, idx: NodeIndex) Transformer.Error!?NodeIndex {
            const id = self.getSymbolIdAt(idx) orelse return null;
            var cursor = self.active_class_self_write_target;
            while (cursor) |target| : (cursor = target.previous) {
                if (target.inner_id != id) continue;
                const base = try es_helpers.makeExactSyntheticRef(self, target.target_name);
                if (self.semantic_edit_enabled)
                    try self.addSyntheticRefInScope(base, target.target_id, self.current_scope, .{ .read = true });
                const key = try es_helpers.makePropertyName(self, "value");
                return try es_helpers.makeStaticMember(self, base, key, self.ast.getNode(idx).span);
            }
            return null;
        }

        fn hasClassSelfWrite(self: *Transformer, inner: ?u32) Transformer.Error!bool {
            const id = inner orelse return false;
            if (!self.class_self_written_symbols_built) {
                for (self.references) |ref| {
                    if (ref.flags.write and ref.isValueUse())
                        try self.class_self_written_symbols.put(self.allocator, @backingInt(ref.symbol_id), {});
                }
                self.class_self_written_symbols_built = true;
            }
            return self.class_self_written_symbols.contains(id);
        }

        fn beginClassSelfWrite(self: *Transformer, inner: ?u32, scope: @import("../semantic/scope.zig").ScopeId, context: *Transformer.ClassSelfWriteTarget, span: Span) Transformer.Error!?NodeIndex {
            if (!(try hasClassSelfWrite(self, inner))) return null;
            const output_name = try es_helpers.resolveScopedSyntheticOutputName(self, "_classSelfWrite", scope);
            const binding = try es_helpers.makeExactSyntheticBinding(self, output_name.name);
            const target_id = try self.declareSyntheticInScope(binding, span, .variable_var, scope);
            if (output_name.late) {
                es_helpers.markStandaloneLateSyntheticSymbol(self, target_id orelse return giveUp(self, "late class-self write target has no SymbolId", .{}), .class_self_write_binding);
            }
            context.* = .{ .inner_id = inner.?, .target_name = output_name.name, .target_id = target_id, .previous = self.active_class_self_write_target };
            self.active_class_self_write_target = context;
            return binding;
        }

        fn emitClassSelfWriteTarget(self: *Transformer, binding: NodeIndex, storage_binding: NodeIndex, scope: @import("../semantic/scope.zig").ScopeId, span: Span) Transformer.Error!NodeIndex {
            const storage_name = self.ast.getNode(storage_binding).data.string_ref;
            const storage_ref = try es_helpers.makeIdentifierRefFromSpan(self, storage_name);
            const read = try self.ast.addNode(.{ .tag = .return_statement, .span = span, .data = .{ .unary = .{ .operand = storage_ref, .flags = 0 } } });
            const getter_scope = if (self.semantic_edit_enabled) try self.reserveGeneratedFunctionScope(scope) else scope;
            const getter_body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = try self.ast.addNodeList(&.{read}) } });
            const getter_params = try self.ast.addFormalParameters(try self.ast.addNodeList(&.{}), span);
            const getter_key = try es_helpers.makePropertyName(self, "value");
            const getter_extra = try self.ast.addExtras(&.{ @backingInt(getter_key), @backingInt(getter_params), @backingInt(getter_body), ast_mod.MethodFlags.is_getter, 0, 0 });
            const getter = try self.ast.addNode(.{ .tag = .method_definition, .span = span, .data = .{ .extra = getter_extra } });
            if (self.semantic_edit_enabled) try self.bindReservedFunctionOwner(getter_scope, getter);
            if (self.semantic_edit_enabled) {
                const storage_raw = self.getSymbolIdAt(storage_binding) orelse return giveUp(self, "class self storage has no SymbolId", .{});
                try self.addSyntheticRefInScope(storage_ref, @fromBackingInt(@intCast(storage_raw)), getter_scope, .{ .read = true });
            } else try self.propagateSymbolId(storage_binding, storage_ref);
            // A named function expression has an immutable self binding. An
            // assignment to that binding in strict code raises the intrinsic
            // TypeError even when user code shadows the global TypeError.
            const accessor_scope = if (self.semantic_edit_enabled) try self.reserveGeneratedFunctionScope(scope) else scope;
            // As with a parsed named function expression, the immutable name
            // belongs to a separate environment immediately outside the body.
            const name_scope = if (self.semantic_edit_enabled) try self.reserveGeneratedNameScope(accessor_scope) else accessor_scope;
            const setter_scope = if (self.semantic_edit_enabled) try self.reserveGeneratedFunctionScope(name_scope) else name_scope;
            const setter_output_name = try es_helpers.resolveScopedSyntheticOutputName(self, "_classSelfReadonly", name_scope);
            const setter_binding = try es_helpers.makeExactSyntheticBinding(self, setter_output_name.name);
            const setter_ref = try es_helpers.makeExactSyntheticRef(self, setter_output_name.name);
            const setter_id = if (self.semantic_edit_enabled)
                try self.declareSyntheticInScope(setter_binding, span, .function_decl, name_scope)
            else
                null;
            if (setter_output_name.late) {
                es_helpers.markStandaloneLateSyntheticSymbol(self, setter_id orelse return giveUp(self, "late class-self readonly binding has no SymbolId", .{}), .class_self_write_binding);
            }
            if (self.semantic_edit_enabled)
                try self.addSyntheticRefInScope(setter_ref, setter_id, setter_scope, .{ .write = true });
            const zero = try es_helpers.makeNumericLiteral(self, 0);
            const assignment = try self.ast.addNode(.{ .tag = .assignment_expression, .span = span, .data = .{ .binary = .{ .left = setter_ref, .right = zero, .flags = @backingInt(token_mod.Kind.eq) } } });
            const directive_span = try self.ast.addString("\"use strict\"");
            const directive = try self.ast.addNode(.{ .tag = .directive, .span = directive_span, .data = .{ .none = 0 } });
            const body_stmt = try es_helpers.makeExprStmt(self, assignment, span);
            const setter_body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = try self.ast.addNodeList(&.{ directive, body_stmt }) } });
            const setter_params = try self.ast.addFormalParameters(try self.ast.addNodeList(&.{}), span);
            const setter_extra = try self.ast.addExtras(&.{ @backingInt(setter_binding), @backingInt(setter_params), @backingInt(setter_body), 0, @backingInt(NodeIndex.none) });
            const thrower = try self.ast.addNode(.{ .tag = .function_expression, .span = span, .data = .{ .extra = setter_extra } });
            if (self.semantic_edit_enabled) try self.bindReservedFunctionOwner(setter_scope, thrower);
            const call_thrower = try es_helpers.makeCallExpr(self, thrower, &.{}, span);
            const accessor_body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = try self.ast.addNodeList(&.{try es_helpers.makeExprStmt(self, call_thrower, span)}) } });
            const setter_param_output_name = try es_helpers.resolveScopedSyntheticOutputName(self, "_ignoredClassSelfWrite", accessor_scope);
            const setter_param = try es_helpers.makeExactSyntheticBinding(self, setter_param_output_name.name);
            const accessor_params = try self.ast.addFormalParameters(try self.ast.addNodeList(&.{setter_param}), span);
            const setter_param_id = if (self.semantic_edit_enabled)
                try self.declareSyntheticInScope(setter_param, span, .parameter, accessor_scope)
            else
                null;
            if (setter_param_output_name.late) {
                es_helpers.markStandaloneLateSyntheticSymbol(self, setter_param_id orelse return giveUp(self, "late class-self setter parameter has no SymbolId", .{}), .class_self_write_binding);
            }
            const accessor_key = try es_helpers.makePropertyName(self, "value");
            const accessor_extra = try self.ast.addExtras(&.{ @backingInt(accessor_key), @backingInt(accessor_params), @backingInt(accessor_body), ast_mod.MethodFlags.is_setter, 0, 0 });
            const setter = try self.ast.addNode(.{ .tag = .method_definition, .span = span, .data = .{ .extra = accessor_extra } });
            if (self.semantic_edit_enabled) try self.bindReservedFunctionOwner(accessor_scope, setter);
            const init = try self.ast.addNode(.{ .tag = .object_expression, .span = span, .data = .{ .list = try self.ast.addNodeList(&.{ getter, setter }) } });
            return es_helpers.makeVarDeclaration(self, &.{try es_helpers.makeDeclarator(self, binding, init, span)}, .@"var", span);
        }
        /// Class decorators and computed-key prehoisting may copy a source
        /// constructor. A Stage 3 initializer may instead synthesize one.
        /// Only the former has an analyzed function scope to preserve.
        fn originalConstructorOwner(self: *Transformer, ctor: ?NodeIndex) ?NodeIndex {
            const idx = ctor orelse return null;
            if (!self.semantic_edit_enabled) return idx;
            const raw = @backingInt(idx);
            const original: NodeIndex = @fromBackingInt(@intCast(self.scope_owner_origins.get(raw) orelse raw));
            if (self.outputOwnedScope(original) != null) return original;
            if (raw < self.parser_node_count)
                return lost(self, @as(?NodeIndex, null), "source ES5 constructor lost its scope owner", .{});
            return null;
        }

        /// An emitted class-call check runs at the top of the constructor.
        /// `"use strict"` is a syntax error in a function whose parameters have defaults or patterns.
        /// A constructor that keeps such parameters gets the directive from a function around it.
        fn constructorKeepsParameters(self: *const Transformer, ctor: ?NodeIndex) bool {
            if (self.options.unsupported.default_params) return false;
            const params = self.ast.functionParamsList(self.ast.getNode(ctor orelse return false));
            return es2015_params.ES2015Params(Transformer).hasDefaultOrRest(self, params);
        }

        /// Inspect exact source binding IDs to decide whether its class-name
        /// spelling may be shadowed. Text only detects the collision; it never
        /// supplies a SymbolId. Scanning the constructor subtree is
        /// conservative for a nested binding with the same spelling.
        fn constructorShadowsClassSelf(self: *Transformer, ctor: ?NodeIndex, name_span: Span, inner: u32) Transformer.Error!bool {
            const owner = originalConstructorOwner(self, ctor) orelse return false;
            const Scan = struct {
                transformer: *Transformer,
                inner: u32,
                name: []const u8,
                found: bool = false,

                fn visit(scan: *@This(), idx: NodeIndex, node: Node) ast_walk.WalkAction {
                    if (node.tag != .binding_identifier) return .descend;
                    const id = scan.transformer.getSymbolIdAt(idx) orelse return .descend;
                    if (id == scan.inner) return .descend;
                    if (!std.mem.eql(u8, scan.transformer.ast.getText(node.data.string_ref), scan.name)) return .descend;
                    scan.found = true;
                    return .stop;
                }
            };
            var scan = Scan{ .transformer = self, .inner = inner, .name = self.ast.getText(name_span) };
            try ast_walk.walkPreorderIterative(self.allocator, self.ast, owner, &scan, Scan.visit);
            return scan.found;
        }

        /// class_declaration을 function + prototype assignment로 변환.
        ///
        /// class: extra = [name, super, body, type_params, impl_start, impl_len, deco_start, deco_len]
        /// 반환: function_declaration. 나머지 prototype assignment는 pending_nodes에 추가.
        fn captureClassHeritage(self: *Transformer, owner: NodeIndex, class_scope: ScopeId, heritage: NodeIndex, parent: ScopeId) ?@import("../semantic/source_external_origin.zig").ClassHeritageTransfer {
            if (!self.semantic_edit_enabled or heritage.isNone() or self.getSymbolIdAt(heritage) != null or self.ast.getNode(heritage).tag != .identifier_reference) return null;
            const captured = (if (@backingInt(owner) < self.parser_node_count)
                @import("../semantic/scope_frame_history.zig").Owner.capture(self.ast, owner) catch return null
            else if (sourceHeritage(self, class_scope)) |source| source.owner else null) orelse return null;
            const epoch: u32 = if (self.semantic_editor) |*editor| editor.scope_history.epoch() else @intCast(self.scope_history.events.len);
            return .{ .owner = captured, .class_scope = class_scope, .heritage = heritage, .evaluation_scope = parent, .capture_epoch = epoch };
        }

        /// The class of the source that `class_scope` belongs to. What is lowered can be a copy of it:
        /// `const X = class extends Map {}` becomes a class with the name `X` first.
        fn sourceHeritage(self: *const Transformer, class_scope: ScopeId) ?struct { owner: @import("../semantic/scope_frame_history.zig").Owner, heritage: NodeIndex } {
            const owners = if (self.semantic_editor) |*editor| editor.scope_history.source_owners else self.scope_history.source_owners;
            var known: ?usize = null;
            for (owners, 0..) |binding, at| {
                if (binding.scope != class_scope or binding.edges.heritage.isNone() or
                    (binding.owner.tag != .class_declaration and binding.owner.tag != .class_expression)) continue;
                if (known != null) {
                    lost(self, {}, "class heritage expression has duplicate initial owners", .{});
                    return null;
                }
                known = at;
            }
            return if (known) |at| .{ .owner = owners[at].owner, .heritage = owners[at].edges.heritage } else null;
        }

        fn recordClassHeritage(self: *Transformer, target: NodeIndex, source: NodeIndex, known: ?@import("../semantic/source_external_origin.zig").ClassHeritageTransfer) Transformer.Error!void {
            const transfer = known orelse return;
            const editor = &self.semantic_editor.?;
            var entry = editor.node_scope_provenance.get(target) orelse return;
            const external = entry.source_external orelse return;
            entry.source_external = @import("../semantic/source_external_origin.zig").classHeritage(self.allocator, external, transfer, target, source) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return giveUp(self, "class heritage lost its exact source handoff: {s}", .{@errorName(err)}),
            };
            try editor.node_scope_provenance.put(self.allocator, target, entry);
            try self.transformed_node_scope_provenance.put(self.allocator, target, entry);
            self.node_scope_provenance_changed = true;
        }

        /// A heritage expression is parsed inside its class scope but runs outside it.
        /// `class A extends (class {}) {}` lowers the inner class to a named function
        /// whose name scope must be born where that function finally sits: a scope
        /// born inside a class is strict and cannot move to a sloppy parent.
        fn visitHeritage(self: *Transformer, heritage: NodeIndex, class_scope: ScopeId, parent: ScopeId) Transformer.Error!NodeIndex {
            const saved = self.class_heritage_evaluation;
            const evaluation_scope = heritageEvaluationScope(self, parent);
            self.class_heritage_evaluation = .{ .class_scope = class_scope, .evaluation_scope = evaluation_scope };
            defer self.class_heritage_evaluation = saved;
            return self.visitNode(heritage);
        }

        fn heritageEvaluationScope(self: *const Transformer, parent: ScopeId) ScopeId {
            const heritage = self.class_heritage_evaluation orelse return parent;
            return if (heritage.class_scope == parent) heritage.evaluation_scope else parent;
        }

        /// Expression heritage executes in the enclosing evaluation scope,
        /// while its initial source leaves belong to the class environment.
        /// Retain that immutable birth and publish only this actual edge move.
        fn recordExpressionHeritage(self: *Transformer, output: NodeIndex, class_scope: ScopeId, parent: ScopeId, capture_epoch: u32) Transformer.Error!void {
            if (!self.semantic_edit_enabled) return;
            // A class expression can be the first thing in the file that is edited.
            const editor = try @import("transformer/semantic_edit.zig").editorFor(self);
            const known: ?@import("../semantic/source_external_origin.zig").ClassHeritageTransfer = if (sourceHeritage(self, class_scope)) |source|
                .{ .owner = source.owner, .class_scope = class_scope, .heritage = source.heritage, .evaluation_scope = parent, .capture_epoch = capture_epoch }
            else
                null;
            // Moving the evaluated expression also moves its directly nested
            // lexical owners (not the execution scopes inside their bodies).
            var owners: std.ArrayList(NodeIndex) = .empty;
            defer owners.deinit(self.allocator);
            var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer seen.deinit(self.allocator);
            try owners.append(self.allocator, output);
            while (owners.pop()) |candidate| {
                if (candidate.isNone() or @backingInt(candidate) >= self.ast.nodes.items.len) continue;
                const gop = try seen.getOrPut(self.allocator, @backingInt(candidate));
                if (gop.found_existing) continue;
                const node = self.ast.getNode(candidate);
                if (self.outputOwnedScope(candidate)) |owned| {
                    if (owned != class_scope and self.outputScopeParent(owned) == class_scope)
                        try self.reparentGeneratedScope(owned, parent);
                }
                switch (node.tag) {
                    .function_declaration, .function_expression, .arrow_function_expression, .class_declaration, .class_expression => continue,
                    else => {},
                }
                var children = @import("../parser/ast_walk.zig").children(self.ast, node);
                while (children.next()) |child| try owners.append(self.allocator, child);
            }
            const reads = try @import("../semantic/reference_walk.zig").collectHeritageEvaluationReferences(self.allocator, self.ast, output);
            defer self.allocator.free(reads);
            for (reads) |read| {
                if (editor.node_scope_provenance.get(read)) |previous| {
                    if (previous.scope == class_scope) {
                        try self.relocateNodeScopeProvenance(read, class_scope, parent);
                        if (previous.source_external != null) try recordClassHeritage(self, read, previous.source_node, known);
                    }
                }
                const reference = editor.referenceForNode(read) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return giveUp(self, "class heritage expression lost its exact reference: {s}", .{@errorName(err)}),
                };
                if (reference) |actual| if (!actual.flags.declare and actual.scope_id == class_scope)
                    editor.moveReference(read, parent, actual.stmt_idx, actual.scope_stmt_idx) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return giveUp(self, "class heritage expression cannot move its exact reference: {s}", .{@errorName(err)}),
                    };
            }
        }

        /// The declaration's inner name stays in the class function. Reads that
        /// left it with the heritage use the outer binding.
        fn useOuterClassName(self: *Transformer, output: NodeIndex, outer_id: ?u32) Transformer.Error!void {
            if (!self.semantic_edit_enabled) return;
            const outer = outer_id orelse return;
            const inner = self.current_class_self_symbol_id orelse return;
            if (inner == outer) return;
            const nodes = try @import("../parser/ast_walk.zig").collectReachableNodeIndicesFrom(self.allocator, self.ast, output);
            defer self.allocator.free(nodes);
            for (nodes) |raw| {
                const index: NodeIndex = @fromBackingInt(raw);
                if (self.ast.getNode(index).tag != .identifier_reference or self.getSymbolIdAt(index) != inner) continue;
                try self.rebindOutputReference(index, outer);
                try self.trackExactOutputReference(index, outer);
            }
        }

        /// Visit a heritage expression for output beside the class instead of in it.
        pub fn evaluateHeritageOutside(self: *Transformer, source_idx: NodeIndex, heritage: NodeIndex) Transformer.Error!NodeIndex {
            if (!self.semantic_edit_enabled) return self.visitNode(heritage);
            const class_scope = self.outputOwnedScope(source_idx) orelse return giveUp(self, "class heritage has no source scope owner", .{});
            const parent = self.outputScopeParent(class_scope);
            const epoch = (try @import("transformer/semantic_edit.zig").editorFor(self)).scope_history.epoch();
            const value = try visitHeritage(self, heritage, class_scope, parent);
            try recordExpressionHeritage(self, value, class_scope, parent, epoch);
            return value;
        }

        fn bindPrivateKeys(self: *Transformer, cm: *members_mod.ClassifiedMembers, scope: ScopeId, span: Span, source: NodeIndex) Transformer.Error!void {
            const keys = self.class_private_keys orelse return;
            if (keys.source != source) return giveUp(self, "class received the private keys of another class", .{});
            const count = cm.accessor_key_memos.items.len;
            try keys.emit(self, &cm.accessor_key_memos, scope, true);
            std.mem.rotate(NodeIndex, cm.accessor_key_memos.items, count);
            try bindComputedKeyTemps(self, cm, scope, span, source);
        }

        fn callClassWrapper(self: *Transformer, wrapper: NodeIndex, args: []const NodeIndex, span: Span) Transformer.Error!NodeIndex {
            if (self.class_private_keys) |keys| if (keys.lexical_this) {
                // Retained arrows capture the receiver of this function.
                const call = try es_helpers.makeStaticMember(self, wrapper, try es_helpers.makePropertyName(self, "call"), span);
                const receiver = try es_helpers.makeThisExpr(self, span);
                return es_helpers.makeCallExpr(self, call, if (args.len == 0) &.{receiver} else &.{ receiver, args[0] }, span);
            };
            return es_helpers.makeCallExpr(self, wrapper, args, span);
        }

        pub fn lowerClassDeclaration(self: *Transformer, source_idx: NodeIndex, node: Node) Transformer.Error!NodeIndex {
            const e = node.data.extra;
            const span = node.span;

            // lowerClassExpression과 동일: class body는 독립 this 스코프이므로 arrow_this_depth 리셋.
            const saved_arrow_depth = self.arrow_this_depth;
            self.arrow_this_depth = 0;
            defer self.arrow_this_depth = saved_arrow_depth;

            const name_idx: NodeIndex = self.readNodeIdx(e, ast_mod.ClassExtra.name);
            const super_idx: NodeIndex = self.readNodeIdx(e, ast_mod.ClassExtra.super);
            const body_idx: NodeIndex = self.readNodeIdx(e, ast_mod.ClassExtra.body);

            // 클래스 이름 추출. `export default class {}` 는 class_declaration 이지만
            // 이름이 없으므로, ES5 lowering 의 outer `var` 선언에도 실제 binding 이 필요하다.
            var new_name = try self.visitNode(name_idx);
            var anonymous_export_name: ?es_helpers.ScopedSyntheticOutputName = null;
            const outer_name_span = if (!new_name.isNone())
                self.ast.getNode(new_name).data.string_ref
            else blk: {
                const output_name = if (self.semantic_edit_enabled) blk_name: {
                    const scope = self.nearestVarScope(self.current_scope);
                    break :blk_name try es_helpers.resolveScopedSyntheticOutputName(self, "_Class", scope);
                } else es_helpers.ScopedSyntheticOutputName{
                    .name = try es_helpers.resolveSyntheticName(self, "_Class"),
                    .late = false,
                };
                anonymous_export_name = output_name;
                const synthetic = try self.ast.addString(output_name.name);
                new_name = try es_helpers.makeExactSyntheticBindingFromSpan(self, synthetic);
                break :blk synthetic;
            };
            if (anonymous_export_name) |output_name| {
                if (self.semantic_edit_enabled) {
                    const output_scope = self.nearestVarScope(self.current_scope);
                    const symbol_id = try self.declareSyntheticInScope(new_name, span, .variable_var, output_scope) orelse
                        return giveUp(self, "anonymous default class export binding has no direct SymbolId", .{});
                    try self.lowered_anonymous_class_export_bindings.put(
                        self.allocator,
                        @backingInt(source_idx),
                        @backingInt(new_name),
                    );
                    if (output_name.late) {
                        es_helpers.markStandaloneLateSyntheticSymbol(self, symbol_id, .anonymous_class_export_binding);
                    }
                }
            }
            // The outer declaration may need an alias, but class-self uses
            // retain their exact inner SymbolId and original source spelling.
            const name_span = if (!name_idx.isNone()) self.ast.getNode(name_idx).data.string_ref else outer_name_span;
            const renamed_outer = !std.mem.eql(u8, self.ast.getText(name_span), self.ast.getText(outer_name_span));
            try self.enterClassName(.{
                .node = if (!name_idx.isNone()) name_idx else new_name,
                .self_symbol = self.class_self_symbol_map.get(@backingInt(source_idx)),
            });
            defer self.leaveClassName();

            const source_class_scope = self.outputOwnedScope(source_idx) orelse if (self.semantic_edit_enabled)
                return giveUp(self, "ES5 class declaration has no source scope owner", .{})
            else
                self.current_scope;
            const iife_parent = if (self.semantic_edit_enabled) self.outputScopeParent(source_class_scope) else self.current_scope;
            const heritage_source = captureClassHeritage(self, source_idx, source_class_scope, super_idx, iife_parent);
            const heritage_epoch: u32 = if (self.semantic_editor) |*editor| editor.scope_history.epoch() else @intCast(self.scope_history.events.len);
            const iife_scope = try self.reserveGeneratedFunctionScope(iife_parent);

            // super class 처리
            const has_super = !super_idx.isNone();
            var late_super_parameter = false;
            var super_span: ?Span = null;
            var super_expr_node: NodeIndex = .none; // 표현식 super class 저장용
            if (has_super) {
                const parameter_name = try classSuperParameterName(self, iife_parent);
                late_super_parameter = parameter_name.late;
                const super_node = self.ast.getNode(super_idx);
                if (super_node.tag == .identifier_reference or super_node.tag == .binding_identifier) {
                    const source_super_symbol = self.getSymbolIdAt(super_idx);
                    const is_class_self_tdz_read = self.current_class_self_symbol_id != null and
                        source_super_symbol == self.current_class_self_symbol_id;
                    // 단순 식별자: IIFE 매개변수 _super로 전달.
                    // 원래 이름을 직접 사용하면 번들러에서 동일 이름의 다른 변수를 참조할 수 있으므로
                    // (예: EventEmitter가 eventemitter3과 react-native 양쪽에 존재),
                    // 항상 _super 매개변수를 통해 스코프를 격리한다.
                    if (is_class_self_tdz_read) {
                        // A class's own name is in TDZ while its heritage is
                        // evaluated. The generated IIFE argument is outside
                        // the moved class-self scope, so preserve the abrupt
                        // ReferenceError explicitly instead of moving that
                        // read to an invalid output scope.
                        try es_helpers.rewriteTDZReferences(self, super_idx, &.{name_span});
                        super_expr_node = super_idx;
                    } else {
                        const super_name = if (self.renamedNameOf(super_idx)) |renamed|
                            try self.ast.addString(renamed)
                        else
                            super_node.data.string_ref;
                        super_expr_node = try self.makeIdentifierRefWithSymbol(super_name, super_idx);
                        try self.trackUserReadFromBinding(super_expr_node, super_idx, iife_parent);
                        try recordClassHeritage(self, super_expr_node, super_idx, heritage_source);
                    }
                    super_span = try self.ast.addString(parameter_name.name);
                } else {
                    // 표현식 (e.g. React.Component, eventTargetShim.EventTarget):
                    // visit하여 new AST 노드로 변환, IIFE 매개변수 _super로 전달.
                    try es_helpers.rewriteTDZReferences(self, super_idx, &.{name_span});
                    super_expr_node = try visitHeritage(self, super_idx, source_class_scope, iife_parent);
                    try recordExpressionHeritage(self, super_expr_node, source_class_scope, iife_parent, heritage_epoch);
                    // Functions made by the heritage run after the declaration.
                    if (!name_idx.isNone()) try useOuterClassName(self, super_expr_node, self.getSymbolIdAt(name_idx));
                    super_span = try self.ast.addString(parameter_name.name);
                }
            }

            // Heritage is evaluated outside this IIFE. Keep its actual
            // source parent during visiting, so generated var temps are born
            // in that evaluation environment rather than the future IIFE.
            try self.reparentGeneratedScope(source_class_scope, iife_scope);
            if (self.current_class_self_symbol_id) |id| try self.moveSymbolToOutputScope(id, iife_scope);

            const saved_class_super_parameter = self.active_class_super_parameter;
            defer self.active_class_super_parameter = saved_class_super_parameter;
            self.active_class_super_parameter = null;
            const super_param_binding = if (super_span) |param_span|
                try es_helpers.makeExactSyntheticBindingFromSpan(self, param_span)
            else
                NodeIndex.none;
            if (!super_param_binding.isNone()) {
                const exact_name_span = self.ast.getNode(super_param_binding).data.string_ref;
                super_span = exact_name_span;
                const symbol_id = try self.declareSyntheticInScope(super_param_binding, span, .parameter, iife_scope);
                if (late_super_parameter) {
                    const exact_symbol_id = symbol_id orelse return giveUp(self, "late class super parameter is missing its exact SymbolId", .{});
                    markLateClassSuperParameter(self, exact_symbol_id);
                }
                self.active_class_super_parameter = .{ .binding = super_param_binding, .name_span = exact_name_span, .symbol_id = symbol_id };
            }

            const saved_lowered_class = self.active_lowered_class;
            self.active_lowered_class = .{ .node = source_idx, .source_scope = source_class_scope };
            defer self.active_lowered_class = saved_lowered_class;

            // super class context 설정 (constructor/method body 방문 시 사용)
            const saved_super = self.current_super_class;
            const saved_super_old_idx = self.current_super_class_old_idx;
            const saved_super_static = self.current_super_is_static;
            const saved_super_static_receiver = self.current_super_static_receiver;
            const saved_method_is_static = self.current_method_is_static;
            // #3680: inner class body 안의 super 는 lexical 로 valid — outer standalone fn flag reset.
            const saved_super_in_extracted_fn = self.current_super_in_extracted_fn;
            self.current_super_class = super_span;
            // `_super` 는 IIFE 매개변수라 부모 클래스 심볼이 아니다 (#4763).
            self.current_super_class_old_idx = .none;
            self.current_super_is_static = false;
            self.current_super_static_receiver = null;
            self.current_method_is_static = false;
            self.current_super_in_extracted_fn = false;
            // 클래스 안의 `super` 는 이 클래스 기준 — 바깥 객체 메서드의 home 을 끊는다 (#4729).
            const saved_super_home = self.current_super_home_object;
            self.current_super_home_object = null;
            defer self.current_super_home_object = saved_super_home;
            defer self.current_super_class = saved_super;
            defer self.current_super_class_old_idx = saved_super_old_idx;
            defer self.current_super_is_static = saved_super_static;
            defer self.current_super_static_receiver = saved_super_static_receiver;
            defer self.current_method_is_static = saved_method_is_static;
            defer self.current_super_in_extracted_fn = saved_super_in_extracted_fn;

            // 클래스 바디 멤버 분류 (visitNode 호출 없이 metadata 만 수집).
            var cm = try classifyMembers(self, body_idx, span, name_span);
            defer cm.deinit(self.allocator);
            if (self.pending_deferred_super_class_plan) |plan| {
                if (plan.class_node != source_idx or plan.class_scope != source_class_scope or
                    cm.constructor_idx != plan.constructor_node or self.outputOwnedScope(plan.constructor_node) != plan.constructor_scope)
                    return giveUp(self, "deferred super class lost its exact source owner", .{});
            }
            try es_helpers.reservePrivateMethodWeakSetSymbols(self, cm.private_methods.items, iife_scope, span);
            if (self.class_private_keys == null) try bindComputedKeyTemps(self, &cm, iife_scope, span, source_idx);
            const source_origin = self.scope_owner_origins.get(@backingInt(source_idx)) orelse @backingInt(source_idx);
            const inner = self.class_self_symbol_map.get(@backingInt(source_idx)) orelse
                self.class_self_symbol_map.get(source_origin);
            const previous_write_target = self.active_class_self_write_target;
            defer self.active_class_self_write_target = previous_write_target;
            var write_context: Transformer.ClassSelfWriteTarget = undefined;
            const write_binding = try beginClassSelfWrite(self, inner, iife_scope, &write_context, span);
            const has_self_alias = if (inner) |id| try constructorShadowsClassSelf(self, cm.constructor_idx, name_span, id) else false;
            const alias_output_name: es_helpers.ScopedSyntheticOutputName = if (has_self_alias)
                try es_helpers.resolveScopedSyntheticOutputName(self, "_classSelf", iife_scope)
            else
                .{ .name = "", .late = false };
            const alias_text = alias_output_name.name;
            const alias_binding = if (has_self_alias) try es_helpers.makeExactSyntheticBinding(self, alias_text) else NodeIndex.none;
            const alias_id = if (has_self_alias)
                try self.declareSyntheticInScope(alias_binding, span, .variable_var, iife_scope)
            else
                null;
            if (alias_output_name.late) {
                es_helpers.markStandaloneLateSyntheticSymbol(self, alias_id orelse return giveUp(self, "late class-self alias has no SymbolId", .{}), .class_self_alias_binding);
            }

            // IIFE 내부 함수 바인딩은 원본 class self SymbolId를 사용한다.
            // static block 의 `this` 가 이 바인딩을 가리키므로 그 방문 전에 정한다 (#5669).
            // 바깥 var 선언 SymbolId와 분리해야 바깥 재할당 후에도 self 참조가 안쪽
            // 생성자를 가리키고, generated constructor/helper 참조도 같이 rename된다.
            // name_span은 stable Span이므로 재사용. getText slice는 이후 addString
            // realloc에 freed될 수 있어 쥐지 않는다 (#1481).
            const fresh_name_span = name_span;
            const fresh_name = try self.makeUserBinding(fresh_name_span, .none);
            const bound_source_class_self = if (!name_idx.isNone())
                try self.bindClassSelfStorage(source_idx, fresh_name, iife_scope)
            else
                false;
            if (!name_idx.isNone() and !bound_source_class_self)
                try self.propagateSymbolId(new_name, fresh_name);
            if (self.semantic_edit_enabled and name_idx.isNone()) {
                const class_self_id = try self.declareSyntheticInScope(fresh_name, span, .function_decl, iife_scope) orelse
                    return giveUp(self, "anonymous ES5 class declaration has no exact class-self SymbolId", .{});
                self.current_class_self_symbol_id = @backingInt(class_self_id);
                // The inner constructor shares the deferred `_Class` spelling of
                // the outer export binding; it needs its own late-name identity
                // like the class-expression path, or the final-name pass rejects
                // the deferred request.
                if (anonymous_export_name) |output_name| {
                    if (output_name.late)
                        es_helpers.markStandaloneLateSyntheticSymbol(self, class_self_id, .anonymous_class_expression_binding);
                }
            }
            if (inner != null and (write_binding != null or has_self_alias or renamed_outer))
                try self.preserved_simple_class_names.append(self.allocator, @backingInt(fresh_name));

            // 매핑은 모든 private field (regular + accessor backing) 가 모인 뒤 단일 지점에서 build.
            // 이후 deferred visit (static block / instance init) 가 이 매핑으로 lowering.
            const declares_private = cm.declaresPrivate();
            if (declares_private) try self.enterPrivateScope(.{ .fields = &.{}, .methods = cm.private_methods.items });
            defer if (declares_private) self.leavePrivateScope();
            const total_private = try setupPrivateFieldMappings(self, &cm, name_span, iife_scope, span);
            const method_capture_fields: []const Transformer.PrivateFieldMapping = if (total_private > 0)
                self.current_private_fields
            else
                &.{};
            try es_helpers.reservePrivateMethodFunctionSymbols(self, cm.private_methods.items, method_capture_fields, iife_scope, span);
            defer if (total_private > 0) self.allocator.free(self.current_private_fields);
            try bindPrivateKeys(self, &cm, iife_scope, span, source_idx);
            try visitDeferredStaticBlocks(self, &cm, name_span, iife_scope, source_idx);

            // --- IIFE 패턴 ---
            // class X extends P { ... }
            // → var X = (function(_super) { __extends(X, _super); function X() {...} return X; })(P)
            // parent class는 IIFE 매개변수로 전달하여 스코프 격리.

            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);
            var post_private_method_initializers: std.ArrayList(NodeIndex) = .empty;
            defer post_private_method_initializers.deinit(self.allocator);

            // computed accessor key memoization — var _acc_key_N = <expr>; 를 먼저 emit 해야 WeakMap/WeakSet
            // 선언 및 후속 Object.defineProperty 호출 시 참조 가능 (#1511).
            if (self.class_private_keys == null)
                try self.scratch.appendSlice(self.allocator, cm.accessor_key_memos.items);
            // instance private field → WeakMap 선언
            for (cm.private_fields.items) |pf| {
                try self.scratch.append(self.allocator, try es_helpers.buildWeakCollectionDecl(self, "WeakMap", pf.name, span, pf.binding_node));
            }
            const source_ctor = originalConstructorOwner(self, cm.constructor_idx);
            const ctor_scope = if (!self.semantic_edit_enabled)
                self.current_scope
            else if (source_ctor) |ctor_idx|
                self.outputOwnedScope(ctor_idx).?
            else
                try self.reserveGeneratedFunctionScope(source_class_scope);
            var func_node: NodeIndex = .none;
            var alias_check_ref: NodeIndex = .none;
            {
                const saved_scope = self.current_scope;
                self.current_scope = ctor_scope;
                defer self.current_scope = saved_scope;
                const field_env = es_helpers.pushArrowEnv(self);
                defer es_helpers.popArrowEnv(self, field_env);
                try moveInstanceInitScopes(self, &cm, source_class_scope, ctor_scope);
                const field_temp_start = self.temp_var_counter;
                try emitInstanceInits(self, &cm, span);
                const field_temp_end = self.temp_var_counter;
                self.current_scope = saved_scope;
                const fields_len = cm.instance_fields.items.len;
                try emitPrivateMethodArtifacts(self, cm.private_methods.items, &cm.instance_fields, &post_private_method_initializers, span, name_span, ctor_scope);
                // An object has its private methods before its first field, wherever they stand.
                std.mem.rotate(NodeIndex, cm.instance_fields.items, fields_len);
                self.current_scope = ctor_scope;

                func_node = if (cm.constructor_idx) |ctor_idx|
                    try buildFunctionFromConstructor(self, ctor_idx, fresh_name, cm.instance_fields.items, has_super and super_span != null, cm.fields_need_this_alias, span)
                else if (has_super and super_span != null)
                    try buildDefaultSuperConstructor(self, fresh_name, super_span.?, ctor_scope, cm.instance_fields.items, span)
                else
                    try buildEmptyFunction(self, fresh_name, span);

                // 순서: __classCallCheck → var _this = this → fields → 원래 constructor body
                // prependToFunctionBody는 앞에 삽입하므로 역순으로 호출.

                // 3. instance fields prepend (가장 마지막에 호출 → classCallCheck/this_decl 뒤에 위치)
                if (cm.constructor_idx == null and cm.instance_fields.items.len > 0 and !(has_super and super_span != null)) {
                    func_node = try prependToFunctionBody(self, func_node, cm.instance_fields.items);
                }
                // 2. var _this = this; (field에 arrow this 캡처가 있는 경우)
                if (cm.constructor_idx == null and cm.fields_need_this_alias and cm.instance_fields.items.len > 0 and !(has_super and super_span != null)) {
                    const this_decl = try self.buildVarDecl("_this", try self.ast.addNode(.{
                        .tag = .this_expression,
                        .span = span,
                        .data = .{ .none = 0 },
                    }), span);
                    try self.bindLexicalCapture(this_decl, .this_value);
                    func_node = try prependToFunctionBody(self, func_node, &.{this_decl});
                }
                // 1. __classCallCheck(this, ClassName) — constructor body 맨 앞
                {
                    const check_id = try es_helpers.makeRuntimeHelperRef(self, "__classCallCheck");
                    const this_expr = try self.ast.addNode(.{ .tag = .this_expression, .span = span, .data = .{ .none = 0 } });
                    const class_ref = if (has_self_alias)
                        try es_helpers.makeExactSyntheticRef(self, alias_text)
                    else
                        try self.makeIdentifierRefWithSymbol(name_span, fresh_name);
                    if (!has_self_alias) try self.trackUserReadFromBinding(class_ref, fresh_name, ctor_scope);
                    const call = try es_helpers.makeCallExpr(self, check_id, &.{ this_expr, class_ref }, span);
                    func_node = try prependToFunctionBody(self, func_node, &.{try es_helpers.makeExprStmt(self, call, span)});
                    self.runtime_helpers.class_call_check = true;
                    if (has_self_alias) alias_check_ref = class_ref;
                }
                try constructors_mod.hoistInstanceFieldTemps(self, func_node, field_temp_start, field_temp_end, span);
            }

            if (source_ctor == null) try self.bindReservedFunctionOwner(ctor_scope, func_node);

            if (source_ctor) |original| try self.remapCopiedScopeOwner(original, func_node);
            if (has_self_alias) try self.addSyntheticRefInScope(alias_check_ref, alias_id, ctor_scope, .{ .read = true });
            try self.scratch.append(self.allocator, func_node);
            try self.scratch.appendSlice(self.allocator, post_private_method_initializers.items);
            if (self.class_private_keys != null)
                try self.scratch.appendSlice(self.allocator, cm.accessor_key_memos.items);
            if (write_binding) |binding|
                try self.scratch.append(self.allocator, try emitClassSelfWriteTarget(self, binding, fresh_name, iife_scope, span));
            if (has_self_alias) {
                const self_ref = if (self.semantic_edit_enabled) blk: {
                    const ref = try es_helpers.makeIdentifierRefFromSpan(self, name_span);
                    const self_raw = self.getSymbolIdAt(fresh_name) orelse return giveUp(self, "class IIFE self alias has no source SymbolId", .{});
                    const self_id: @import("../semantic/symbol.zig").SymbolId = @fromBackingInt(@intCast(self_raw));
                    try self.addSyntheticRefInScope(ref, self_id, iife_scope, .{ .read = true });
                    break :blk ref;
                } else try self.makeIdentifierRefWithSymbol(name_span, fresh_name);
                try self.scratch.append(self.allocator, try es_helpers.makeVarDeclaration(
                    self,
                    &.{try es_helpers.makeDeclarator(self, alias_binding, self_ref, span)},
                    .@"var",
                    span,
                ));
            }

            // __extends(ClassName, _super) — parent는 IIFE 매개변수 _super
            if (has_super and super_span != null) {
                const child_ref = try self.makeCurrentClassRefAtScope(name_span, iife_scope);
                const parent_ref = try self.makeCurrentClassSuperRef(super_span.?, .none, iife_scope);
                const extends_ref = blk: {
                    const previous = self.current_scope;
                    self.current_scope = iife_scope;
                    defer self.current_scope = previous;
                    break :blk try es_helpers.makeRuntimeHelperRef(self, "__extends");
                };
                const extends_call_expr = try es_helpers.makeCallExpr(self, extends_ref, &.{ child_ref, parent_ref }, span);
                try self.scratch.append(self.allocator, try es_helpers.makeExprStmt(self, extends_call_expr, span));
                self.runtime_helpers.extends = true;
            }

            try emitMembers(self, cm.methods.items, cm.accessors.items, fresh_name_span, span, iife_scope);

            // `export default class {}` is named "default" before its static
            // elements run, not after its generated binding (#5519).
            if (name_idx.isNone()) {
                if (@import("parameter_environment.zig").takeAnonymousClassName(self, source_idx)) |inferred| {
                    if (!try @import("parameter_environment.zig").definesStaticNameBeforeFields(self, source_idx)) {
                        const class_ref = try self.makeCurrentClassRefAtScope(name_span, iife_scope);
                        try self.scratch.append(self.allocator, try @import("parameter_environment.zig").classNameStatement(self, class_ref, inferred, iife_scope, span));
                    }
                }
            } else if (renamed_outer and !try @import("parameter_environment.zig").definesStaticNameBeforeFields(self, source_idx)) {
                // A compiler alias changes storage, while the named class's
                // reflection name exists before any static field initializer.
                const class_ref = try self.makeCurrentClassRefAtScope(name_span, iife_scope);
                try self.scratch.append(self.allocator, try @import("parameter_environment.zig").classNameStatement(self, class_ref, name_span, iife_scope, span));
            }
            // static fields/blocks 는 class evaluation 중 실행된다. extends class 의 경우 IIFE
            // 밖으로 내보내면 super lowering 이 참조하는 _super scope가 사라지므로 IIFE 내부에서
            // __extends 이후, return 이전에 실행한다.
            if (@import("decorated_class_alias.zig").find(self, source_idx)) |alias| {
                const value = try self.makeCurrentClassRefAtScope(name_span, iife_scope);
                try self.scratch.append(self.allocator, try es_helpers.makeExprStmt(self, try @import("decorated_class_alias.zig").assign(self, alias, value, iife_scope), span));
            }
            const static_capture_position = self.scratch.items.len;
            for (cm.static_elements.items) |element| {
                switch (element) {
                    .field => |field| {
                        try es_helpers.trackKnownHoistedComputedKeyRef(self, field.key, iife_scope);
                        const class_ref = try self.makeCurrentClassRefAtScope(name_span, iife_scope);
                        const static_assign = try buildStaticFieldDefinePropertyWithCtx(self, class_ref, field.key, field.init, fresh_name_span, span, iife_scope);
                        try self.scratch.append(self.allocator, static_assign);
                    },
                    .stmt => |sb_stmt| try self.scratch.append(self.allocator, sb_stmt),
                    // static private field → descriptor 객체 선언 `var _x = { writable: true, value: init }`.
                    // 소스 자리에서 초기화한다 (#5696). class_name_span 은 static receiver 보정용 (V1 fix).
                    .private_field => |i| {
                        const pf = cm.static_private_fields.items[i];
                        try self.scratch.append(self.allocator, try es_helpers.buildStaticPrivateFieldDescriptor(self, pf.name, pf.init, span, name_span, pf.binding_node));
                        self.runtime_helpers.class_static_private_field = true;
                    },
                    .raw_stmt => unreachable, // visitDeferredStaticBlocks 가 호출됐어야 함
                }
            }

            if (try @import("static_class_capture.zig").takeDeclaration(self, self.current_class_name_node, span)) |capture|
                try self.scratch.insert(self.allocator, static_capture_position, capture);
            try flushComputedKeyTempProducerReferences(self, &cm, iife_scope);

            // return ClassName;
            const class_return_ref = try self.makeCurrentClassRefAtScope(name_span, iife_scope);
            try self.scratch.append(self.allocator, try self.ast.addNode(.{
                .tag = .return_statement,
                .span = span,
                .data = .{ .unary = .{ .operand = class_return_ref, .flags = 0 } },
            }));

            // IIFE body
            const body_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            const iife_body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = body_list } });
            try @import("class_strict_context.zig").prependDirective(self, iife_body);

            // function(_super) { ... } 또는 function() { ... }
            const none = @backingInt(NodeIndex.none);
            const wrapper_params = if (!super_param_binding.isNone())
                try self.ast.addNodeList(&.{super_param_binding})
            else
                try self.ast.addNodeList(&.{});
            const wrapper_params_node = try self.ast.addFormalParameters(wrapper_params, span);
            // function_expression: [name(0), params(1), body(2), flags(3), ret_type(4)]
            const wrapper_extra = try self.ast.addExtras(&.{
                none,                   @backingInt(wrapper_params_node),
                @backingInt(iife_body), 0,
                none,
            });
            const wrapper_fn = try self.ast.addNode(.{ .tag = .function_expression, .span = span, .data = .{ .extra = wrapper_extra } });
            try self.bindReservedFunctionOwner(iife_scope, wrapper_fn);
            try @import("../semantic/class_key_evaluation.zig").completeIife(self, source_idx, cm.accessor_key_memos.items, iife_scope, wrapper_fn);
            try @import("../semantic/class_key_evaluation.zig").completeIife(self, source_idx, cm.flattened_statements.items, iife_scope, wrapper_fn);
            if (self.semantic_edit_enabled) self.class_factory_statement_lists_changed = true;
            try trackClassPrivateSymbols(self, wrapper_fn, cm, iife_scope);

            // (function(_super) { ... })(ParentClass) 또는 (function() { ... })()
            // IIFE callee paren 은 emitCall 자동 wrap 이 처리 (#4042 PR8)
            const iife_call = if (has_super and super_span != null) blk: {
                const parent_arg = if (!super_expr_node.isNone())
                    super_expr_node // 표현식: 이미 visit된 AST 노드 (e.g. React.Component)
                else
                    try self.makeIdentifierRefWithSymbol(super_span.?, super_idx); // 식별자
                break :blk try callClassWrapper(self, wrapper_fn, &.{parent_arg}, span);
            } else try callClassWrapper(self, wrapper_fn, &.{}, span);

            _ = @import("pure_classes.zig").mark(self, source_idx, iife_call);

            // var ClassName = IIFE;
            const initialized_class = try @import("module_lexical_initialization.zig").initializedValue(self, new_name, iife_call);
            const declarator = try es_helpers.makeDeclarator(self, new_name, initialized_class, span);
            const var_decl = try es_helpers.makeVarDeclaration(self, &.{declarator}, .@"var", span);
            try self.pending_nodes.append(self.allocator, var_decl);
            if (self.selective_class_candidate) |candidate| {
                if (candidate.plan.class_node == source_idx)
                    try @import("selective_class_certificate.zig").record(self, candidate.plan, wrapper_fn, iife_scope, func_node, ctor_scope, cm.constructor_idx orelse .none, new_name, fresh_name, super_param_binding);
            }

            // experimentalDecorators
            if (self.options.experimental_decorators) {
                // Anonymous default classes have no source name node. The
                // generated outer binding above already owns the export SID.
                const decorator_class_name_binding = if (!name_idx.isNone()) name_idx else new_name;
                try emitDecoratorsForLoweredClass(
                    self,
                    source_idx,
                    node,
                    body_idx,
                    outer_name_span,
                    decorator_class_name_binding,
                );
            }

            return .none;
        }

        /// class_expression을 IIFE로 변환.
        ///
        /// const Foo = class Bar { method() {} }
        /// → const Foo = (function() { function Bar() {} Bar.prototype.method = ...; return Bar; })()
        ///
        /// 메서드/static이 없으면 단순 function expression으로 변환.
        pub fn lowerClassExpression(self: *Transformer, source_idx: NodeIndex, node: Node) Transformer.Error!NodeIndex {
            const e = node.data.extra;
            const span = node.span;

            // Class body는 독립된 this 스코프. 외부 arrow의 arrow_this_depth가 leak되면
            // field initializer의 `this`가 `_this`로 잘못 치환된다 (Stage 3 decorator 재방문 케이스).
            const saved_arrow_depth = self.arrow_this_depth;
            self.arrow_this_depth = 0;
            defer self.arrow_this_depth = saved_arrow_depth;

            const name_idx: NodeIndex = self.readNodeIdx(e, ast_mod.ClassExtra.name);
            const super_idx: NodeIndex = self.readNodeIdx(e, ast_mod.ClassExtra.super);
            const body_idx: NodeIndex = self.readNodeIdx(e, ast_mod.ClassExtra.body);
            const source_class_scope = self.outputOwnedScope(source_idx) orelse if (self.semantic_edit_enabled)
                return giveUp(self, "ES5 class expression has no source scope owner", .{})
            else
                self.current_scope;

            // 클래스 이름
            const new_name = try self.visitNode(name_idx);
            const generated_class_output_name: ?es_helpers.ScopedSyntheticOutputName = if (!new_name.isNone())
                null
            else if (self.semantic_edit_enabled) blk: {
                // A Stage 3 wrapper may already own the cached `_Class`
                // spelling. Its exact writes must remain visible inside this
                // constructor's IIFE, so allocate a distinct birth spelling.
                if (self.synthetic_names.contains("_Class")) {
                    break :blk try es_helpers.resolveDistinctScopedSyntheticOutputName(self, "_Class", source_class_scope);
                }
                break :blk try es_helpers.resolveScopedSyntheticOutputName(self, "_Class", source_class_scope);
            } else .{ .name = try es_helpers.resolveSyntheticName(self, "_Class"), .late = false };
            const name_span = if (!new_name.isNone())
                self.ast.getNode(new_name).data.string_ref
            else
                try self.ast.addString(generated_class_output_name.?.name);

            const name_node = if (!new_name.isNone())
                new_name
            else
                try es_helpers.makeExactSyntheticBindingFromSpan(self, name_span);
            // Named class expressions already carry their class-self SymbolId
            // on the source name node. Inferred names use the separate map.
            try self.enterClassName(.{
                .node = name_node,
                .self_symbol = self.class_self_symbol_map.get(@backingInt(source_idx)) orelse
                    if (!new_name.isNone()) self.getSymbolIdAt(new_name) else null,
            });
            defer self.leaveClassName();

            const iife_parent = if (self.semantic_edit_enabled) self.outputScopeParent(source_class_scope) else self.current_scope;
            const heritage_source = captureClassHeritage(self, source_idx, source_class_scope, super_idx, iife_parent);
            const heritage_epoch: u32 = if (self.semantic_editor) |*editor| editor.scope_history.epoch() else @intCast(self.scope_history.events.len);

            // super class
            const has_super = !super_idx.isNone();
            var late_super_parameter = false;
            var super_span: ?Span = null;
            var expr_super_node: NodeIndex = .none;
            if (has_super) {
                const parameter_name = try classSuperParameterName(self, iife_parent);
                late_super_parameter = parameter_name.late;
                const super_node = self.ast.getNode(super_idx);
                if (super_node.tag == .identifier_reference or super_node.tag == .binding_identifier) {
                    const source_super_symbol = self.getSymbolIdAt(super_idx);
                    const is_class_self_tdz_read = self.current_class_self_symbol_id != null and
                        source_super_symbol == self.current_class_self_symbol_id;
                    if (is_class_self_tdz_read) {
                        // A class expression's own name is also in TDZ while
                        // its heritage is evaluated. The IIFE argument is
                        // outside that moved binding scope.
                        try es_helpers.rewriteTDZReferences(self, super_idx, &.{name_span});
                        expr_super_node = super_idx;
                    } else {
                        // 단순 식별자도 IIFE 매개변수 _super로 전달 (스코프 격리)
                        const super_name = if (self.renamedNameOf(super_idx)) |renamed|
                            try self.ast.addString(renamed)
                        else
                            super_node.data.string_ref;
                        expr_super_node = try self.makeIdentifierRefWithSymbol(super_name, super_idx);
                        try self.trackUserReadFromBinding(expr_super_node, super_idx, iife_parent);
                        try recordClassHeritage(self, expr_super_node, super_idx, heritage_source);
                    }
                    super_span = try self.ast.addString(parameter_name.name);
                } else {
                    if (!name_idx.isNone()) try es_helpers.rewriteTDZReferences(self, super_idx, &.{name_span});
                    expr_super_node = try visitHeritage(self, super_idx, source_class_scope, iife_parent);
                    try recordExpressionHeritage(self, expr_super_node, source_class_scope, iife_parent, heritage_epoch);
                    super_span = try self.ast.addString(parameter_name.name);
                }
            }

            const saved_class_super_parameter = self.active_class_super_parameter;
            defer self.active_class_super_parameter = saved_class_super_parameter;
            self.active_class_super_parameter = null;

            const saved_lowered_class = self.active_lowered_class;
            self.active_lowered_class = .{ .node = source_idx, .source_scope = source_class_scope };
            defer self.active_lowered_class = saved_lowered_class;

            const saved_super = self.current_super_class;
            const saved_super_old_idx = self.current_super_class_old_idx;
            const saved_super_static = self.current_super_is_static;
            const saved_super_static_receiver = self.current_super_static_receiver;
            const saved_method_is_static = self.current_method_is_static;
            // #3680: inner class body 안의 super 는 lexical 로 valid — outer standalone fn flag reset.
            const saved_super_in_extracted_fn = self.current_super_in_extracted_fn;
            self.current_super_class = super_span;
            // `_super` 는 IIFE 매개변수라 부모 클래스 심볼이 아니다 (#4763).
            self.current_super_class_old_idx = .none;
            self.current_super_is_static = false;
            self.current_super_static_receiver = null;
            self.current_method_is_static = false;
            self.current_super_in_extracted_fn = false;
            // 클래스 안의 `super` 는 이 클래스 기준 — 바깥 객체 메서드의 home 을 끊는다 (#4729).
            const saved_super_home = self.current_super_home_object;
            self.current_super_home_object = null;
            defer self.current_super_home_object = saved_super_home;
            defer self.current_super_class = saved_super;
            defer self.current_super_class_old_idx = saved_super_old_idx;
            defer self.current_super_is_static = saved_super_static;
            defer self.current_super_static_receiver = saved_super_static_receiver;
            defer self.current_method_is_static = saved_method_is_static;
            defer self.current_super_in_extracted_fn = saved_super_in_extracted_fn;

            // 바디 멤버 분류 (visitNode 호출 없이 metadata 만 수집).
            var cm = try classifyMembers(self, body_idx, span, name_span);
            defer cm.deinit(self.allocator);
            if (self.pending_deferred_super_class_plan) |plan| {
                if (plan.class_node != source_idx or plan.class_scope != source_class_scope or
                    cm.constructor_idx != plan.constructor_node or self.outputOwnedScope(plan.constructor_node) != plan.constructor_scope)
                    return giveUp(self, "deferred super class lost its exact source owner", .{});
            }

            // 매핑은 모든 private field 가 모인 뒤 단일 지점에서 build — 이후 deferred visit 들이 이 매핑으로 lowering.
            const declares_private = cm.declaresPrivate();
            if (declares_private) try self.enterPrivateScope(.{ .fields = &.{}, .methods = cm.private_methods.items });
            defer if (declares_private) self.leavePrivateScope();
            var total_private_ce: usize = 0;
            defer if (total_private_ce > 0) self.allocator.free(self.current_private_fields);

            // Instance initializers execute in the constructor, whose lexical
            // scope must exist before their nested arrows are visited.
            const has_extra = self.class_private_keys != null or cm.methods.items.len > 0 or cm.static_elements.items.len > 0 or
                cm.accessors.items.len > 0 or cm.private_fields.items.len > 0 or
                cm.static_private_fields.items.len > 0 or cm.private_methods.items.len > 0 or
                (has_super and super_span != null) or constructorKeepsParameters(self, cm.constructor_idx);
            // A simple named class needs a private alias for the generated
            // class-call check when a constructor parameter shadows its name.
            const source_origin = self.scope_owner_origins.get(@backingInt(source_idx)) orelse @backingInt(source_idx);
            // An inferred spelling does not create the source semantics of an
            // explicitly named class. A copied explicit self still selects its
            // exact output-node identity before the original source identity.
            const source_inner = if (!name_idx.isNone()) self.class_self_symbol_map.get(source_origin) else null;
            const inner = if (source_inner != null) self.class_self_symbol_map.get(@backingInt(source_idx)) orelse source_inner else null;
            const has_source_self = source_inner != null;
            const wrap_self_alias = !has_extra and has_source_self;
            const iife_self_alias = if (has_extra and inner != null)
                try constructorShadowsClassSelf(self, cm.constructor_idx, name_span, inner.?)
            else
                false;
            const has_self_alias = wrap_self_alias or iife_self_alias;
            const iife_scope = if (has_extra or wrap_self_alias)
                try self.reserveGeneratedFunctionScope(iife_parent)
            else
                @as(@import("../semantic/scope.zig").ScopeId, .none);
            try es_helpers.reservePrivateMethodWeakSetSymbols(self, cm.private_methods.items, iife_scope, span);
            total_private_ce = try setupPrivateFieldMappings(self, &cm, name_span, iife_scope, span);
            const method_capture_fields: []const Transformer.PrivateFieldMapping = if (total_private_ce > 0)
                self.current_private_fields
            else
                &.{};
            try es_helpers.reservePrivateMethodFunctionSymbols(self, cm.private_methods.items, method_capture_fields, iife_scope, span);
            var expr_super_param_binding: NodeIndex = .none;
            if (super_span) |param_span| {
                expr_super_param_binding = try es_helpers.makeExactSyntheticBindingFromSpan(self, param_span);
                const exact_name_span = self.ast.getNode(expr_super_param_binding).data.string_ref;
                super_span = exact_name_span;
                self.current_super_class = exact_name_span;
                const symbol_id = try self.declareSyntheticInScope(expr_super_param_binding, span, .parameter, iife_scope);
                if (late_super_parameter) {
                    const exact_symbol_id = symbol_id orelse return giveUp(self, "late class expression super parameter is missing its exact SymbolId", .{});
                    markLateClassSuperParameter(self, exact_symbol_id);
                }
                self.active_class_super_parameter = .{ .binding = expr_super_param_binding, .name_span = exact_name_span, .symbol_id = symbol_id };
            }
            if (has_extra or wrap_self_alias) try self.reparentGeneratedScope(source_class_scope, iife_scope);
            if (self.class_private_keys == null) try bindComputedKeyTemps(self, &cm, iife_scope, span, source_idx);
            const func_name = if (has_extra)
                try self.makeUserBinding(name_span, .none)
            else
                name_node;
            const class_self_storage_bound = if (has_extra)
                try self.bindClassSelfStorage(source_idx, func_name, iife_scope)
            else
                false;
            // Allocate this before deferred static blocks are visited so their
            // class-self reads can carry the constructor identity directly.
            const generated_class_name_id = if (self.semantic_edit_enabled and name_idx.isNone() and has_extra and !class_self_storage_bound)
                try self.declareSyntheticInScope(func_name, span, .function_decl, iife_scope)
            else
                null;
            if (self.semantic_edit_enabled and name_idx.isNone() and has_extra and !class_self_storage_bound and generated_class_name_id == null)
                return giveUp(self, "anonymous ES5 class name has no direct SymbolId", .{});
            if (generated_class_name_id) |id| {
                self.current_class_self_symbol_id = @backingInt(id);
                if (generated_class_output_name) |output_name| {
                    if (output_name.late)
                        es_helpers.markStandaloneLateSyntheticSymbol(self, id, .anonymous_class_expression_binding);
                }
            }
            try bindPrivateKeys(self, &cm, iife_scope, span, source_idx);
            try visitDeferredStaticBlocks(self, &cm, name_span, iife_scope, source_idx);

            const previous_write_target = self.active_class_self_write_target;
            defer self.active_class_self_write_target = previous_write_target;
            var write_context: Transformer.ClassSelfWriteTarget = undefined;
            const write_binding = if (!iife_scope.isNone()) try beginClassSelfWrite(self, inner, iife_scope, &write_context, span) else null;

            const alias_output_name: es_helpers.ScopedSyntheticOutputName = if (has_self_alias)
                try es_helpers.resolveScopedSyntheticOutputName(self, "_classSelf", iife_scope)
            else
                .{ .name = "", .late = false };
            const alias_text = alias_output_name.name;
            const alias_binding = if (has_self_alias) try es_helpers.makeExactSyntheticBinding(self, alias_text) else NodeIndex.none;
            const alias_id = if (has_self_alias)
                try self.declareSyntheticInScope(alias_binding, span, .variable_var, iife_scope)
            else
                null;
            if (alias_output_name.late) {
                es_helpers.markStandaloneLateSyntheticSymbol(self, alias_id orelse return giveUp(self, "late class-self alias has no SymbolId", .{}), .class_self_alias_binding);
            }

            const source_ctor = originalConstructorOwner(self, cm.constructor_idx);
            const ctor_scope = if (!self.semantic_edit_enabled)
                self.current_scope
            else if (source_ctor) |ctor_idx|
                self.outputOwnedScope(ctor_idx).?
            else
                try self.reserveGeneratedFunctionScope(source_class_scope);

            // private method 초기화 → constructor body에 삽입. A getter/setter pair
            // shares one brand WeakSet: brand an instance once (#5695).
            for (cm.private_methods.items, 0..) |pm, i| {
                if (pm.class_name != null) continue;
                const first = for (cm.private_methods.items[0..i]) |previous| {
                    if (std.mem.eql(u8, previous.weakset_name, pm.weakset_name)) break false;
                } else true;
                if (!first) continue;
                const init_stmt = blk: {
                    const saved_scope = self.current_scope;
                    self.current_scope = ctor_scope;
                    defer self.current_scope = saved_scope;
                    break :blk try es_helpers.buildPrivateMethodInit(self, pm.weakset_name, pm.weakset_symbol_id, span);
                };
                try cm.instance_fields.append(self.allocator, init_stmt);
            }

            // IIFE 경로는 source class self ID를 가진 새 함수 바인딩을 만든다.
            // IIFE 없는 경로에서는 원본 name_node를 함수 식 이름으로 사용한다.
            // `name_span`은 이미 addString/source에 저장된 stable Span이므로 그대로 재사용.
            // getText로 얻은 slice를 쥐고 있다가 이후 addString realloc에 freed 메모리 참조
            // → UTF-8 corrupted identifier 출력 (#1481).
            if (inner != null and (write_binding != null or has_self_alias))
                try self.preserved_simple_class_names.append(self.allocator, @backingInt(func_name));
            if (has_extra and (name_idx.isNone() or !class_self_storage_bound))
                try self.propagateSymbolId(name_node, func_name);

            // Field initializers run in the constructor. Move them while the
            // constructor still sits inside the class scope: the name scope below
            // takes it out, and a move across that boundary cannot be justified.
            try moveInstanceInitScopes(self, &cm, source_class_scope, ctor_scope);

            // A simple anonymous class becomes a named function expression.
            // Its name environment sits outside the parameter/function scopes;
            // reserve that exact owner before __classCallCheck creates a read.
            if (self.semantic_edit_enabled and !has_source_self and !has_extra and !class_self_storage_bound) {
                const name_scope = try self.reserveGeneratedNameScope(heritageEvaluationScope(self, iife_parent));
                var constructor_root = ctor_scope;
                if (source_ctor) |original| {
                    const params = self.readNodeIdx(self.ast.getNode(original).data.extra, ast_mod.MethodExtra.params);
                    if (self.outputOwnedScope(params)) |parameter_scope| {
                        if (self.outputScopeParent(ctor_scope) == parameter_scope) constructor_root = parameter_scope;
                    }
                }
                try self.reparentGeneratedScope(constructor_root, name_scope);
                const id = if (try self.bindClassSelfStorage(source_idx, func_name, name_scope))
                    @as(@import("../semantic/symbol.zig").SymbolId, @fromBackingInt(self.getSymbolIdAt(func_name).?))
                else
                    try self.declareSyntheticInScope(func_name, span, .function_decl, name_scope) orelse
                        return giveUp(self, "anonymous ES5 class name has no direct SymbolId", .{});
                // Inferred class clones can already own this exact ID as a
                // class binding. It now realizes a function expression's own
                // name environment, without creating a new source class self.
                const symbol = &self.semantic_editor.?.symbols.items[@backingInt(id)];
                symbol.kind = .function_decl;
                symbol.decl_flags.block_scoped = false;
                symbol.decl_flags.is_class = false;
                symbol.decl_flags.function_scoped = true;
                symbol.decl_flags.is_function = true;
                self.current_class_self_symbol_id = @backingInt(id);
                if (generated_class_output_name) |output_name| {
                    if (output_name.late)
                        es_helpers.markStandaloneLateSyntheticSymbol(self, id, .anonymous_class_expression_binding);
                }
            }
            var func_node: NodeIndex = .none;
            var alias_check_ref: NodeIndex = .none;
            {
                const saved_scope = self.current_scope;
                self.current_scope = ctor_scope;
                defer self.current_scope = saved_scope;
                const field_env = es_helpers.pushArrowEnv(self);
                defer es_helpers.popArrowEnv(self, field_env);
                const field_temp_start = self.temp_var_counter;
                try emitInstanceInits(self, &cm, span);
                const field_temp_end = self.temp_var_counter;

                func_node = if (cm.constructor_idx) |ctor_idx|
                    try buildFunctionFromConstructor(self, ctor_idx, func_name, cm.instance_fields.items, has_super and super_span != null, cm.fields_need_this_alias, span)
                else if (has_super and super_span != null)
                    try buildDefaultSuperConstructor(self, func_name, super_span.?, ctor_scope, cm.instance_fields.items, span)
                else
                    try buildEmptyFunction(self, func_name, span);

                // 순서: __classCallCheck → var _this = this → fields → body (역순 prepend)
                if (cm.constructor_idx == null and cm.instance_fields.items.len > 0 and !(has_super and super_span != null)) {
                    func_node = try prependToFunctionBody(self, func_node, cm.instance_fields.items);
                }
                if (cm.constructor_idx == null and cm.fields_need_this_alias and cm.instance_fields.items.len > 0 and !(has_super and super_span != null)) {
                    const this_decl = try self.buildVarDecl("_this", try self.ast.addNode(.{
                        .tag = .this_expression,
                        .span = span,
                        .data = .{ .none = 0 },
                    }), span);
                    try self.bindLexicalCapture(this_decl, .this_value);
                    func_node = try prependToFunctionBody(self, func_node, &.{this_decl});
                }
                {
                    const check_id = try es_helpers.makeRuntimeHelperRef(self, "__classCallCheck");
                    const this_expr = try self.ast.addNode(.{ .tag = .this_expression, .span = span, .data = .{ .none = 0 } });
                    const class_ref = if (has_self_alias)
                        try es_helpers.makeExactSyntheticRef(self, alias_text)
                    else
                        try self.makeIdentifierRefWithSymbol(name_span, func_name);
                    if (!has_self_alias) try self.trackUserReadFromBinding(class_ref, func_name, ctor_scope);
                    const call = try es_helpers.makeCallExpr(self, check_id, &.{ this_expr, class_ref }, span);
                    func_node = try prependToFunctionBody(self, func_node, &.{try es_helpers.makeExprStmt(self, call, span)});
                    self.runtime_helpers.class_call_check = true;
                    if (has_self_alias) {
                        // The function owner is finalized below; retain this
                        // exact use until its output scope is known.
                        alias_check_ref = class_ref;
                    }
                }
                try constructors_mod.hoistInstanceFieldTemps(self, func_node, field_temp_start, field_temp_end, span);
            }

            if (source_ctor == null and has_extra) try self.bindReservedFunctionOwner(ctor_scope, func_node);

            if (!has_extra) {
                const func = self.ast.getNode(func_node);
                const func_expr = try self.ast.addNode(.{
                    .tag = .function_expression,
                    .span = func.span,
                    .data = func.data,
                });
                if (source_ctor) |original| {
                    try self.remapCopiedScopeOwner(original, func_expr);
                } else {
                    try self.bindReservedFunctionOwner(ctor_scope, func_expr);
                }
                try @import("class_strict_context.zig").prependDirective(self, self.ast.readExtraNode(self.ast.getNode(func_expr).data.extra, ast_mod.FunctionExtra.body));
                if (!wrap_self_alias) return func_expr;
                if (self.semantic_edit_enabled) {
                    const constructor_scope = self.outputOwnedScope(func_expr) orelse
                        return giveUp(self, "simple class constructor has no output scope", .{});
                    try self.addSyntheticRefInScope(alias_check_ref, alias_id, constructor_scope, .{ .read = true });
                }
                const alias_decl = try es_helpers.makeVarDeclaration(self, &.{try es_helpers.makeDeclarator(self, alias_binding, func_expr, span)}, .@"var", span);
                const write_decl = if (write_binding) |binding| try emitClassSelfWriteTarget(self, binding, alias_binding, iife_scope, span) else NodeIndex.none;
                const alias_return_ref = try es_helpers.makeExactSyntheticRef(self, alias_text);
                try self.addSyntheticRefInScope(alias_return_ref, alias_id, iife_scope, .{ .read = true });
                const alias_return = try self.ast.addNode(.{ .tag = .return_statement, .span = span, .data = .{ .unary = .{ .operand = alias_return_ref, .flags = 0 } } });
                const wrapper_list = if (write_decl.isNone())
                    try self.ast.addNodeList(&.{ alias_decl, alias_return })
                else
                    try self.ast.addNodeList(&.{ alias_decl, write_decl, alias_return });
                const wrapper_body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = wrapper_list } });
                const none = @backingInt(NodeIndex.none);
                const params = try self.ast.addFormalParameters(try self.ast.addNodeList(&.{}), span);
                const wrapper_extra = try self.ast.addExtras(&.{ none, @backingInt(params), @backingInt(wrapper_body), 0, none });
                const wrapper = try self.ast.addNode(.{ .tag = .function_expression, .span = span, .data = .{ .extra = wrapper_extra } });
                try self.bindReservedFunctionOwner(iife_scope, wrapper);
                if (self.semantic_edit_enabled) self.class_factory_statement_lists_changed = true;
                try @import("worklet_class_clone.zig").recordLoweredClass(self, source_idx, func_expr, wrapper, iife_scope);
                return @import("pure_classes.zig").mark(self, source_idx, try es_helpers.makeCallExpr(self, wrapper, &.{}, span));
            }

            if (source_ctor) |original| try self.remapCopiedScopeOwner(original, func_node);
            if (iife_self_alias) try self.addSyntheticRefInScope(alias_check_ref, alias_id, ctor_scope, .{ .read = true });

            // IIFE (lowerClassDeclaration과 동일 패턴) — name_span을 재사용.
            // func_node 는 위에서 이미 fresh name(`func_name` = makeUserBinding, 안쪽 참조와
            // 같은 심볼)으로 빌드되고 instance_fields → `_this` alias → __classCallCheck prepend 까지
            // 끝난 상태이므로 그대로 사용한다. 이전엔 여기서 재빌드하며 `_this` alias prepend 를
            // 누락해, 화살표-함수 인스턴스 필드(`f = () => this`)가 `_this is not defined` 로
            // 런타임 크래시했다 (#4279). 재빌드 제거로 비대칭을 구조적으로 차단.
            const scratch_top = self.scratch.items.len;
            defer self.scratch.shrinkRetainingCapacity(scratch_top);
            var post_private_method_initializers: std.ArrayList(NodeIndex) = .empty;
            defer post_private_method_initializers.deinit(self.allocator);

            if (try @import("parameter_environment.zig").takeClassNameStatement(self, source_idx, func_name, func_node, iife_scope)) |name_statement|
                try self.scratch.append(self.allocator, name_statement);
            if (self.class_private_keys == null)
                try self.scratch.appendSlice(self.allocator, cm.accessor_key_memos.items);
            for (cm.private_fields.items) |pf| {
                try self.scratch.append(self.allocator, try es_helpers.buildWeakCollectionDecl(self, "WeakMap", pf.name, span, pf.binding_node));
            }
            try emitPrivateMethodArtifacts(self, cm.private_methods.items, null, &post_private_method_initializers, span, name_span, ctor_scope);

            try self.scratch.append(self.allocator, func_node);
            try self.scratch.appendSlice(self.allocator, post_private_method_initializers.items);
            if (self.class_private_keys != null)
                try self.scratch.appendSlice(self.allocator, cm.accessor_key_memos.items);
            if (write_binding) |binding|
                try self.scratch.append(self.allocator, try emitClassSelfWriteTarget(self, binding, func_name, iife_scope, span));
            if (iife_self_alias) {
                // The class self binding remains the source inner SymbolId in
                // the IIFE. Give the constructor check an independent storage
                // binding so a parameter or local with the class name cannot
                // shadow that check.
                const self_ref = if (self.semantic_edit_enabled) blk: {
                    const ref = try es_helpers.makeIdentifierRefFromSpan(self, name_span);
                    const self_raw = self.getSymbolIdAt(func_name) orelse return giveUp(self, "class IIFE self alias has no source SymbolId", .{});
                    const self_id: @import("../semantic/symbol.zig").SymbolId = @fromBackingInt(@intCast(self_raw));
                    try self.addSyntheticRefInScope(ref, self_id, iife_scope, .{ .read = true });
                    break :blk ref;
                } else try self.makeIdentifierRefWithSymbol(name_span, func_name);
                try self.scratch.append(self.allocator, try es_helpers.makeVarDeclaration(
                    self,
                    &.{try es_helpers.makeDeclarator(self, alias_binding, self_ref, span)},
                    .@"var",
                    span,
                ));
            }

            // __extends(ClassName, _super) — parent는 IIFE 매개변수
            if (has_super and super_span != null) {
                const child_ref = try self.makeCurrentClassRefAtScope(name_span, iife_scope);
                const parent_ref = try self.makeCurrentClassSuperRef(super_span.?, .none, iife_scope);
                const extends_ref = blk: {
                    const previous = self.current_scope;
                    self.current_scope = iife_scope;
                    defer self.current_scope = previous;
                    break :blk try es_helpers.makeRuntimeHelperRef(self, "__extends");
                };
                try self.scratch.append(self.allocator, try es_helpers.makeExprStmt(self, try es_helpers.makeCallExpr(self, extends_ref, &.{ child_ref, parent_ref }, span), span));
                self.runtime_helpers.extends = true;
            }

            try emitMembers(self, cm.methods.items, cm.accessors.items, name_span, span, iife_scope);

            const static_capture_position = self.scratch.items.len;
            for (cm.static_elements.items) |element| {
                switch (element) {
                    .field => |field| {
                        try es_helpers.trackKnownHoistedComputedKeyRef(self, field.key, iife_scope);
                        try self.scratch.append(self.allocator, try buildStaticFieldDefinePropertyWithCtx(self, try self.makeCurrentClassRefAtScope(name_span, iife_scope), field.key, field.init, name_span, span, iife_scope));
                    },
                    .stmt => |sb_stmt| try self.scratch.append(self.allocator, sb_stmt),
                    // static private field → descriptor 객체 선언 `var _x = { writable: true, value: init }`.
                    // 소스 자리에서 초기화한다 (#5696). class_name_span 은 static receiver 보정용 (V1 fix).
                    .private_field => |i| {
                        const pf = cm.static_private_fields.items[i];
                        try self.scratch.append(self.allocator, try es_helpers.buildStaticPrivateFieldDescriptor(self, pf.name, pf.init, span, name_span, pf.binding_node));
                        self.runtime_helpers.class_static_private_field = true;
                    },
                    .raw_stmt => unreachable, // visitDeferredStaticBlocks 가 호출됐어야 함
                }
            }

            if (try @import("static_class_capture.zig").takeDeclaration(self, self.current_class_name_node, span)) |capture|
                try self.scratch.insert(self.allocator, static_capture_position, capture);
            try flushComputedKeyTempProducerReferences(self, &cm, iife_scope);

            // return ClassName;
            const class_return_ref = try self.makeCurrentClassRefAtScope(name_span, iife_scope);
            try self.scratch.append(self.allocator, try self.ast.addNode(.{
                .tag = .return_statement,
                .span = span,
                .data = .{ .unary = .{ .operand = class_return_ref, .flags = 0 } },
            }));

            // IIFE body
            const body_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
            const iife_body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = body_list } });
            try @import("class_strict_context.zig").prependDirective(self, iife_body);

            // function(_super) { ... } 또는 function() { ... }
            const none = @backingInt(NodeIndex.none);
            const wrapper_params = if (!expr_super_param_binding.isNone())
                try self.ast.addNodeList(&.{expr_super_param_binding})
            else
                try self.ast.addNodeList(&.{});
            const wrapper_params_node2 = try self.ast.addFormalParameters(wrapper_params, span);
            const wrapper_extra = try self.ast.addExtras(&.{ none, @backingInt(wrapper_params_node2), @backingInt(iife_body), 0, none });
            const wrapper_fn = try self.ast.addNode(.{ .tag = .function_expression, .span = span, .data = .{ .extra = wrapper_extra } });
            try self.bindReservedFunctionOwner(iife_scope, wrapper_fn);
            try @import("../semantic/class_key_evaluation.zig").completeIife(self, source_idx, cm.accessor_key_memos.items, iife_scope, wrapper_fn);
            try @import("../semantic/class_key_evaluation.zig").completeIife(self, source_idx, cm.flattened_statements.items, iife_scope, wrapper_fn);
            if (self.semantic_edit_enabled) self.class_factory_statement_lists_changed = true;
            try trackClassPrivateSymbols(self, wrapper_fn, cm, iife_scope);
            try @import("worklet_class_clone.zig").recordLoweredClass(self, source_idx, func_node, wrapper_fn, iife_scope);
            // (function(_super) { ... })(ParentClass) 또는 (function() { ... })()
            // IIFE callee paren 은 emitCall 자동 wrap 이 처리 (#4042 PR8)
            return @import("pure_classes.zig").mark(self, source_idx, if (has_super and super_span != null) blk: {
                const parent_arg = if (!expr_super_node.isNone())
                    expr_super_node
                else
                    try self.makeIdentifierRefWithSymbol(super_span.?, super_idx);
                break :blk try callClassWrapper(self, wrapper_fn, &.{parent_arg}, span);
            } else try callClassWrapper(self, wrapper_fn, &.{}, span));
        }

        // super() / super.property lowering — es2015_class/super_props.zig로 위임
        const super_props_mod = class_super_props.SuperProps(Transformer);
        pub const isSuperCall = super_props_mod.isSuperCall;
        pub const lowerSuperCall = super_props_mod.lowerSuperCall;
        pub const buildSuperBaseRef = super_props_mod.buildSuperBaseRef;
        pub const isSuperMethodCall = super_props_mod.isSuperMethodCall;
        pub const lowerSuperMethodCall = super_props_mod.lowerSuperMethodCall;
        pub const isSuperMember = super_props_mod.isSuperMember;
        pub const lowerSuperMember = super_props_mod.lowerSuperMember;
        pub const isSuperComputedMember = super_props_mod.isSuperComputedMember;
        pub const lowerSuperComputedMember = super_props_mod.lowerSuperComputedMember;
        pub const lowerSuperPropertyAssignment = super_props_mod.lowerSuperPropertyAssignment;
        pub const trySuperAssignTarget = super_props_mod.trySuperAssignTarget;
        pub const destructuringTargetHasSuper = super_props_mod.destructuringTargetHasSuper;
        pub const lowerSuperPropertyUpdate = super_props_mod.lowerSuperPropertyUpdate;
        pub const isSuperComputedMethodCall = super_props_mod.isSuperComputedMethodCall;
        pub const lowerSuperComputedMethodCall = super_props_mod.lowerSuperComputedMethodCall;

        // Private field/accessor lowering — es2015_class/private_fields.zig로 위임
        const private_fields_mod = class_private_fields.PrivateFields(Transformer);
        pub const lowerPrivateFieldGet = private_fields_mod.lowerPrivateFieldGet;
        pub const findPrivateFieldMapping = private_fields_mod.findPrivateFieldMapping;
        pub const buildPrivateFieldGetOn = private_fields_mod.buildPrivateFieldGetOn;
        pub const buildInstanceAccessorCall = private_fields_mod.buildInstanceAccessorCall;
        const emitPrivateMethodArtifacts = private_fields_mod.emitPrivateMethodArtifacts;
        const trackPrivateMethodSymbols = private_fields_mod.trackPrivateMethodSymbols;
        fn trackClassPrivateSymbols(self: *Transformer, root: NodeIndex, cm: anytype, scope: @import("../semantic/scope.zig").ScopeId) Transformer.Error!void {
            var field_mappings: std.ArrayList(Transformer.PrivateFieldMapping) = .empty;
            defer field_mappings.deinit(self.allocator);
            for (cm.private_fields.items) |pf| {
                try field_mappings.append(self.allocator, .{
                    .original_name = pf.original_name,
                    .var_name = pf.name,
                    .binding_node = pf.binding_node,
                    .symbol_id = pf.symbol_id,
                });
            }
            for (cm.static_private_fields.items) |pf| {
                try field_mappings.append(self.allocator, .{
                    .original_name = pf.original_name,
                    .var_name = pf.name,
                    .binding_node = pf.binding_node,
                    .symbol_id = pf.symbol_id,
                });
            }
            try trackPrivateMethodSymbols(self, root, cm.private_methods.items, field_mappings.items, scope);
        }
        pub const tryLowerPrivateFieldAssign = private_fields_mod.tryLowerPrivateFieldAssign;
        pub const destructuringTargetHasPrivateField = private_fields_mod.destructuringTargetHasPrivateField;
        pub const lowerPrivateFieldSet = private_fields_mod.lowerPrivateFieldSet;
        pub const lowerPrivateFieldUpdate = private_fields_mod.lowerPrivateFieldUpdate;
        pub const lowerPrivateIn = private_fields_mod.lowerPrivateIn;

        // Method/prototype/accessor emission — es2015_class/methods.zig로 위임
        const methods_mod = class_methods.Methods(Transformer);
        const emitMembers = methods_mod.emitMembers;

        // Class body member classification and field emission — es2015_class/members.zig로 위임
        const members_mod = class_members.Members(Transformer);
        const classifyMembers = members_mod.classifyMembers;
        const bindComputedKeyTemps = members_mod.bindComputedKeyTempsForClass;
        const flushComputedKeyTempProducerReferences = members_mod.flushComputedKeyTempProducerReferences;
        const setupPrivateFieldMappings = members_mod.setupPrivateFieldMappings;
        const visitDeferredStaticBlocks = members_mod.visitDeferredStaticBlocks;
        const emitInstanceInits = members_mod.emitInstanceInits;
        const moveInstanceInitScopes = members_mod.moveInstanceInitScopes;
        const buildStaticFieldDefinePropertyWithCtx = members_mod.buildStaticFieldDefinePropertyWithCtx;

        // Constructor/default-constructor helpers are delegated to es2015_class/constructors.zig.
        const constructors_mod = class_constructors.Constructors(Transformer);
        const prependToFunctionBody = constructors_mod.prependToFunctionBody;
        const buildFunctionFromConstructor = constructors_mod.buildFunctionFromConstructor;
        const buildAssertThisInitialized = constructors_mod.buildAssertThisInitialized;
        const buildEmptyFunction = constructors_mod.buildEmptyFunction;
        const buildDefaultSuperConstructor = constructors_mod.buildDefaultSuperConstructor;
        const visitMethodBodyWithCtx = constructors_mod.visitMethodBodyWithCtx;

        /// ES2015 lowering된 class에 experimentalDecorators 처리를 추가.
        /// class → function+prototype 변환 후, member/class/param decorator를 __decorateClass 호출로 emit.
        fn emitDecoratorsForLoweredClass(
            self: *Transformer,
            source_idx: NodeIndex,
            node: Node,
            body_idx: NodeIndex,
            name_span: Span,
            class_name_binding_idx: NodeIndex,
        ) Transformer.Error!void {
            const e = node.data.extra;

            // class decorator: extra offset 6, 7
            const old_deco_start = self.readU32(e, ast_mod.ClassExtra.deco_start);
            const old_deco_len = self.readU32(e, ast_mod.ClassExtra.deco_len);

            // body 멤버를 순회하여 member decorator + constructor param decorator 수집
            const body_node = self.ast.getNode(body_idx);
            const members_start = body_node.data.list.start;
            const members_len = body_node.data.list.len;

            var member_decos: std.ArrayList(Transformer.MemberDecoratorInfo) = .empty;
            defer {
                for (member_decos.items) |md| self.allocator.free(md.decorators);
                member_decos.deinit(self.allocator);
            }

            var ctor_param_decos: std.ArrayList(NodeIndex) = .empty;
            defer ctor_param_decos.deinit(self.allocator);

            // emitDecoratorMetadata: the constructor's source parameters (#5587).
            var ctor_params: NodeList = .{ .start = 0, .len = 0 };
            // visitNode/collectMemberDecorators가 extra_data를 재할당할 수 있으므로 인덱스 루프 사용
            var m_loop: u32 = 0;
            while (m_loop < members_len) : (m_loop += 1) {
                const raw_idx = self.ast.extra_data.items[members_start + m_loop];
                const member = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
                if (member.tag == .method_definition) {
                    const me = member.data.extra;
                    const flags = self.readU32(me, MethodExtra.flags);
                    const is_static = (flags & ast_mod.MethodFlags.is_static) != 0;
                    const key: NodeIndex = self.readNodeIdx(me, MethodExtra.key);
                    const params_list_m = self.ast.functionParamsList(member);

                    if (!is_static and es_helpers.isConstructorKey(self, key)) {
                        // constructor param decorator
                        ctor_params = params_list_m;
                        try self.collectParamDecorators(&ctor_param_decos, params_list_m);
                        continue;
                    }

                    // method decorator + param decorator
                    const deco_start = self.readU32(me, MethodExtra.deco_start);
                    const deco_len = self.readU32(me, MethodExtra.deco_len);
                    if (deco_len > 0 or params_list_m.len > 0) {
                        const new_key = (try es_helpers.makeLegacyDecoratorComputedKeyRef(self, key)) orelse
                            try self.visitNode(key);
                        try self.collectMemberDecorators(
                            &member_decos,
                            deco_start,
                            deco_len,
                            params_list_m,
                            new_key,
                            is_static,
                            1,
                            params_list_m,
                            @fromBackingInt(@intCast(raw_idx)),
                        );
                    }
                } else if (member.tag == .property_definition or member.tag == .accessor_property) {
                    try @import("transformer/class_member_helpers.zig").collectFieldDecorators(self, @fromBackingInt(raw_idx), &member_decos);
                }
            }

            // decorator가 없으면 아무것도 안 함
            if (old_deco_len == 0 and member_decos.items.len == 0 and ctor_param_decos.items.len == 0) return;

            // member decorator 호출: __decorateClass([dec], Foo.prototype, "name", kind)
            @import("transformer/class_member_helpers.zig").orderMembersForDecoration(member_decos.items);
            for (member_decos.items) |md| {
                const call_stmt = try self.buildDecorateClassMemberCall(source_idx, name_span, class_name_binding_idx, md);
                try self.pending_nodes.append(self.allocator, call_stmt);
            }

            // class + constructor param decorator 호출: Foo = __decorateClass([...], Foo)
            if (old_deco_len > 0 or ctor_param_decos.items.len > 0) {
                const class_deco_stmt = try self.buildDecorateClassCall(
                    source_idx,
                    name_span,
                    class_name_binding_idx,
                    old_deco_start,
                    old_deco_len,
                    ctor_param_decos.items,
                    ctor_params,
                );
                try self.pending_nodes.append(self.allocator, class_deco_stmt);
            }
        }
    };
}

test "ES2015 class module compiles" {
    _ = ES2015Class;
}
