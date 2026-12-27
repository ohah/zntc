//! Primary class visitor fast path helpers.

const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const ast_mod = @import("../../parser/ast.zig");
const Node = ast_mod.Node;
const Tag = Node.Tag;
const NodeIndex = ast_mod.NodeIndex;
const token_mod = @import("../../lexer/token.zig");
const Span = token_mod.Span;
const transformer_mod = @import("../transformer.zig");
const Transformer = transformer_mod.Transformer;
const Error = Transformer.Error;
const PrivateMethodMapping = Transformer.PrivateMethodMapping;
const ScopeId = @import("../../semantic/scope.zig").ScopeId;
const es_helpers = @import("../es_helpers.zig");
const es2022 = @import("../es2022.zig");
const class_private_fields = @import("../es2015_class/private_fields.zig");

fn trackPrivateHelperPrelude(
    self: *Transformer,
    source_idx: NodeIndex,
    pre_stmts: []const NodeIndex,
    static_descriptors: []const NodeIndex,
    static_block_iifes: []const NodeIndex,
    class_result: NodeIndex,
    method_mappings: []const PrivateMethodMapping,
    field_mappings: []const Transformer.PrivateFieldMapping,
    span: Span,
) Error!void {
    if (!self.semantic_edit_enabled or (method_mappings.len == 0 and field_mappings.len == 0)) return;
    const class_scope = self.outputOwnedScope(source_idx) orelse
        return giveUp(self, "private helper class has no source scope", .{});
    const root_scope = self.outputScopeParent(class_scope);
    var statements: std.ArrayList(NodeIndex) = .empty;
    defer statements.deinit(self.allocator);
    try statements.appendSlice(self.allocator, pre_stmts);
    try statements.appendSlice(self.allocator, static_descriptors);
    try statements.append(self.allocator, class_result);
    try statements.appendSlice(self.allocator, static_block_iifes);
    const root = try self.ast.addNode(.{
        .tag = .block_statement,
        .span = span,
        .data = .{ .list = try self.ast.addNodeList(statements.items) },
    });
    try class_private_fields.PrivateFields(Transformer).trackPrivateMethodSymbols(self, root, method_mappings, field_mappings, root_scope);
}

pub fn visitClass(self: *Transformer, source_idx: NodeIndex, node: Node) Error!NodeIndex {
    if (try @import("../retained_class_keys.zig").maybeWrap(self, source_idx, node)) |wrapped| return wrapped;
    try @import("../native_constructor_timing.zig").prepareClass(self, node);
    const saved_temps = self.initializer_temps;
    defer self.initializer_temps = saved_temps;
    // `export default class {}` is an anonymous declaration: lowering that
    // needs a class name treats it as a class expression (IIFE wrapper).
    const as_expression = node.tag == .class_expression or
        (node.tag == .class_declaration and self.ast.readExtraNode(node.data.extra, ast_mod.ClassExtra.name).isNone());
    const e = node.data.extra;
    const private_plan = self.options.unsupported.privateLoweringPlan();

    // 낮춰야 할 public class field 가 **실제로 있을 때만** fast path 를 벗어난다 (#4629).
    // 필드를 constructor/정적 문장으로 옮기는 기계가 assign-semantics 경로에만 있어서인데,
    // 옵션만 보고 무조건 벗어나면 필드 없는 클래스까지 끌려가 산출물이 깨진다.
    const lower_public_fields = self.options.unsupported.class_field and
        classBodyHasPublicField(self, self.readNodeIdx(e, ast_mod.ClassExtra.body));
    if (self.options.use_define_for_class_fields and !self.options.experimental_decorators and
        !lower_public_fields and !try @import("class_decorator.zig").keysNeedClassScope(self, source_idx, self.readNodeIdx(e, ast_mod.ClassExtra.body), as_expression))
    {
        const raw_name_idx = self.readNodeIdx(e, ast_mod.ClassExtra.name);
        var new_name = if (shouldDropClassExprName(self, source_idx, node.tag, raw_name_idx))
            ast_mod.NodeIndex.none
        else
            try self.visitNode(raw_name_idx);
        const super_idx = self.readNodeIdx(e, ast_mod.ClassExtra.super);
        const new_super = try self.visitNode(super_idx);

        // VANON fix: anonymous class_expression + static private member 일 때 tmp name 부여를
        // V8 fix 보다 *앞* 으로 이동. 그러면 V8 fix 의 class_name_span_opt 가 새로 합성된 tmp
        // 이름을 보고 proto_chain 활성화 → super-prop access 시 raw extends inline (side-effect
        // 중복) 회피. body_idx 만 미리 읽어 classBodyHasStaticPrivateMember 검사.
        const _anon_body_idx = self.readNodeIdx(e, ast_mod.ClassExtra.body);
        const _lower_pm_pre = private_plan.methods;
        const _lower_pf_pre = private_plan.fields;
        var prepared_wrapper_scope: ScopeId = .none;
        var generated_class_self_symbol_id: ?u32 = null;
        if ((_lower_pm_pre or _lower_pf_pre) and as_expression and new_name.isNone() and
            classBodyHasStaticPrivateMember(self, _anon_body_idx, _lower_pm_pre, _lower_pf_pre))
        {
            const tmp_span = try es_helpers.makeTempVarSpan(self);
            new_name = try es_helpers.makeSyntheticBinding(self, tmp_span);
            if (self.semantic_edit_enabled) {
                prepared_wrapper_scope = try prepareClassExprWrapperScope(self, source_idx, new_name);
                const id = try self.declareSyntheticInScope(new_name, node.span, .class_decl, prepared_wrapper_scope) orelse
                    return giveUp(self, "anonymous static-private class name has no direct SymbolId", .{});
                es_helpers.markStandaloneLateSyntheticTemp(self, id, prepared_wrapper_scope);
                generated_class_self_symbol_id = @backingInt(id);
                try self.class_self_symbol_map.put(self.allocator, @backingInt(source_idx), @backingInt(id));
                (Transformer.WrapperClassSelf{
                    .source_class = source_idx,
                    .declaration = .none,
                    .binding = new_name,
                    .symbol = @backingInt(id),
                    .wrapper_scope = prepared_wrapper_scope,
                    .wrapper = .none,
                }).insert(self.allocator, &self.wrapper_class_self_bindings) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.DuplicateSourceClass => return giveUp(self, "fresh class wrapper self source recorded twice", .{}),
                };
            }
        }
        if (self.options.unsupported.class_static_block and as_expression and new_name.isNone() and
            classBodyHasLowerableMember(self, _anon_body_idx, false, false, true))
        {
            const tmp_span = try es_helpers.makeTempVarSpan(self);
            new_name = try es_helpers.makeSyntheticBinding(self, tmp_span);
            es_helpers.consumeTempVarSpan(self, tmp_span);
            if (self.semantic_edit_enabled) {
                prepared_wrapper_scope = try prepareClassExprWrapperScope(self, source_idx, new_name);
                const id = try self.declareSyntheticInScope(new_name, node.span, .class_decl, prepared_wrapper_scope) orelse
                    return giveUp(self, "anonymous static-block class name has no direct SymbolId", .{});
                es_helpers.markStandaloneLateSyntheticTemp(self, id, prepared_wrapper_scope);
                generated_class_self_symbol_id = @backingInt(id);
                try self.class_self_symbol_map.put(self.allocator, @backingInt(source_idx), @backingInt(id));
                (Transformer.WrapperClassSelf{
                    .source_class = source_idx,
                    .declaration = .none,
                    .binding = new_name,
                    .symbol = @backingInt(id),
                    .wrapper_scope = prepared_wrapper_scope,
                    .wrapper = .none,
                }).insert(self.allocator, &self.wrapper_class_self_bindings) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.DuplicateSourceClass => return giveUp(self, "fresh class wrapper self source recorded twice", .{}),
                };
            }
        }
        try self.enterClassName(.{
            .node = new_name,
            .self_symbol = generated_class_self_symbol_id orelse self.class_self_symbol_map.get(@backingInt(source_idx)),
        });
        defer self.leaveClassName();

        // Static private descriptors and static-block key memos are emitted
        // after/before the class inside the class-expression wrapper. Reserve
        // that real output scope before registering their exact identities.
        if (self.semantic_edit_enabled and as_expression and prepared_wrapper_scope.isNone() and
            (classBodyHasLowerableMember(self, _anon_body_idx, _lower_pm_pre, _lower_pf_pre, false) or
                (self.options.unsupported.class_static_block and classBodyHasLowerableMember(self, _anon_body_idx, false, false, true))))
        {
            prepared_wrapper_scope = try prepareClassExprWrapperScope(self, source_idx, new_name);
        }

        const saved_super_class = self.current_super_class;
        const saved_super_class_old_idx = self.current_super_class_old_idx;
        // #3680-F5/F6: inner class 가 extends 없으면 outer 의 current_super_class 를 명시적으로 null 로
        // 끊어야 한다 (else null reset 누락 시 outer Base 누수 → 새 flag 로 silent miscompile).
        // F6: fast path 도 super_class 와 동시에 old_idx 를 set — 새 flag 로 fast path 에서도 super
        // lowering 이 활성화되니 symbol propagation (minify rename 등) 을 위해 필요.
        //
        // V8 정밀 fix: extends 가 non-identifier (e.g. `extends getBase()`) 이고 class 가
        // named (class_declaration / named class_expression) 이면 super-prop lowering 이
        // raw extends text 를 매 access 마다 inline 하지 않도록 — current_super_class 를
        // class 자체의 이름으로 set 하고 `current_super_via_proto_chain=true` 로 mark.
        // buildSuperBaseRef 가 이 flag 보고 `Object.getPrototypeOf(<ClassName>.prototype)`
        // 형태로 emit → extends 표현식 1회만 평가됨 (spec) + bundler tree-shake 자연스러움.
        // anonymous class_expression 은 class 자체에 referenceable name 이 없어 fallback
        // (기존 raw extends text inline; side-effect 중복 가능하나 anon class extends getBase()
        // + private member 조합 자체가 극히 드묾).
        const saved_super_via_proto_chain = self.current_super_via_proto_chain;
        const saved_super_proto_chain_symbol_id = self.current_super_proto_chain_symbol_id;
        self.current_super_via_proto_chain = false;
        self.current_super_proto_chain_symbol_id = null;
        defer self.current_super_via_proto_chain = saved_super_via_proto_chain;
        defer self.current_super_proto_chain_symbol_id = saved_super_proto_chain_symbol_id;
        // VSHADOW: V8 fix trigger 시 alias var decl 을 별도 array 에 reserve, class 뒤에 emit.
        // method body 안 super-prop access 는 alias 식별자 (unique tmp name) 참조 → local
        // `let D = 1` shadow 영향 차단. alias init 식은 class 와 *같은* outer scope 에서 평가되어
        // raw class binding D 를 정확히 참조.
        var super_proto_alias_decl: ?NodeIndex = null;
        if (!super_idx.isNone()) {
            const super_node = self.ast.getNode(super_idx);
            const is_simple_id = super_node.tag == .identifier_reference or super_node.tag == .binding_identifier;
            // class self name: raw_name_idx (source 의 binding) 우선, 없으면 visit 결과 new_name.
            const class_name_span_opt: ?Span = self.getClassNameSpan(raw_name_idx) orelse self.getClassNameSpan(new_name);
            // V8 alias 의 실제 emit 은 `had_static_blocks` 또는 `had_private_methods/fields`
            // 분기 안에서만 일어난다 (아래 line 225/247/273/291). 옵션이 활성이어도 body 에
            // 변환 대상이 없으면 두 분기 모두 false → alias 는 만들어도 버려지고, 그 사이
            // `makeTempVarSpan` 이 bump 한 counter 가 hoistTempVars 에서 `var _a;` (uninit
            // declarator) 로 program top 에 leak (TSC: expressions thisInInvalidContexts /
            // thisInInvalidContextsExternalModule 회귀).
            // → 옵션 활성 *AND* body 에 실제 lowering 대상이 있을 때만 V8 path 진입.
            const lower_pm_pre = private_plan.methods;
            const lower_pf_pre = private_plan.fields;
            const lower_sb_pre = self.options.unsupported.class_static_block;
            const probe_body_idx = self.readNodeIdx(e, ast_mod.ClassExtra.body);
            const v8_alias_emittable = (lower_pm_pre or lower_pf_pre or lower_sb_pre) and
                classBodyHasLowerableMember(self, probe_body_idx, lower_pm_pre, lower_pf_pre, lower_sb_pre);
            if (!is_simple_id and class_name_span_opt != null and v8_alias_emittable) {
                // VSHADOW: alias var 생성 — `var _<n>_super = globalThis.Object.getPrototypeOf(D.prototype)`
                // (instance) 또는 `... = globalThis.Object.getPrototypeOf(D)` (static, 단 fast path
                // class 진입 시 is_static=false 로 reset 되므로 instance form 만 emit; static private
                // method body 안에서 V8 trigger 되는 케이스는 buildStandaloneFunc 의 is_static set 이
                // 별도 처리 — 여기 alias 는 instance prototype 기준).
                const alias_span = try es_helpers.makeTempVarSpan(self);
                const alias_binding = try es_helpers.makeSyntheticBinding(self, alias_span);
                var alias_scope: ScopeId = .none;
                if (self.semantic_edit_enabled) {
                    // The alias is emitted after the class. Class expressions
                    // place that postlude inside the wrapper IIFE, so reserve
                    // and reparent the real output scope before transforming
                    // methods that read the alias.
                    if (as_expression and prepared_wrapper_scope.isNone())
                        prepared_wrapper_scope = try prepareClassExprWrapperScope(self, source_idx, new_name);
                    alias_scope = if (as_expression)
                        prepared_wrapper_scope
                    else blk: {
                        const class_scope = self.outputOwnedScope(source_idx) orelse
                            return giveUp(self, "super proto-chain alias class has no source scope", .{});
                        break :blk self.outputScopeParent(class_scope);
                    };
                    const alias_symbol_id = try self.declareSyntheticTempInScope(alias_binding, node.span, alias_scope) orelse
                        return giveUp(self, "super proto-chain alias has no SymbolId", .{});
                    self.current_super_proto_chain_symbol_id = alias_symbol_id;
                    self.forgetSyntheticTempSymbolLookup(alias_span, alias_scope);
                }
                const class_old_idx = if (!raw_name_idx.isNone()) raw_name_idx else NodeIndex.none;
                // The postlude reads the class name outside the class body;
                // resolve it in the chosen output scope and record its read.
                const class_ref = if (self.semantic_edit_enabled)
                    try self.makeCurrentClassRefAtScope(class_name_span_opt.?, alias_scope)
                else
                    try self.makeIdentifierRefWithSymbol(class_name_span_opt.?, class_old_idx);
                const proto_prop = try es_helpers.makePropertyName(self, "prototype");
                const class_proto = try es_helpers.makeStaticMember(self, class_ref, proto_prop, node.span);
                const global_ref = try es_helpers.makeGlobalRef(self, "globalThis");
                const object_ref = try es_helpers.makeGlobalRef(self, "Object");
                const get_proto = try es_helpers.makePropertyName(self, "getPrototypeOf");
                const global_object = try es_helpers.makeStaticMember(self, global_ref, object_ref, node.span);
                const callee = try es_helpers.makeStaticMember(self, global_object, get_proto, node.span);
                const init_call = try es_helpers.makeCallExpr(self, callee, &.{class_proto}, node.span);
                const declarator = try es_helpers.makeDeclarator(self, alias_binding, init_call, node.span);
                super_proto_alias_decl = try es_helpers.makeVarDeclaration(self, &.{declarator}, .@"var", node.span);
                es_helpers.consumeTempVarSpan(self, alias_span);
                // super-prop access 가 alias 식별자 그대로 참조하도록 set.
                self.current_super_class = alias_span;
                self.current_super_class_old_idx = .none;
                self.current_super_via_proto_chain = true;
            } else {
                self.current_super_class = super_node.span;
                self.current_super_class_old_idx = super_idx;
            }
        } else {
            self.current_super_class = null;
            self.current_super_class_old_idx = .none;
        }
        defer self.current_super_class = saved_super_class;
        defer self.current_super_class_old_idx = saved_super_class_old_idx;
        // 클래스 안의 `super` 는 이 클래스 기준 — 바깥 객체 메서드의 home 을 끊는다 (#4729).
        const saved_super_home = self.current_super_home_object;
        self.current_super_home_object = null;
        defer self.current_super_home_object = saved_super_home;
        // V4 fix: es2015_class.zig (IIFE path) 와 일관성 — class 진입 시 is_static/static_receiver
        // 도 outer 의 누수 차단. 예: outer static private field init (V3 시나리오) 에서 inner class
        // 진입 시 is_static=true 가 그대로 leak 되면 inner instance method 가 static form 으로 잘못
        // lowering 됨.
        const saved_super_is_static = self.current_super_is_static;
        const saved_super_static_receiver = self.current_super_static_receiver;
        self.current_super_is_static = false;
        self.current_super_static_receiver = null;
        defer self.current_super_is_static = saved_super_is_static;
        defer self.current_super_static_receiver = saved_super_static_receiver;
        const saved_method_is_static = self.current_method_is_static;
        self.current_method_is_static = false;
        defer self.current_method_is_static = saved_method_is_static;
        // #3680: 우리가 outer standalone fn body 안에서 visit 중이라도 inner class body 의
        // `super` 는 lexical 로 valid 하므로 flag 를 reset. (inner private method 가 다시
        // 추출되면 buildStandaloneFunc 가 다시 true 로 set.)
        const saved_super_in_extracted_fn = self.current_super_in_extracted_fn;
        const saved_lowered_class = self.active_lowered_class;
        self.active_lowered_class = null;
        defer self.active_lowered_class = saved_lowered_class;
        self.current_super_in_extracted_fn = false;
        defer self.current_super_in_extracted_fn = saved_super_in_extracted_fn;

        var current_body_idx = self.readNodeIdx(e, ast_mod.ClassExtra.body);

        var pre_stmts: std.ArrayList(NodeIndex) = .empty;
        defer pre_stmts.deinit(self.allocator);
        var ctor_stmts: std.ArrayList(NodeIndex) = .empty;
        defer ctor_stmts.deinit(self.allocator);
        var pm_mappings: std.ArrayList(PrivateMethodMapping) = .empty;
        defer {
            for (pm_mappings.items) |pm| {
                self.allocator.free(pm.weakset_name);
                self.allocator.free(pm.func_name);
            }
            pm_mappings.deinit(self.allocator);
        }
        var pf_mappings: std.ArrayList(Transformer.PrivateFieldMapping) = .empty;
        defer {
            for (pf_mappings.items) |pf| {
                self.allocator.free(pf.var_name);
            }
            pf_mappings.deinit(self.allocator);
        }

        const lower_pm = private_plan.methods;
        const lower_pf = private_plan.fields;
        // VANON fix: tmp name 합성은 이미 V8 fix 앞에서 처리됨 (위 _anon_body_idx 블록). 여기선 no-op.
        var had_private_methods = false;
        var had_private_fields = false;

        // V1 정밀 fix: static descriptor 를 별도 array 로 받아 *class declaration 뒤,
        // static block IIFE 앞* 에 emit 한다 (receiver=D 가 init 후 평가되도록 + IIFE 가
        // descriptor 참조 가능하도록).
        var static_descriptors: std.ArrayList(NodeIndex) = .empty;
        defer static_descriptors.deinit(self.allocator);
        var static_descriptor_orders: std.ArrayList(es2022.StaticDescriptorOrder) = .empty;
        defer static_descriptor_orders.deinit(self.allocator);

        if (lower_pm or lower_pf) {
            const has_super = !self.readNodeIdx(e, 1).isNone();
            const class_name_text: ?[]const u8 = if (self.getClassNameSpan(new_name)) |s|
                self.ast.getText(s)
            else
                null;
            var new_body: NodeIndex = .none;
            // V_EXPR fix: class_declaration 과 class_expression 모두 별도 array 사용.
            // class_expression 의 경우 wrapClassExprInIIFE 가 post_stmts 위치 (IIFE 안 class_decl
            // 뒤) 로 emit 하므로 TDZ 회피.
            const desc_out: ?*std.ArrayList(NodeIndex) = &static_descriptors;
            const private_helper_scope = if (!self.semantic_edit_enabled)
                @as(ScopeId, .none)
            else if (as_expression)
                prepared_wrapper_scope
            else blk: {
                const class_scope = self.outputOwnedScope(source_idx) orelse
                    return giveUp(self, "private helper class has no source scope", .{});
                break :blk self.outputScopeParent(class_scope);
            };
            const had_any = try es2022.ES2022(Transformer).lowerPrivateMembers(
                self,
                current_body_idx,
                &new_body,
                &pre_stmts,
                &ctor_stmts,
                &pm_mappings,
                &pf_mappings,
                lower_pm,
                lower_pf,
                has_super,
                class_name_text,
                new_name,
                false, // fast path 는 lowerPrivateMembers 가 통째 visit + 복원 (기존 동작).
                private_helper_scope,
                desc_out,
                &static_descriptor_orders,
                false,
            );
            if (had_any) {
                current_body_idx = new_body;
                had_private_methods = pm_mappings.items.len > 0;
                had_private_fields = pf_mappings.items.len > 0;
            }
        }

        if (self.options.unsupported.class_static_block) {
            var new_body: NodeIndex = .none;
            var static_key_memos: std.ArrayList(NodeIndex) = .empty;
            defer static_key_memos.deinit(self.allocator);
            var static_block_iifes: std.ArrayList(NodeIndex) = .empty;
            defer static_block_iifes.deinit(self.allocator);

            const static_key_memo_scope: ScopeId = if (!self.semantic_edit_enabled)
                .none
            else if (as_expression) blk: {
                if (classBodyHasStaticBlockComputedKey(self, _anon_body_idx) and prepared_wrapper_scope.isNone())
                    return giveUp(self, "static-block computed-key class expression has no reserved wrapper scope", .{});
                break :blk prepared_wrapper_scope;
            } else blk: {
                const class_scope = self.outputOwnedScope(source_idx) orelse
                    return giveUp(self, "static-block class has no source scope", .{});
                break :blk self.outputScopeParent(class_scope);
            };
            const class_name_span = self.getClassNameSpan(new_name);
            const already_visited = had_private_methods or had_private_fields;
            const had_static_blocks = try es2022.ES2022(Transformer).lowerStaticBlocks(
                self,
                source_idx,
                current_body_idx,
                &new_body,
                &static_key_memos,
                static_key_memo_scope,
                &static_block_iifes,
                class_name_span,
                already_visited,
            );

            if (had_static_blocks) {
                current_body_idx = new_body;

                const new_decos = try self.visitExtraList(.{ .start = self.readU32(e, ast_mod.ClassExtra.deco_start), .len = self.readU32(e, ast_mod.ClassExtra.deco_len) });
                const none = @backingInt(NodeIndex.none);
                const class_result = try self.addExtraNode(node.tag, node.span, &.{
                    @backingInt(new_name), @backingInt(new_super), @backingInt(current_body_idx),
                    none,                  0,                      0,
                    new_decos.start,       new_decos.len,
                });
                if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(source_idx, class_result);

                // static descriptor 와 static block IIFE 는 class 뒤에 **소스 순서대로** —
                // receiver=D 가 init 후 평가되고, 앞선 block 이 뒤 private 필드 초기화보다
                // 먼저 돈다 (#5696).
                var static_elements: std.ArrayList(es2022.StaticElement) = .empty;
                defer static_elements.deinit(self.allocator);
                try es2022.orderStaticElements(self.allocator, &static_elements, static_descriptor_orders.items, 0, &.{}, static_block_iifes.items.len);

                if (as_expression) {
                    // V_EXPR fix: post_stmts = super_alias + static_descriptors/static_block_iifes
                    // — alias/descriptor 가 IIFE 안에서 class_decl 뒤에 emit (receiver=D TDZ 회피).
                    const scratch_top_e = self.scratch.items.len;
                    defer self.scratch.shrinkRetainingCapacity(scratch_top_e);
                    if (super_proto_alias_decl) |alias_decl| try self.scratch.append(self.allocator, alias_decl);
                    for (static_elements.items) |element| try self.scratch.append(self.allocator, switch (element) {
                        .descriptor => |i| static_descriptors.items[i],
                        .block => |i| static_block_iifes.items[i],
                        .field => unreachable,
                    });
                    return wrapClassExprInIIFE(
                        self,
                        source_idx,
                        static_key_memos.items,
                        pre_stmts.items,
                        class_result,
                        self.scratch.items[scratch_top_e..],
                        new_name,
                        prepared_wrapper_scope,
                        pm_mappings.items,
                        pf_mappings.items,
                        node.span,
                    );
                }

                try trackPrivateHelperPrelude(self, source_idx, pre_stmts.items, static_descriptors.items, static_block_iifes.items, class_result, pm_mappings.items, pf_mappings.items, node.span);

                for (static_key_memos.items) |stmt| {
                    try self.pending_nodes.append(self.allocator, stmt);
                }
                for (pre_stmts.items) |stmt| {
                    try self.pending_nodes.append(self.allocator, stmt);
                }
                try self.pending_nodes.append(self.allocator, class_result);
                if (try @import("../static_class_capture.zig").takeDeclaration(self, self.current_class_name_node, node.span)) |capture|
                    try self.pending_nodes.append(self.allocator, capture);
                // VSHADOW: V8 fix 의 super-prop alias 를 class 뒤에 emit (D init 후 평가되도록).
                if (super_proto_alias_decl) |alias_decl| try self.pending_nodes.append(self.allocator, alias_decl);
                for (static_elements.items) |element| try self.pending_nodes.append(self.allocator, switch (element) {
                    .descriptor => |i| static_descriptors.items[i],
                    .block => |i| static_block_iifes.items[i],
                    .field => unreachable,
                });
                return .none;
            }
        }

        if (had_private_methods or had_private_fields) {
            const new_decos = try self.visitExtraList(.{ .start = self.readU32(e, ast_mod.ClassExtra.deco_start), .len = self.readU32(e, ast_mod.ClassExtra.deco_len) });
            const none = @backingInt(NodeIndex.none);
            const class_result = try self.addExtraNode(node.tag, node.span, &.{
                @backingInt(new_name), @backingInt(new_super), @backingInt(current_body_idx),
                none,                  0,                      0,
                new_decos.start,       new_decos.len,
            });
            if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(source_idx, class_result);

            if (as_expression) {
                // V_EXPR + VSHADOW fix: super_alias + descriptor 를 IIFE 안 class_decl 뒤에 emit.
                const scratch_top_e2 = self.scratch.items.len;
                defer self.scratch.shrinkRetainingCapacity(scratch_top_e2);
                if (super_proto_alias_decl) |alias_decl| try self.scratch.append(self.allocator, alias_decl);
                try self.scratch.appendSlice(self.allocator, static_descriptors.items);
                return wrapClassExprInIIFE(
                    self,
                    source_idx,
                    &.{},
                    pre_stmts.items,
                    class_result,
                    self.scratch.items[scratch_top_e2..],
                    new_name,
                    prepared_wrapper_scope,
                    pm_mappings.items,
                    pf_mappings.items,
                    node.span,
                );
            }

            try trackPrivateHelperPrelude(self, source_idx, pre_stmts.items, static_descriptors.items, &.{}, class_result, pm_mappings.items, pf_mappings.items, node.span);

            for (pre_stmts.items) |stmt| {
                try self.pending_nodes.append(self.allocator, stmt);
            }
            try self.pending_nodes.append(self.allocator, class_result);
            if (try @import("../static_class_capture.zig").takeDeclaration(self, self.current_class_name_node, node.span)) |capture|
                try self.pending_nodes.append(self.allocator, capture);
            // VSHADOW: super-prop alias 를 class 뒤에 emit.
            if (super_proto_alias_decl) |alias_decl| try self.pending_nodes.append(self.allocator, alias_decl);
            // V1 정밀 fix: static descriptor 를 class 뒤에 emit (static block 없이 private
            // member 만 있는 경로).
            for (static_descriptors.items) |desc| {
                try self.pending_nodes.append(self.allocator, desc);
            }
            return .none;
        }

        const new_body = try self.visitNode(current_body_idx);
        const new_decos = try self.visitExtraList(.{ .start = self.readU32(e, ast_mod.ClassExtra.deco_start), .len = self.readU32(e, ast_mod.ClassExtra.deco_len) });
        const none = @backingInt(NodeIndex.none);
        return self.addExtraNode(node.tag, node.span, &.{
            @backingInt(new_name), @backingInt(new_super), @backingInt(new_body),
            none,                  0,                      0,
            new_decos.start,       new_decos.len,
        });
    }

    return self.visitClassWithAssignSemantics(source_idx, node);
}

/// V8 super_proto_alias 가 emit 될 수 있는 body 인지 probe.
/// alias 실 emit 분기 (line 225/247/273/291) 는 `had_static_blocks` 또는
/// `had_private_methods/fields` 둘 중 하나가 true 여야 진입. 두 변수는 각각
/// `lowerStaticBlocks` / `lowerPrivateMembers` 가 body 를 실제 변환했을 때만
/// true. 따라서 body 에 *변환 대상* 멤버가 하나라도 없으면 alias 는 만들어도
/// 버려진다 → counter 만 소비해 `var _a;` leak. 이 probe 는 옵션 활성 × body
/// 매칭의 결합으로 V8 path 진입 자체를 결정한다.
pub fn classBodyHasLowerableMember(
    self: *Transformer,
    body_idx: NodeIndex,
    lower_pm: bool,
    lower_pf: bool,
    lower_static_block: bool,
) bool {
    if (body_idx.isNone()) return false;
    const body_node = self.ast.getNode(body_idx);
    if (body_node.tag != .class_body) return false;

    const start = body_node.data.list.start;
    const len = body_node.data.list.len;
    if (start + len > self.ast.extra_data.items.len) return false;

    var i: u32 = 0;
    while (i < len) : (i += 1) {
        const member = self.ast.getNode(@fromBackingInt(@intCast(self.ast.extra_data.items[start + i])));
        switch (member.tag) {
            .method_definition => {
                if (!lower_pm) continue;
                const e = member.data.extra;
                if (e + ast_mod.MethodExtra.key >= self.ast.extra_data.items.len) continue;
                const key = self.readNodeIdx(e, ast_mod.MethodExtra.key);
                if (!key.isNone() and self.ast.getNode(key).tag == .private_identifier) return true;
            },
            .property_definition => {
                if (!lower_pf) continue;
                const e = member.data.extra;
                if (e + ast_mod.PropertyExtra.key >= self.ast.extra_data.items.len) continue;
                const key = self.readNodeIdx(e, ast_mod.PropertyExtra.key);
                if (!key.isNone() and self.ast.getNode(key).tag == .private_identifier) return true;
            },
            .static_block => {
                if (lower_static_block) return true;
            },
            else => {},
        }
    }
    return false;
}

/// Static-block lowering hoists computed element keys into its class-expression
/// wrapper. Only those classes need that wrapper scope reserved before the
/// lowering creates the memo binding and reference.
pub fn classBodyHasStaticBlockComputedKey(self: *Transformer, body_idx: NodeIndex) bool {
    if (body_idx.isNone()) return false;
    const body_node = self.ast.getNode(body_idx);
    if (body_node.tag != .class_body) return false;

    const start = body_node.data.list.start;
    const len = body_node.data.list.len;
    if (start + len > self.ast.extra_data.items.len) return false;

    var has_static_block = false;
    var has_computed_key = false;
    var i: u32 = 0;
    while (i < len) : (i += 1) {
        const member = self.ast.getNode(@fromBackingInt(@intCast(self.ast.extra_data.items[start + i])));
        if (member.tag == .static_block) {
            has_static_block = true;
            continue;
        }

        const key: NodeIndex = switch (member.tag) {
            .method_definition => self.readNodeIdx(member.data.extra, ast_mod.MethodExtra.key),
            .property_definition => blk: {
                const flags = self.readU32(member.data.extra, ast_mod.PropertyExtra.flags);
                if ((flags & ast_mod.PropertyFlags.is_static) == 0) break :blk .none;
                break :blk self.readNodeIdx(member.data.extra, ast_mod.PropertyExtra.key);
            },
            else => .none,
        };
        if (!key.isNone() and self.ast.getNode(key).tag == .computed_property_key) has_computed_key = true;
    }
    return has_static_block and has_computed_key;
}

/// body 에 **낮춰야 할 public class field** 가 하나라도 있는지 (#4629).
///
/// 왜 probe 가 필요한가 — `unsupported.class_field` 만 보고 fast path 를 벗어나면
/// **필드가 없는 클래스까지** assign-semantics 경로로 끌려간다. 그 경로는 anonymous
/// class_expression + static block 같은 위상을 fast path 와 다르게 처리해서 산출물이
/// 깨졌다(`var x = class { static { this.y = 1 } }` → `var class{},…`). 옵션이 아니라
/// **body 가 실제로 그 멤버를 갖는지**로 진입을 결정한다 — `classBodyHasLowerableMember`
/// 와 같은 원칙이다.
pub fn classBodyHasPublicField(self: *Transformer, body_idx: NodeIndex) bool {
    if (body_idx.isNone()) return false;
    const body_node = self.ast.getNode(body_idx);
    if (body_node.tag != .class_body) return false;

    const start = body_node.data.list.start;
    const len = body_node.data.list.len;
    if (start + len > self.ast.extra_data.items.len) return false;

    var i: u32 = 0;
    while (i < len) : (i += 1) {
        const member = self.ast.getNode(@fromBackingInt(@intCast(self.ast.extra_data.items[start + i])));
        if (member.tag != .property_definition) continue;
        const e = member.data.extra;
        if (e + ast_mod.PropertyExtra.flags >= self.ast.extra_data.items.len) continue;
        const key = self.readNodeIdx(e, ast_mod.PropertyExtra.key);
        if (key.isNone()) continue;
        if (self.ast.getNode(key).tag == .private_identifier) continue; // private 은 별도 경로
        // `declare x: T` / `abstract x: T` 는 타입 전용이라 방출 자체가 없다.
        if (self.ast.isTypeOnlyMember(member)) continue;
        return true;
    }
    return false;
}

pub fn classBodyHasStaticPrivateMember(self: *Transformer, body_idx: NodeIndex, lower_methods: bool, lower_fields: bool) bool {
    if (body_idx.isNone()) return false;
    const body_node = self.ast.getNode(body_idx);
    if (body_node.tag != .class_body) return false;

    const start = body_node.data.list.start;
    const len = body_node.data.list.len;
    if (start + len > self.ast.extra_data.items.len) return false;

    var i: u32 = 0;
    while (i < len) : (i += 1) {
        const member = self.ast.getNode(@fromBackingInt(@intCast(self.ast.extra_data.items[start + i])));
        switch (member.tag) {
            .method_definition => {
                if (!lower_methods) continue;
                const e = member.data.extra;
                if (e + ast_mod.MethodExtra.flags >= self.ast.extra_data.items.len) continue;
                const flags = self.readU32(e, ast_mod.MethodExtra.flags);
                if ((flags & ast_mod.MethodFlags.is_static) == 0) continue;
                const key = self.readNodeIdx(e, ast_mod.MethodExtra.key);
                if (!key.isNone() and self.ast.getNode(key).tag == .private_identifier) return true;
            },
            .property_definition => {
                if (!lower_fields) continue;
                const e = member.data.extra;
                if (e + ast_mod.PropertyExtra.flags >= self.ast.extra_data.items.len) continue;
                const flags = self.readU32(e, ast_mod.PropertyExtra.flags);
                if ((flags & ast_mod.PropertyFlags.is_static) == 0) continue;
                const key = self.readNodeIdx(e, ast_mod.PropertyExtra.key);
                if (!key.isNone() and self.ast.getNode(key).tag == .private_identifier) return true;
            },
            else => {},
        }
    }

    return false;
}

pub fn wrapClassExprInIIFE(
    self: *Transformer,
    source_idx: NodeIndex,
    pre_stmts_a: []const NodeIndex,
    pre_stmts_b: []const NodeIndex,
    class_expr_node: NodeIndex,
    post_stmts: []const NodeIndex,
    new_name: NodeIndex,
    prepared_wrapper_scope: ScopeId,
    method_mappings: []const PrivateMethodMapping,
    field_mappings: []const Transformer.PrivateFieldMapping,
    span: Span,
) Error!NodeIndex {
    const wrapper_scope: ScopeId = if (self.semantic_edit_enabled)
        (if (prepared_wrapper_scope.isNone())
            try prepareClassExprWrapperScope(self, source_idx, new_name)
        else
            prepared_wrapper_scope)
    else
        .none;
    var decl_name = new_name;
    const generated_ret_name = decl_name.isNone();
    const ret_name_span: Span = if (generated_ret_name) blk: {
        const tmp_span = try es_helpers.makeTempVarSpan(self);
        decl_name = try es_helpers.makeSyntheticBinding(self, tmp_span);
        break :blk tmp_span;
    } else self.ast.getNode(decl_name).data.string_ref;
    // The generated class declaration below owns this name inside the wrapper
    // function. It is not a `var` temp for the surrounding function's hoister.
    // This also covers a name allocated earlier for an anonymous class with a
    // static private member.
    es_helpers.consumeTempVarSpan(self, ret_name_span);

    const ce = self.ast.getNode(class_expr_node).data.extra;
    const none = @backingInt(NodeIndex.none);
    const class_decl = try self.addExtraNode(.class_declaration, span, &.{
        @backingInt(decl_name), @backingInt(self.readNodeIdx(ce, 1)), @backingInt(self.readNodeIdx(ce, 2)),
        none,                   0,                                    0,
        self.readU32(ce, 6),    self.readU32(ce, 7),
    });
    if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(source_idx, class_decl);

    const class_binding_symbol_id: ?u32 = if (self.semantic_edit_enabled) blk: {
        if (self.getSymbolIdAt(decl_name)) |id| break :blk id;
        const id = try self.declareSyntheticInScope(decl_name, span, .class_decl, wrapper_scope) orelse
            return giveUp(self, "generated class wrapper name has no direct SymbolId", .{});
        break :blk @backingInt(id);
    } else null;
    if (generated_ret_name and self.semantic_edit_enabled) {
        es_helpers.markStandaloneLateSyntheticTemp(
            self,
            @fromBackingInt(@intCast(class_binding_symbol_id orelse return giveUp(self, "generated class wrapper has no exact SymbolId", .{}))),
            wrapper_scope,
        );
        // The source class may have had a name that was dropped before wrapping.
        // Its self entry now belongs to the generated binding.
        try self.class_self_symbol_map.put(self.allocator, @backingInt(source_idx), class_binding_symbol_id.?);
        (Transformer.WrapperClassSelf{
            .source_class = source_idx,
            .declaration = .none,
            .binding = decl_name,
            .symbol = class_binding_symbol_id.?,
            .wrapper_scope = wrapper_scope,
            .wrapper = .none,
        }).insert(self.allocator, &self.wrapper_class_self_bindings) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DuplicateSourceClass => return giveUp(self, "fresh class wrapper self source recorded twice", .{}),
        };
    }
    // Callers pass a slice of scratch, which the appends below can reallocate.
    const trailing_stmts = try self.allocator.dupe(NodeIndex, post_stmts);
    defer self.allocator.free(trailing_stmts);
    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);
    try self.scratch.appendSlice(self.allocator, pre_stmts_a);
    try self.scratch.appendSlice(self.allocator, pre_stmts_b);
    try self.scratch.append(self.allocator, class_decl);
    if (try @import("../static_class_capture.zig").takeDeclaration(self, self.current_class_name_node, span)) |capture|
        try self.scratch.append(self.allocator, capture);
    // An anonymous class now bound to a generated name restores its inferred
    // name before any static element runs (#5519).
    if (@import("../parameter_environment.zig").takeAnonymousClassName(self, source_idx)) |name| {
        if (!std.mem.eql(u8, self.ast.getText(ret_name_span), self.ast.getText(name)) and
            !try @import("../parameter_environment.zig").definesStaticNameBeforeFields(self, source_idx))
        {
            const ref = try wrapperClassRef(self, class_binding_symbol_id, ret_name_span, wrapper_scope, decl_name);
            try self.scratch.append(self.allocator, try @import("../parameter_environment.zig").classNameStatement(self, ref, name, wrapper_scope, span));
        }
    }
    try self.scratch.appendSlice(self.allocator, trailing_stmts);

    const ret_ref = try wrapperClassRef(self, class_binding_symbol_id, ret_name_span, wrapper_scope, decl_name);
    const return_stmt = try self.ast.addNode(.{
        .tag = .return_statement,
        .span = span,
        .data = .{ .unary = .{ .operand = ret_ref, .flags = 0 } },
    });
    try self.scratch.append(self.allocator, return_stmt);

    const body_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    const body_block = try self.ast.addNode(.{
        .tag = .block_statement,
        .span = span,
        .data = .{ .list = body_list },
    });

    const arrow = try self.addExtraNode(.arrow_function_expression, span, &.{
        none, @backingInt(body_block), 0,
    });
    if (self.semantic_edit_enabled) {
        try self.bindReservedFunctionOwner(wrapper_scope, arrow);
        if (self.wrapper_class_self_bindings.getPtr(source_idx)) |birth| {
            if (birth.source_class != source_idx or birth.symbol != class_binding_symbol_id or birth.binding != decl_name or
                birth.wrapper_scope != wrapper_scope or !birth.declaration.isNone() or !birth.wrapper.isNone())
                return giveUp(self, "fresh class wrapper self receipt changed during construction", .{});
            birth.declaration = class_decl;
            birth.wrapper = arrow;
            try self.wrapper_class_self_nodes.put(self.allocator, class_decl, source_idx);
            try self.wrapper_class_self_nodes.put(self.allocator, arrow, source_idx);
        }
        const result = try es_helpers.makeCallExpr(self, arrow, &.{}, span);
        try class_private_fields.PrivateFields(Transformer).trackPrivateMethodSymbols(
            self,
            result,
            method_mappings,
            field_mappings,
            wrapper_scope,
        );
        return result;
    }
    return es_helpers.makeCallExpr(self, arrow, &.{}, span);
}

/// The wrapper's class read follows the class-self identity selected by the
/// class transform, not an outer declaration node that may share its text.
fn wrapperClassRef(self: *Transformer, class_binding_symbol_id: ?u32, name_span: Span, wrapper_scope: ScopeId, decl_name: NodeIndex) Error!NodeIndex {
    if (class_binding_symbol_id) |raw_id| {
        const ref = try es_helpers.makeIdentifierRefFromSpan(self, name_span);
        try self.addSyntheticRefInScope(ref, @fromBackingInt(@intCast(raw_id)), wrapper_scope, .{ .read = true });
        return ref;
    }
    if (self.semantic_edit_enabled) return self.makeCurrentClassRefAtScope(name_span, wrapper_scope);
    return self.makeIdentifierRefWithSymbol(name_span, decl_name);
}

/// Reserve and attach the class-expression body scope before static postlude
/// references are built, so those references can be recorded in their actual
/// IIFE scope rather than the source class-body scope.
pub fn prepareClassExprWrapperScope(self: *Transformer, source_idx: NodeIndex, selected_name: NodeIndex) Error!ScopeId {
    if (!self.semantic_edit_enabled) return .none;
    const class_scope = self.outputOwnedScope(source_idx) orelse
        return giveUp(self, "private helper class expression has no source scope", .{});
    const parent = self.outputScopeParent(class_scope);
    const wrapper_scope = try self.reserveGeneratedFunctionScope(parent);
    // The helper variables of the class are declared around the wrapper.
    self.initializer_temps = @import("../class_strict_context.zig").initializerTemps(self, wrapper_scope, parent);
    try self.reparentGeneratedScope(class_scope, wrapper_scope);
    // This helper may run before visitClass installs the inner context.
    // A nested anonymous class must not move its enclosing class's self cell.
    // Match bindClassSelfStorage: exact output identity first, then the actual
    // producer's copied-owner origin; never inherit the ambient current cell.
    const source_raw = @backingInt(source_idx);
    var own_self = self.class_self_symbol_map.get(source_raw);
    if (own_self == null) {
        if (self.scope_owner_origins.get(source_raw)) |origin|
            own_self = self.class_self_symbol_map.get(origin);
    }
    // Dropping an unused source name can select a new, not-yet-declared
    // replacement. Its old source self remains in its original class frame.
    const selected_sid: ?u32 = if (selected_name.isNone()) null else self.getSymbolIdAt(selected_name);
    const selected_self: ?u32 = if (selected_sid != null and selected_sid == own_self) own_self else null;
    if (selected_self) |id| {
        const class_binding = self.ast.readExtraNode(self.ast.getNode(source_idx).data.extra, ast_mod.ClassExtra.name);
        const worklet = @import("../worklet_class_clone.zig");
        const move = worklet.prepareClassSelfStorageMove(self, source_idx, class_binding, @fromBackingInt(id), wrapper_scope) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return giveUp(self, "class expression worklet storage preflight rejected: {s}", .{@errorName(err)}),
        };
        defer if (move) |known| self.allocator.free(known.origins);
        try self.moveSymbolToOutputScope(id, wrapper_scope);
        if (move) |known| worklet.completeClassSelfStorageMove(self, known) catch |err|
            return giveUp(self, "class expression worklet storage handoff rejected: {s}", .{@errorName(err)});
    }
    return wrapper_scope;
}

pub fn shouldDropClassExprName(self: *Transformer, source_idx: NodeIndex, tag: Tag, name_idx: NodeIndex) bool {
    if (!self.options.minify_syntax) return false;
    if (self.options.keep_names) return false;
    if (tag != .class_expression) return false;
    if (name_idx.isNone()) return false;
    // A wrapper can revisit a declaration lowered to a named expression.
    // Its new name is the physical anchor of the declaration's inner SID.
    if (self.scope_owner_origins.get(@backingInt(source_idx))) |origin| {
        if (self.ast.nodes.items[origin].tag == .class_declaration) return false;
    }
    const node_i = @backingInt(name_idx);
    if (node_i >= self.symbol_ids.items.len) return false;
    const sym_id = self.symbol_ids.items[node_i] orelse return false;
    if (sym_id >= self.symbols.len) return false;
    return self.symbols[sym_id].reference_count == 0;
}

/// 클래스 멤버의 계산된 키에 바깥 super 문맥을 기록한다 (#4735). 키는 클래스 정의 시점에
/// 바깥에서 평가되므로 `super` 도 바깥 home(객체 리터럴 메서드·바깥 클래스)을 가리킨다.
/// 낮추기 경로마다 키를 방문하는 위치가 달라서, 키 노드와 그 안쪽 식 모두를 기록해
/// `visitNode` 가 어느 쪽을 방문하든 바깥 문맥으로 되돌린다. 같은 클래스를 여러 경로가
/// 다시 방문해도 먼저 기록한 (진짜 바깥) 문맥을 지킨다. 기록한 키는 `inserted` 에 모은다.
pub fn pushClassKeySuperContexts(self: *Transformer, class_idx: NodeIndex, inserted: *std.ArrayListUnmanaged(u32)) Error!void {
    const outer = self.saveSuperContext();
    if (outer.isEmpty()) return;
    const class_node = self.ast.getNode(class_idx);
    if (class_node.tag != .class_declaration and class_node.tag != .class_expression) return;
    const body_idx = self.readNodeIdx(class_node.data.extra, ast_mod.ClassExtra.body);
    if (body_idx.isNone()) return;
    const body_node = self.ast.getNode(body_idx);
    if (body_node.tag != .class_body) return;
    var members = self.ast.iterateExtraList(body_node.data.list);
    while (members.next()) |member| {
        const member_node = self.ast.getNode(member);
        switch (member_node.tag) {
            .method_definition, .property_definition, .accessor_property => {},
            else => continue,
        }
        const key = self.readNodeIdx(member_node.data.extra, 0);
        if (key.isNone()) continue;
        const key_node = self.ast.getNode(key);
        if (key_node.tag != .computed_property_key) continue;
        for ([_]NodeIndex{ key, key_node.data.unary.operand }) |target| {
            const entry = try self.class_key_super_contexts.getOrPut(self.allocator, @backingInt(target));
            if (entry.found_existing) continue;
            entry.value_ptr.* = outer;
            try inserted.append(self.allocator, @backingInt(target));
        }
    }
}

pub fn popClassKeySuperContexts(self: *Transformer, inserted: *std.ArrayListUnmanaged(u32)) void {
    for (inserted.items) |raw| _ = self.class_key_super_contexts.remove(raw);
    inserted.deinit(self.allocator);
}
