const std = @import("std");
const ast_mod = @import("../../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const token_mod = @import("../../lexer/token.zig");
const Span = token_mod.Span;
const transformer_mod = @import("../transformer.zig");
const Transformer = transformer_mod.Transformer;
const Error = Transformer.Error;
const es_helpers = @import("../es_helpers.zig");
const class_member_helpers = @import("class_member_helpers.zig");
const symbol_mod = @import("../../semantic/symbol.zig");
const ReferenceFlags = symbol_mod.ReferenceFlags;
const SymbolId = symbol_mod.SymbolId;
const ScopeId = @import("../../semantic/scope.zig").ScopeId;

const MemberDecoratorInfo = class_member_helpers.MemberDecoratorInfo;

/// Decorator lowering can synthesize class-name references from a binding node,
/// which has no source Reference row to clone. Record that edge explicitly.
fn makeClassNameReference(self: anytype, name_span: Span, source: NodeIndex, flags: ReferenceFlags) Error!NodeIndex {
    if (self.semantic_edit_enabled and !source.isNone() and self.ast.getNode(source).tag == .binding_identifier) {
        if (self.getSymbolIdAt(source)) |raw_id| {
            const ref = try es_helpers.makeIdentifierRefFromSpan(self, name_span);
            try self.addSyntheticRefInScope(ref, @fromBackingInt(@intCast(raw_id)), self.current_scope, flags);
            return ref;
        }
    }
    return self.makeIdentifierRefWithSymbol(name_span, source);
}

/// A decorator expression is emitted beside the class, not inside its inner
/// name environment. Transfer that exact self edge to the known outer binding
/// before assembling the call; same-spelled nested bindings keep their IDs.
/// `source_class` is the class node of the initial graph.
fn moveDecoratorExpression(self: *Transformer, source_class: NodeIndex, expression: NodeIndex, outer_binding: NodeIndex) Error!void {
    if (!self.semantic_edit_enabled or expression.isNone() or outer_binding.isNone()) return;
    const outer = self.getSymbolIdAt(outer_binding) orelse return;
    // An anonymous class has no inner name, but its decorators still leave its scope.
    const inner = self.current_class_self_symbol_id;
    if (inner == outer) return;
    // The initial graph records the declaration's lexical evaluation site.
    // ES5 lowering can already have moved the inner storage into its IIFE.
    const source_scope: ScopeId = @fromBackingInt(self.scope_owner_map.get(@backingInt(source_class)) orelse return);
    const target_scope = self.semantic_editor.?.symbols.items[outer].scope_id;
    var pending: std.ArrayList(NodeIndex) = .empty;
    defer pending.deinit(self.allocator);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(self.allocator);
    try pending.append(self.allocator, expression);
    while (pending.pop()) |idx| {
        if (idx.isNone()) continue;
        const entry = try seen.getOrPut(self.allocator, @backingInt(idx));
        if (entry.found_existing) continue;
        const editor = &self.semantic_editor.?;
        if (self.outputOwnedScope(idx)) |owned| {
            var frontier = owned;
            var hops: usize = 0;
            while (frontier != source_scope and frontier != target_scope and !frontier.isNone() and hops < editor.scopes.items.len) : (hops += 1) {
                const parent = editor.scopes.items[frontier.toIndex()].parent;
                if (parent == source_scope) {
                    try self.reparentGeneratedScope(frontier, target_scope);
                    break;
                }
                frontier = parent;
            }
        }
        const reference = editor.referenceForNode(idx) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.debug.panic("decorator expression lost its source Reference: {s}", .{@errorName(err)}),
        };
        if (reference) |ref| {
            if (!ref.flags.declare) {
                if (inner == @backingInt(ref.symbol_id)) {
                    try self.rebindOutputReference(idx, outer);
                    try self.trackExactOutputReference(idx, outer);
                }
                if (ref.scope_id == source_scope) {
                    if (self.tracked_runtime_helper_ref_index.contains(@backingInt(idx))) {
                        try self.relocateRuntimeHelperRef(idx, target_scope);
                    } else editor.moveReference(idx, target_scope, ref.stmt_idx, ref.scope_stmt_idx) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => std.debug.panic("decorator expression cannot move its source Reference: {s}", .{@errorName(err)}),
                    };
                }
            }
        }
        try @import("../../semantic/class_key_evaluation.zig").moveRead(self, source_scope, idx, target_scope);
        var children = @import("../../parser/ast_walk.zig").children(self.ast, self.ast.getNode(idx));
        while (children.next()) |child| try pending.append(self.allocator, child);
    }
}

/// experimentalDecorators: class/member decorator를 __decorateClass 호출로 변환.
pub fn transformExperimentalDecorators(
    self: *Transformer,
    source_idx: NodeIndex,
    node: Node,
    new_name: NodeIndex,
    name_old_idx: NodeIndex,
    anonymous_default_export_binding: NodeIndex,
    new_super: NodeIndex,
    new_body: NodeIndex,
    old_deco_start: u32,
    old_deco_len: u32,
    member_decos: []const MemberDecoratorInfo,
    /// Static fields, blocks and private descriptors, in source order. They
    /// are part of class definition: they run before any decorator (tsc).
    static_statements: []const NodeIndex,
    ctor_param_decos: []const NodeIndex,
    ctor_params: NodeList,
) Error!NodeIndex {
    const none = @backingInt(NodeIndex.none);
    // 헬퍼 정의가 transpile-only 모드에서도 inline 되도록 표식 (#2194).
    self.runtime_helpers.legacy_decorator = true;

    // class 이름 텍스트를 가져옴 (let Foo = class Foo {} 에 필요)
    const output_binding = if (!new_name.isNone()) new_name else anonymous_default_export_binding;
    const class_name_text = if (!output_binding.isNone()) blk: {
        const name_node = self.ast.getNode(output_binding);
        break :blk self.ast.getText(name_node.data.string_ref);
    } else null;

    // A class declaration has distinct outer and inner names in the semantic
    // graph. When a class decorator lowers it to `let Foo = class Foo {}`,
    // the emitted class-expression binding must keep the inner class-self ID;
    // the generated `let` below retains the source declaration's outer ID.
    var class_expr_name = new_name;
    if (self.semantic_edit_enabled and node.tag == .class_declaration and !name_old_idx.isNone() and class_name_text != null and
        (old_deco_len > 0 or ctor_param_decos.len > 0 or !anonymous_default_export_binding.isNone()))
    {
        if (self.class_self_symbol_map.get(@backingInt(source_idx))) |class_self_id| {
            const name_span = self.ast.getNode(new_name).data.string_ref;
            class_expr_name = try self.makeUserBinding(name_span, name_old_idx);
            try self.rebindOutputBinding(class_expr_name, class_self_id);
        }
    }

    // class node 생성 (decorator 없이)
    const empty_list = try self.ast.addNodeList(&.{});
    const class_node = try self.addExtraNode(.class_expression, node.span, &.{
        @backingInt(class_expr_name), @backingInt(new_super), @backingInt(new_body),
        none,                         0,                      0,
        empty_list.start, empty_list.len, // decorator 제거
    });
    if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(source_idx, class_node);

    // class decorator 또는 constructor param decorator가 있으면 → let Foo = class Foo {}; 로 변환
    if ((old_deco_len > 0 or ctor_param_decos.len > 0) and class_name_text != null) {
        // let Foo = class Foo {};
        const name_span = self.ast.getNode(output_binding).data.string_ref;
        const var_name = if (!anonymous_default_export_binding.isNone())
            anonymous_default_export_binding
        else
            try self.makeUserBinding(name_span, name_old_idx);
        const class_reference_origin = if (!anonymous_default_export_binding.isNone())
            anonymous_default_export_binding
        else
            name_old_idx;
        // variable_declarator: extra = [name, type_ann, init_val]
        const declarator = try self.addExtraNode(.variable_declarator, node.span, &.{
            @backingInt(var_name),
            @backingInt(NodeIndex.none), // type_ann
            @backingInt(class_node), // init_val
        });
        const decl_list = try self.ast.addNodeList(&.{declarator});
        const var_decl = try self.addExtraNode(.variable_declaration, node.span, &.{
            1, decl_list.start, decl_list.len, // 1 = let
        });

        // pending_nodes에 let 선언 추가 (visitExtraList가 class 노드 앞에 삽입)
        try self.pending_nodes.append(self.allocator, var_decl);
        try self.pending_nodes.appendSlice(self.allocator, static_statements);

        // member decorator 호출: __decorateClass([dec], Foo.prototype, "name", kind)
        for (member_decos) |md| {
            const call_stmt = try buildDecorateClassMemberCall(self, source_idx, name_span, class_reference_origin, md);
            try self.pending_nodes.append(self.allocator, call_stmt);
        }

        // class + constructor param decorator 호출: Foo = __decorateClass([...paramDecos, ...classDecos], Foo)
        const class_deco_stmt = try buildDecorateClassCall(
            self,
            source_idx,
            name_span,
            class_reference_origin,
            old_deco_start,
            old_deco_len,
            ctor_param_decos,
            ctor_params,
        );
        try self.pending_nodes.append(self.allocator, class_deco_stmt);

        return .none;
    }

    // class decorator가 없고 member decorator만 있는 경우
    // pending_nodes는 child 앞에 삽입되므로, class 노드도 pending에 넣고
    // decorator 호출을 그 뒤에 추가한 후 .none을 반환한다.
    if (member_decos.len > 0 and class_name_text != null) {
        const name_span = self.ast.getNode(output_binding).data.string_ref;

        // 익명 default class는 export binding과 class-self binding이 다르므로
        // `let C = class C {}`를 내보내고 바깥 binding으로 멤버 decorator를 호출한다.
        if (!anonymous_default_export_binding.isNone()) {
            const declarator = try self.addExtraNode(.variable_declarator, node.span, &.{
                @backingInt(anonymous_default_export_binding),
                @backingInt(NodeIndex.none),
                @backingInt(class_node),
            });
            const decl_list = try self.ast.addNodeList(&.{declarator});
            const var_decl = try self.addExtraNode(.variable_declaration, node.span, &.{
                1, decl_list.start, decl_list.len,
            });
            try self.pending_nodes.append(self.allocator, var_decl);
            try self.pending_nodes.appendSlice(self.allocator, static_statements);
            for (member_decos) |md| {
                const call_stmt = try buildDecorateClassMemberCall(
                    self,
                    source_idx,
                    name_span,
                    anonymous_default_export_binding,
                    md,
                );
                try self.pending_nodes.append(self.allocator, call_stmt);
            }
            return .none;
        }

        // class 노드를 pending에 추가
        const class_result = try self.addExtraNode(node.tag, node.span, &.{
            @backingInt(new_name), @backingInt(new_super), @backingInt(new_body),
            none,                  0,                      0,
            empty_list.start, empty_list.len, // decorator 제거
        });
        if (self.semantic_edit_enabled) try self.remapCopiedScopeOwner(source_idx, class_result);
        try @import("../native_private_field_certificate.zig").record(self, .class_copy, source_idx, class_result);
        try self.pending_nodes.append(self.allocator, class_result);
        try self.pending_nodes.appendSlice(self.allocator, static_statements);

        for (member_decos) |md| {
            const call_stmt = try buildDecorateClassMemberCall(self, source_idx, name_span, name_old_idx, md);
            try self.pending_nodes.append(self.allocator, call_stmt);
        }

        return .none;
    }

    // decorator가 없는 경우
    // static 문장이 있으면 class를 pending에 넣고 그 뒤에 추가
    if (static_statements.len > 0) {
        const class_result = try self.addExtraNode(node.tag, node.span, &.{
            @backingInt(new_name), @backingInt(new_super), @backingInt(new_body),
            none,                  0,                      0,
            empty_list.start,      empty_list.len,
        });
        try self.pending_nodes.append(self.allocator, class_result);
        try self.pending_nodes.appendSlice(self.allocator, static_statements);
        return .none;
    }

    return self.addExtraNode(node.tag, node.span, &.{
        @backingInt(new_name), @backingInt(new_super), @backingInt(new_body),
        none,                  0,                      0,
        empty_list.start,      empty_list.len,
    });
}

/// __decorateClass([dec1, dec2], Foo.prototype, "methodName", kind) 호출문 생성
pub fn buildDecorateClassMemberCall(
    self: *Transformer,
    source_class: NodeIndex,
    class_name_span: Span,
    class_name_old_idx: NodeIndex,
    md: MemberDecoratorInfo,
) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };

    // callee: __decorateClass (#1621: minify 시 $dC 축약)
    // ES5 class lowering calls this builder directly, without passing through
    // transformExperimentalDecorators. Record the helper at its actual use.
    self.runtime_helpers.legacy_decorator = true;
    const callee = try es_helpers.makeRuntimeHelperRef(self, "__decorateClass");

    // arg1: [dec1, dec2, ..., __metadata("design:type", Function), ...]
    var deco_items: std.ArrayList(NodeIndex) = .empty;
    defer deco_items.deinit(self.allocator);
    for (md.decorators) |expression| try moveDecoratorExpression(self, source_class, expression, class_name_old_idx);
    try deco_items.appendSlice(self.allocator, md.decorators);
    // emitDecoratorMetadata: __metadata 호출 추가
    try self.appendMemberMetadata(&deco_items, md.params, md.member);
    const deco_array_list = try self.ast.addNodeList(deco_items.items);
    const deco_array = try self.ast.addNode(.{
        .tag = .array_expression,
        .span = zero_span,
        .data = .{ .list = deco_array_list },
    });

    // arg2: Foo.prototype (instance) or Foo (static)
    const class_ref = try makeClassNameReference(self, class_name_span, class_name_old_idx, .{ .read = true });
    const target = if (!md.is_static) blk: {
        const proto_id = try es_helpers.makePropertyName(self, "prototype");
        const me = try self.ast.addExtras(&.{ @backingInt(class_ref), @backingInt(proto_id), 0 });
        break :blk try self.ast.addNode(.{
            .tag = .static_member_expression,
            .span = zero_span,
            .data = .{ .extra = me },
        });
    } else class_ref;

    // arg3: "methodName" 또는 computed key expression
    const key_node = self.ast.getNode(md.key);
    const key_string = if (key_node.tag == .computed_property_key)
        // computed key: [expr] → 그대로 expression 전달
        key_node.data.unary.operand
    else blk: {
        // 일반 key: identifier/string → 따옴표로 감싼 문자열 리터럴
        const key_text = self.ast.getText(key_node.data.string_ref);
        var quoted_buf: [256]u8 = undefined;
        quoted_buf[0] = '"';
        const copy_len = @min(key_text.len, quoted_buf.len - 2);
        @memcpy(quoted_buf[1 .. 1 + copy_len], key_text[0..copy_len]);
        quoted_buf[1 + copy_len] = '"';
        const quoted_span = try self.ast.addString(quoted_buf[0 .. 2 + copy_len]);
        break :blk try self.ast.addNode(.{
            .tag = .string_literal,
            .span = quoted_span,
            .data = .{ .string_ref = quoted_span },
        });
    };

    // arg4: kind (1=method, 2=property) — string_table에 숫자 텍스트 저장
    const kind_text = if (md.kind == 1) "1" else "2";
    const kind_span = try self.ast.addString(kind_text);
    const kind_node = try self.ast.addNode(.{
        .tag = .numeric_literal,
        .span = kind_span,
        .data = .{ .number_bytes = @bitCast(@as(f64, @floatFromInt(md.kind))) },
    });

    const args = try self.ast.addNodeList(&.{ deco_array, target, key_string, kind_node });
    const call = try self.addExtraNode(.call_expression, zero_span, &.{
        @backingInt(callee), args.start, args.len, 0,
    });
    return self.ast.addNode(.{
        .tag = .expression_statement,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = call, .flags = 0 } },
    });
}

/// Foo = __decorateClass([...classDecos, ...ctorParamDecos], Foo) 호출문 생성 (class + constructor param decorator)
pub fn buildDecorateClassCall(
    self: *Transformer,
    source_class: NodeIndex,
    class_name_span: Span,
    class_name_old_idx: NodeIndex,
    old_deco_start: u32,
    old_deco_len: u32,
    ctor_param_decos: []const NodeIndex,
    ctor_params: NodeList,
) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };

    // callee: __decorateClass (#1621: minify 시 $dC 축약)
    self.runtime_helpers.legacy_decorator = true;
    const callee = try es_helpers.makeRuntimeHelperRef(self, "__decorateClass");

    // arg1: [...classDecos, ...ctorParamDecos]
    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);

    // class decorators
    if (old_deco_len > 0) {
        var deco_i: u32 = 0;
        while (deco_i < old_deco_len) : (deco_i += 1) {
            const raw_idx = self.ast.extra_data.items[old_deco_start + deco_i];
            const expression = try self.visitDecoratorExpression(raw_idx);
            try moveDecoratorExpression(self, source_class, expression, class_name_old_idx);
            try self.scratch.append(self.allocator, expression);
        }
    }

    // The constructor's parameter decorators follow, as tsc lists them.
    for (ctor_param_decos) |param_deco| {
        try moveDecoratorExpression(self, source_class, param_deco, class_name_old_idx);
        try self.scratch.append(self.allocator, param_deco);
    }

    // emitDecoratorMetadata: constructor paramtypes 추가
    if (self.options.emit_decorator_metadata and ctor_params.len > 0) {
        var meta_list: std.ArrayList(NodeIndex) = .empty;
        defer meta_list.deinit(self.allocator);
        try self.appendClassMetadata(&meta_list, ctor_params);
        for (meta_list.items) |meta| {
            try self.scratch.append(self.allocator, meta);
        }
    }

    const deco_array_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    const deco_array = try self.ast.addNode(.{
        .tag = .array_expression,
        .span = zero_span,
        .data = .{ .list = deco_array_list },
    });

    // arg2: Foo
    const class_ref = try makeClassNameReference(self, class_name_span, class_name_old_idx, .{ .read = true });

    const args = try self.ast.addNodeList(&.{ deco_array, class_ref });
    const call = try self.addExtraNode(.call_expression, zero_span, &.{
        @backingInt(callee), args.start, args.len, 0,
    });

    // Foo = __decorateClass([dec], Foo)
    const lhs = try makeClassNameReference(self, class_name_span, class_name_old_idx, .{ .write = true });
    const decorated_class_alias = @import("../decorated_class_alias.zig");
    const replacement = if (decorated_class_alias.find(self, source_class)) |alias|
        try decorated_class_alias.assign(self, alias, call, self.current_scope)
    else
        call;
    const assign = try self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = zero_span,
        .data = .{ .binary = .{ .left = lhs, .right = replacement, .flags = 0 } },
    });
    return self.ast.addNode(.{
        .tag = .expression_statement,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = assign, .flags = 0 } },
    });
}

test "legacy decorator self reference transfers to outer identity before finalization" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try @import("../../lexer/scanner.zig").Scanner.init(allocator, "class Box { method(@(Box.decorate((function named(Box){return Box;}),()=>Box)) value) {} }");
    var parser = @import("../../parser/parser.zig").Parser.init(allocator, &scanner);
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = @import("../../semantic/analyzer.zig").SemanticAnalyzer.init(allocator, &parser.ast);
    try analyzer.analyze();
    var class: NodeIndex = .none;
    var expression: NodeIndex = .none;
    var named: NodeIndex = .none;
    var arrow: NodeIndex = .none;
    for (parser.ast.nodes.items, 0..) |node, raw| switch (node.tag) {
        .class_declaration => class = @fromBackingInt(@intCast(raw)),
        .decorator => expression = node.data.unary.operand,
        .function_expression => named = @fromBackingInt(@intCast(raw)),
        .arrow_function_expression => arrow = @fromBackingInt(@intCast(raw)),
        else => {},
    };
    const binding = parser.ast.readExtraNode(parser.ast.getNode(class).data.extra, ast_mod.ClassExtra.name);
    const outer = analyzer.symbol_ids.items[@backingInt(binding)].?;
    const inner = analyzer.class_self_symbol_map.get(@backingInt(class)).?;
    const source_scope = analyzer.symbols.items[inner].scope_id;
    const target_scope = analyzer.symbols.items[outer].scope_id;
    var transformer = try Transformer.init(allocator, &parser.ast, .{ .experimental_decorators = true });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    transformer.current_class_self_symbol_id = inner;
    transformer.current_scope = target_scope;
    transformer.semantic_editor = try @import("../../semantic/editor.zig").SemanticEditor.init(
        allocator,
        transformer.ast,
        transformer.symbols,
        transformer.scopes,
        transformer.scope_maps,
        transformer.scope_owner_map,
        transformer.references,
        transformer.symbol_ids.items,
        transformer.helper_scope_map,
    );
    try moveDecoratorExpression(&transformer, class, expression, binding);
    const editor = &transformer.semantic_editor.?;
    var transferred: usize = 0;
    var shadow_controls: usize = 0;
    for (analyzer.references.items) |reference| {
        if (reference.flags.declare) continue;
        const current = (try editor.referenceForNode(reference.node_index)).?;
        if (@backingInt(reference.symbol_id) == inner) {
            try std.testing.expectEqual(outer, @backingInt(current.symbol_id));
            try std.testing.expectEqual(reference.flags, current.flags);
            try std.testing.expectEqual(outer, transformer.getSymbolIdAt(reference.node_index).?);
            if (reference.scope_id == source_scope) try std.testing.expectEqual(target_scope, current.scope_id) else try std.testing.expectEqual(reference.scope_id, current.scope_id);
            transferred += 1;
        } else {
            try std.testing.expectEqual(reference.symbol_id, current.symbol_id);
            shadow_controls += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), transferred);
    try std.testing.expectEqual(@as(usize, 1), shadow_controls);
    const named_scope = transformer.outputOwnedScope(named).?;
    const arrow_scope = transformer.outputOwnedScope(arrow).?;
    try std.testing.expectEqual(target_scope, editor.scopes.items[arrow_scope.toIndex()].parent);
    const name_environment = editor.scopes.items[named_scope.toIndex()].parent;
    try std.testing.expectEqual(target_scope, editor.scopes.items[name_environment.toIndex()].parent);
}

test "legacy parameter decorator relocation keeps one exact source read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try @import("../../lexer/scanner.zig").Scanner.init(a, "const __decorateClass=7,__decorateParam=8,__metadata=9,__defProp2=10; const events:Record<string,number>={class:0,property:0,method:0,parameter:0,computed:0}; function classDec(target:any):any{events.class++;return target;} function propertyDec(target:any,key:string):void{events.property++;} function methodDec(target:any,key:string,descriptor:PropertyDescriptor):PropertyDescriptor{events.method++;const original=descriptor.value;descriptor.value=function(...args:any[]){return original.apply(this,args)+1;};return descriptor;} function parameterDec(target:any,key:string,index:number):void{events.parameter++;} function computedKey():string{events.computed++;return 'computed';} @classDec class Example{@propertyDec value:number=2; @methodDec method(@parameterDec first:number,value:number):number{return(first??0)+value+40;} @methodDec [computedKey()]():number{return 2;} static self():typeof Example{return Example;}} console.log(new Example().value,new Example().method(undefined,3),new Example().computed(),Example.self()===Example,events.class,events.property,events.method,events.parameter,events.computed,__decorateClass,__decorateParam,__metadata,__defProp2);");
    var parser = @import("../../parser/parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = @import("../../semantic/analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    var expression: NodeIndex = .none;
    for (parser.ast.nodes.items) |node| {
        if (node.tag != .decorator) continue;
        const operand = node.data.unary.operand;
        const value = parser.ast.getNode(operand);
        if (value.tag == .identifier_reference and std.mem.eql(u8, parser.ast.identifierNameText(value), "parameterDec")) expression = operand;
    }
    try std.testing.expect(!expression.isNone());
    const sid = analyzer.symbol_ids.items[@backingInt(expression)].?;
    var original_flags: ?ReferenceFlags = null;
    for (analyzer.references.items) |ref| {
        if (ref.node_index == expression) original_flags = ref.flags;
    }
    try std.testing.expect(original_flags != null);
    var transformer = try Transformer.init(a, &parser.ast, .{ .experimental_decorators = true });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    const output = try transformer.transform();
    var before_finish_count: usize = 0;
    for (transformer.semantic_editor.?.references.items) |ref| {
        if (ref.node_index != expression) continue;
        before_finish_count += 1;
        try std.testing.expectEqual(sid, @backingInt(ref.symbol_id));
        try std.testing.expectEqual(original_flags.?, ref.flags);
        try std.testing.expectEqual(@as(u32, 0), @backingInt(ref.scope_id));
    }
    try std.testing.expectEqual(@as(usize, 1), before_finish_count);
    const edited = (try transformer.finishSemanticEdit()).?;
    var count: usize = 0;
    for (edited.references) |ref| {
        if (ref.node_index != expression) continue;
        count += 1;
        try std.testing.expectEqual(sid, @backingInt(ref.symbol_id));
        try std.testing.expectEqual(@as(u32, 0), @backingInt(ref.scope_id));
    }
    try std.testing.expectEqual(@as(usize, 1), count);
    // The consumed metadata edge must be absent, independently of whether
    // the old semantic graph is retained or a fresh analyzer is requested.
    const contexts = try @import("../../semantic/statement_coordinates.zig").collect(a, transformer.ast, output);
    const expected = contexts[@backingInt(expression)].?;
    try std.testing.expect(expected.stmt_idx != @import("../../semantic/symbol.zig").Reference.NO_STMT);
    var fresh = @import("../../semantic/analyzer.zig").SemanticAnalyzer.init(a, transformer.ast);
    fresh.enable_stmt_info = true;
    fresh.enable_exact_declaration_anchors = true;
    try fresh.analyze();
    var fresh_count: usize = 0;
    for (fresh.references.items) |ref| {
        if (ref.node_index != expression) continue;
        fresh_count += 1;
        try std.testing.expectEqual(@as(u32, 0), @backingInt(ref.scope_id));
        try std.testing.expectEqual(original_flags.?, ref.flags);
        try std.testing.expectEqual(expected.stmt_idx, ref.stmt_idx);
        try std.testing.expectEqual(expected.scope_stmt_idx, ref.scope_stmt_idx);
        try std.testing.expectEqual(fresh.symbol_ids.items[@backingInt(expression)].?, @backingInt(ref.symbol_id));
    }
    try std.testing.expectEqual(@as(usize, 1), fresh_count);
}

test {
    _ = @import("../legacy_assignment_field_certificate.zig");
}
