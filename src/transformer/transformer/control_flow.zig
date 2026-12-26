//! Control-flow visitor helpers for Transformer.

const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const ast_mod = @import("../../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const token_mod = @import("../../lexer/token.zig");
const Span = token_mod.Span;
const es2015_block_scoping = @import("../es2015_block_scoping.zig");
const es2015_class = @import("../es2015_class.zig");
const es2015_destructuring = @import("../es2015_destructuring.zig");
const es_helpers = @import("../es_helpers.zig");
const ast_walk = @import("../../parser/ast_walk.zig");
const transformer_mod = @import("../transformer.zig");
const Transformer = transformer_mod.Transformer;
const Error = Transformer.Error;

fn makeEmptyStatement(self: *Transformer, span: Span) Error!NodeIndex {
    return self.ast.addNode(.{
        .tag = .empty_statement,
        .span = span,
        .data = .{ .none = 0 },
    });
}

fn ensureStatementBody(self: *Transformer, original_idx: NodeIndex, visited_idx: NodeIndex, parent_span: Span) Error!NodeIndex {
    if (!visited_idx.isNone()) return visited_idx;
    const span = if (!original_idx.isNone()) self.ast.getNode(original_idx).span else parent_span;
    return makeEmptyStatement(self, span);
}

/// 함수 경계를 넘지 않고 `yield` 식이 있는지.
fn bodyHasYield(self: *Transformer, root: NodeIndex) bool {
    return @import("../loop_await_driver.zig").hasSuspension(self, root, .yield_expression) catch true;
}

/// `arguments`, `new.target` and `super` in the body are those of the function around the loop.
fn visitExtractedLoopBody(self: *Transformer, body: NodeIndex) Error!NodeIndex {
    const saved = .{ self.in_extracted_fn_body, self.current_super_in_extracted_fn, self.current_super_is_static };
    self.in_extracted_fn_body = true;
    self.current_super_in_extracted_fn = true;
    if (self.current_method_is_static) self.current_super_is_static = true;
    defer self.in_extracted_fn_body, self.current_super_in_extracted_fn, self.current_super_is_static = saved;
    return self.visitNode(body);
}

/// Variables that the transform makes for each round, in a body that stays a block.
fn prepareNativeLoopBody(self: *Transformer, body: *NodeIndex) Error!void {
    _ = try @import("../retained_class_keys.zig").prepareLoopBody(self, body);
    try @import("../object_super.zig").prepareLoopBody(self, body);
}

/// What a loop body needs that becomes a function of its own.
const BodySuspension = struct {
    awaits: bool = false,
    /// The body becomes a generator, and the loop runs it with `yield*`. An async generator is lowered
    /// wherever `let` is, and its `await` is a `yield` by then.
    yields: bool = false,

    fn of(self: *Transformer, body: NodeIndex, head_names: usize) BodySuspension {
        // 헤더 let 은 리네임될 수 있어 방문 안 한 본문과 이름이 어긋난다 (#4722 → #4746).
        const names_match = head_names == 0 or self.semantic_edit_enabled or !self.options.unsupported.generator;
        if (names_match and bodyHasYield(self, body)) return .{ .yields = true };
        return .{ .awaits = es2015_block_scoping.ES2015BlockScoping(Transformer).hasAwaitExpression(self, body) };
    }

    /// Where the function stands: in front of the loop, outside of the scope that the loop itself may have.
    /// The temporaries from `start` on belong to the function. A body that is visited later has none yet.
    fn temps(s: BodySuspension, self: *Transformer, start: u32) ?u32 {
        return if (s.yields and self.options.unsupported.generator) null else start;
    }

    fn parentScope(s: BodySuspension, self: *Transformer, loop: NodeIndex) ScopeId {
        if (!s.yields) return .none;
        return if (self.outputOwnedScope(loop) == self.current_scope) self.outputScopeParent(self.current_scope) else self.current_scope;
    }

    fn visit(s: BodySuspension, self: *Transformer, body: NodeIndex) Error!NodeIndex {
        // 이 본문은 `_loop` 클로저로 추출된다 — 안쪽에서 바깥 라벨은 경계 너머다 (#4722).
        try self.label_scope.append(self.allocator, null);
        defer _ = self.label_scope.pop();
        if (s.yields) {
            // A generator that is lowered later visits the body once, then.
            if (self.options.unsupported.generator) return body;
            return visitExtractedLoopBody(self, body);
        }
        self.pending_loop_extraction_depth += 1;
        defer self.pending_loop_extraction_depth -= 1;
        return visitExtractedLoopBody(self, body);
    }
};

pub const LoopCapture = struct {
    names: std.ArrayList([]const u8) = .empty,
    var_names: std.ArrayList([]const u8) = .empty,
    /// `var_names` 와 같은 순서의 원래 바인딩 노드 (#4760).
    var_bindings: std.ArrayList(NodeIndex) = .empty,
    /// 헤더가 아니라 본문 선언 때문에 추출해야 하는지(헤더 let 이 없는 루프도 추출하게 한다).
    body_captured: bool = false,
    /// The transform makes a variable in the body that a closure reads later.
    made_captured: bool = false,

    pub fn init(self: *Transformer, head_names: []const []const u8, loop_body: *NodeIndex) Error!LoopCapture {
        const BlockScoping = es2015_block_scoping.ES2015BlockScoping(Transformer);
        var c: LoopCapture = .{};
        errdefer c.deinit(self);
        c.made_captured = try @import("../retained_class_keys.zig").prepareLoopBody(self, loop_body) or
            @import("../object_super.zig").needsHomePerRound(self, loop_body.*);
        const body = loop_body.*;
        try c.names.appendSlice(self.allocator, head_names);
        try BlockScoping.collectLoopBodyLexicalNames(self, body, false, &c.names);
        if (c.names.items.len > head_names.len) {
            c.body_captured = BlockScoping.hasCapturedClosure(self, body, c.names.items[head_names.len..]);
        }
        c.body_captured = c.body_captured or c.made_captured;
        try BlockScoping.collectLoopBodyVarBindings(self, body, &c.var_bindings);
        for (c.var_bindings.items) |binding| try c.var_names.append(self.allocator, try self.decodedName(self.ast.getText(self.ast.getNode(binding).span)));
        return c;
    }

    pub fn deinit(c: *LoopCapture, self: *Transformer) void {
        c.names.deinit(self.allocator);
        c.var_names.deinit(self.allocator);
        c.var_bindings.deinit(self.allocator);
    }
};

fn findBindingWithSymbol(self: *Transformer, root: NodeIndex, raw_id: u32) Error!NodeIndex {
    if (root.isNone()) return .none;
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(self.allocator);
    try stack.append(self.allocator, root);
    while (stack.pop()) |idx| {
        if (idx.isNone()) continue;
        const raw = @backingInt(idx);
        if (raw >= self.ast.nodes.items.len or seen.contains(raw)) continue;
        try seen.put(self.allocator, raw, {});
        const node = self.ast.getNode(idx);
        if (node.tag == .binding_identifier and self.getSymbolIdAt(idx) == @as(?u32, raw_id)) return idx;
        var children = ast_walk.children(self.ast, node);
        while (children.next()) |child| try stack.append(self.allocator, child);
    }
    return .none;
}

fn findLoopCallbackParameter(self: *Transformer, function: NodeIndex, raw_id: u32) NodeIndex {
    const node = self.ast.getNode(function);
    if (node.tag != .function_expression and node.tag != .function_declaration) return .none;
    var params = self.ast.iterateExtraList(self.ast.functionParamsList(node));
    while (params.next()) |formal_idx| {
        const formal = self.ast.getNode(formal_idx);
        if (formal.tag != .formal_parameter) continue;
        const binding = self.readNodeIdx(formal.data.extra, 0);
        if (!binding.isNone() and self.ast.getNode(binding).tag == .binding_identifier and
            self.getSymbolIdAt(binding) == @as(?u32, raw_id)) return binding;
    }
    return .none;
}

pub fn recordLoopHead(self: *Transformer, storage_id: u32, binding: NodeIndex) Error!void {
    const heads = try self.loop_head_bindings.getOrPut(self.allocator, storage_id);
    if (!heads.found_existing) heads.value_ptr.* = .empty;
    try heads.value_ptr.append(self.allocator, binding);
}

/// Gives the head variables in `body` a symbol of their own if they share it with a loop outside
/// of `body`, which is about to become a function with the scope `owner`. Returns whether it did.
pub fn separateLoopHeads(self: *Transformer, storage_id: u32, declared: []const NodeIndex, body: NodeIndex, owner: ScopeId) Error!bool {
    const heads = self.loop_head_bindings.getPtr(storage_id) orelse return false;
    var inside: std.ArrayList(NodeIndex) = .empty;
    defer inside.deinit(self.allocator);
    var outside: usize = 0;
    for (heads.items) |binding| {
        if (std.mem.indexOfScalar(NodeIndex, declared, binding) != null) try inside.append(self.allocator, binding) else outside += 1;
    }
    if (outside == 0 or inside.items.len == 0) return false;
    var kept: usize = 0;
    for (heads.items) |binding| {
        if (std.mem.indexOfScalar(NodeIndex, inside.items, binding) != null) continue;
        heads.items[kept] = binding;
        kept += 1;
    }
    heads.shrinkRetainingCapacity(kept);
    for (inside.items) |binding| {
        const own = try self.splitOutputBindingAsVar(binding, storage_id, owner, self.ast.getNode(binding).span);
        try recordLoopHead(self, own, binding);
        try rebindLoopStorageReferences(self, body, storage_id, own);
    }
    return true;
}

pub fn rebindLoopStorageReferences(self: *Transformer, root: NodeIndex, source_id: u32, storage_id: u32) Error!void {
    if (root.isNone()) return;
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(self.allocator);
    try stack.append(self.allocator, root);
    while (stack.pop()) |idx| {
        if (idx.isNone()) continue;
        const raw = @backingInt(idx);
        if (raw >= self.ast.nodes.items.len or seen.contains(raw)) continue;
        try seen.put(self.allocator, raw, {});
        const node = self.ast.getNode(idx);
        if ((node.tag == .identifier_reference or node.tag == .assignment_target_identifier) and
            self.getSymbolIdAt(idx) == @as(?u32, source_id))
        {
            try self.rebindOutputReference(idx, storage_id);
        }
        var children = ast_walk.children(self.ast, node);
        while (children.next()) |child| try stack.append(self.allocator, child);
    }
}

/// A captured `for (let/const x...)` becomes an outer storage variable plus
/// one callback parameter per iteration. Keep their emitted identities apart.
fn splitCapturedLoopHeaderSymbols(
    self: *Transformer,
    header_roots: []const NodeIndex,
    lexical_bindings: []const NodeIndex,
    loop_function: NodeIndex,
    span: Span,
) Error!void {
    if (!self.semantic_edit_enabled) return;
    const parent_scope = if (self.current_scope.isNone())
        self.programScope()
    else
        self.outputScopeParent(self.current_scope);
    const function_scope = self.outputOwnedScope(loop_function) orelse
        try self.addGeneratedFunctionScope(parent_scope, loop_function);
    if (function_scope.isNone()) return;
    try self.reparentGeneratedBodyScopes(self.current_scope, function_scope, loop_function);
    if (lexical_bindings.len == 0) return;
    const storage_scope = self.nearestVarScope(parent_scope);
    if (storage_scope.isNone()) return giveUp(self, "captured loop storage has no output var scope", .{});

    for (lexical_bindings) |source_binding| {
        const source_id = self.getSymbolIdAt(source_binding) orelse continue;
        var output_binding: NodeIndex = .none;
        for (header_roots) |root| {
            output_binding = try findBindingWithSymbol(self, root, source_id);
            if (!output_binding.isNone()) break;
        }
        if (output_binding.isNone()) continue;
        const parameter = findLoopCallbackParameter(self, loop_function, source_id);
        if (parameter.isNone()) continue;

        const storage_id = try self.splitOutputBindingAsVar(output_binding, source_id, storage_scope, span);
        try recordLoopHead(self, storage_id, output_binding);
        for (header_roots) |root| try rebindLoopStorageReferences(self, root, source_id, storage_id);
        try self.relocateOutputSymbolAs(source_id, function_scope, parameter);
    }
}

fn collectActiveLoopHeaderNames(self: *Transformer, names: []const []const u8, bindings: []const NodeIndex, out: *std.ArrayList([]const u8)) Error!void {
    for (names, 0..) |name, i| {
        const renamed = if (i < bindings.len) self.renamedNameOf(bindings[i]) else null;
        try out.append(self.allocator, renamed orelse name);
    }
}

/// if-statement 의 then/else body 는 문법상 반드시 Statement 여야 한다.
/// `--drop=console` 같은 pass 가 body expression_statement 를 `.none` 으로 지워도
/// list context 처럼 제거하면 `if(cond)else ...` 가 되므로 empty_statement 로 보존한다.
pub fn visitIfStatement(self: *Transformer, idx: NodeIndex, node: Node) Error!NodeIndex {
    const t = node.data.ternary;
    const new_test = try self.visitNode(t.a);
    const raw_then = try self.visitNode(t.b);
    const new_then = try ensureStatementBody(self, t.b, raw_then, node.span);
    const raw_else = try self.visitNode(t.c);
    const new_else = if (t.c.isNone())
        raw_else
    else
        try ensureStatementBody(self, t.c, raw_else, node.span);
    if (new_test == t.a and new_then == t.b and new_else == t.c and self.keepsNode(idx)) return idx;
    return self.ast.addNode(.{
        .tag = .if_statement,
        .span = node.span,
        .data = .{ .ternary = .{ .a = new_test, .b = new_then, .c = new_else } },
    });
}

/// while/do/with/labeled 처럼 `binary.right` 가 Statement body 인 노드 전용 visitor.
/// body 가 drop 되어도 빈 statement 를 남겨 syntactic boundary 를 유지한다.
pub fn visitBinaryStatementBody(self: *Transformer, idx: NodeIndex) Error!NodeIndex {
    const node = self.ast.getNode(idx);
    const old_left = node.data.binary.left;
    const old_right = node.data.binary.right;
    const new_left = try self.visitNode(old_left);
    const raw_right = try self.visitNode(old_right);
    const new_right = try ensureStatementBody(self, old_right, raw_right, node.span);
    if (new_left == old_left and new_right == old_right) return idx;
    return self.ast.addNode(.{
        .tag = node.tag,
        .span = node.span,
        .data = .{ .binary = .{
            .left = new_left,
            .right = new_right,
            .flags = node.data.binary.flags,
        } },
    });
}

/// Visit the object expression before entering the dynamic environment, then
/// track the WithEnvironmentRecord while transforming its statement body.
pub fn visitWithStatement(self: *Transformer, idx: NodeIndex) Error!NodeIndex {
    const node = self.ast.getNode(idx);
    const old_left = node.data.binary.left;
    const old_right = node.data.binary.right;
    const new_left = try self.visitNode(old_left);
    self.with_statement_depth += 1;
    defer self.with_statement_depth -= 1;
    const raw_right = try self.visitNode(old_right);
    const new_right = try ensureStatementBody(self, old_right, raw_right, node.span);
    if (new_left == old_left and new_right == old_right) return idx;
    return self.ast.addNode(.{
        .tag = node.tag,
        .span = node.span,
        .data = .{ .binary = .{
            .left = new_left,
            .right = new_right,
            .flags = node.data.binary.flags,
        } },
    });
}

/// while / do-while. es5 에서 본문 선언(let/const/class)을 클로저가 캡처하면 본문을 `_loop`
/// 함수로 뽑아 반복마다 새 바인딩을 만든다 (#4743). 두 루프는 헤더 선언이 없어 예전엔 추출
/// 경로 자체가 없었다 — 모든 클로저가 마지막 값을 봤다.
pub fn visitWhileLoop(self: *Transformer, idx: NodeIndex) Error!NodeIndex {
    const node = self.ast.getNode(idx);
    var orig_body = node.data.binary.right;
    if (!self.options.unsupported.block_scoping) {
        try prepareNativeLoopBody(self, &orig_body);
        self.ast.nodes.items[@backingInt(idx)].data.binary.right = orig_body;
        return visitBinaryStatementBody(self, idx);
    }
    var capture = try LoopCapture.init(self, &.{}, &orig_body);
    defer capture.deinit(self);
    if (!capture.body_captured) return visitBinaryStatementBody(self, idx);

    const BlockScoping = es2015_block_scoping.ES2015BlockScoping(Transformer);
    const suspension: BodySuspension = .of(self, orig_body, 0);
    const preserve_this = BlockScoping.hasLexicalThisReference(self, orig_body);
    var flow = BlockScoping.FlowResult{};
    defer flow.labels.deinit(self.allocator);
    BlockScoping.analyzeControlFlow(self, orig_body, &flow, 0, 0);

    const new_test = try self.visitNode(node.data.binary.left);
    const body_temp_start = self.temp_var_counter;
    const raw_body = try suspension.visit(self, orig_body);
    const new_body = try ensureStatementBody(self, orig_body, raw_body, node.span);

    const result = try BlockScoping.buildLoopClosureWithFlow(
        self,
        idx,
        new_body,
        &.{},
        &flow,
        null,
        node.span,
        suspension.awaits,
        preserve_this,
        suspension.yields,
        suspension.temps(self, body_temp_start),
        capture.var_names.items,
        &.{},
        capture.var_bindings.items,
        self.current_scope,
        suspension.parentScope(self, idx),
        suspension.awaits,
    );
    const loop_node = try self.ast.addNode(.{
        .tag = node.tag,
        .span = node.span,
        .data = .{ .binary = .{ .left = new_test, .right = result.call_and_check, .flags = node.data.binary.flags } },
    });
    const wrapper = try self.ast.addNode(.{
        .tag = .block_statement,
        .span = node.span,
        .data = .{ .list = try self.ast.addNodeList(&.{ result.loop_fn, loop_node }) },
    });
    try @import("semantic_edit.zig").publishCapturedLoopWrapper(self, wrapper, result.loop_fn, loop_node, self.current_scope);
    return wrapper;
}

/// for-in/for-of/for-await-of 헤더 전용 ternary visit.
/// `a`(left) 방문 시 in_for_in_of_header 플래그를 켜서, block_scoping 다운레벨로
/// let/const → var 변환 시 불필요한 `= void 0` init 주입을 막는다 (#1386).
pub fn visitForInOfTernary(self: *Transformer, idx: NodeIndex, node: Node) Error!NodeIndex {
    var orig_body_idx = node.data.ternary.c;
    if (!self.options.unsupported.block_scoping) try prepareNativeLoopBody(self, &orig_body_idx);
    if (self.options.unsupported.block_scoping) {
        const BlockScoping = es2015_block_scoping.ES2015BlockScoping(Transformer);
        var lexical_names = try BlockScoping.collectLexicalVarNames(self, node.data.ternary.a);
        defer lexical_names.deinit(self.allocator);
        var lexical_bindings: std.ArrayList(NodeIndex) = .empty;
        defer lexical_bindings.deinit(self.allocator);
        try BlockScoping.collectLexicalVarBindings(self, node.data.ternary.a, &lexical_bindings);
        // 본문에서 선언한 let/const/class 도 반복마다 새로 생겨야 한다 — 캡처되면 추출 (#4743).
        var capture = try LoopCapture.init(self, lexical_names.items, &orig_body_idx);
        defer capture.deinit(self);

        if (lexical_names.items.len > 0 or capture.body_captured) {
            // 원본 AST 에서 capture 검사 — visitNode 가 closure 경계를 변환하기 전 시점.
            const has_capture = capture.made_captured or BlockScoping.hasCapturedClosure(self, orig_body_idx, capture.names.items);
            // body 에 await 가 있으면 _loop 도 async 여야 (호출부도 await wrap).
            // for-await-of 자체는 enclosing async function 보장이지만 body 에 await
            // 가 없으면 sync _loop 으로 충분.
            const suspension: BodySuspension = if (has_capture) .of(self, orig_body_idx, lexical_names.items.len) else .{};
            const preserve_this = if (has_capture) BlockScoping.hasLexicalThisReference(self, orig_body_idx) else false;

            var flow = BlockScoping.FlowResult{};
            defer flow.labels.deinit(self.allocator);
            if (has_capture) {
                BlockScoping.analyzeControlFlow(self, orig_body_idx, &flow, 0, 0);
            }

            const new_b = try self.visitNode(node.data.ternary.b);

            const saved = self.in_for_in_of_header;
            self.in_for_in_of_header = true;
            const new_a = try self.visitNode(node.data.ternary.a);
            self.in_for_in_of_header = saved;
            const body_temp_start = self.temp_var_counter;
            const raw_c = if (has_capture) try suspension.visit(self, orig_body_idx) else try self.visitNode(orig_body_idx);
            const new_c = try ensureStatementBody(self, orig_body_idx, raw_c, node.span);

            if (has_capture) {
                var active_lexical_names: std.ArrayList([]const u8) = .empty;
                defer active_lexical_names.deinit(self.allocator);
                try collectActiveLoopHeaderNames(self, lexical_names.items, lexical_bindings.items, &active_lexical_names);

                const result = try BlockScoping.buildLoopClosureWithFlow(
                    self,
                    idx,
                    new_c,
                    active_lexical_names.items,
                    &flow,
                    null,
                    node.span,
                    suspension.awaits,
                    preserve_this,
                    suspension.yields,
                    suspension.temps(self, body_temp_start),
                    capture.var_names.items,
                    lexical_bindings.items,
                    capture.var_bindings.items,
                    self.current_scope,
                    suspension.parentScope(self, idx),
                    suspension.awaits,
                );
                try splitCapturedLoopHeaderSymbols(
                    self,
                    &.{ new_a, new_b, result.call_and_check },
                    lexical_bindings.items,
                    result.loop_function,
                    node.span,
                );
                const loop_node = try self.ast.addNode(.{
                    .tag = node.tag,
                    .span = node.span,
                    .data = .{ .ternary = .{ .a = new_a, .b = new_b, .c = result.call_and_check } },
                });
                const stmts = try self.ast.addNodeList(&.{ result.loop_fn, loop_node });
                const wrapper = try self.ast.addNode(.{
                    .tag = .block_statement,
                    .span = node.span,
                    .data = .{ .list = stmts },
                });
                try @import("semantic_edit.zig").publishCapturedLoopWrapper(self, wrapper, result.loop_fn, loop_node, self.current_scope);
                return wrapper;
            }

            return self.ast.addNode(.{
                .tag = node.tag,
                .span = node.span,
                .data = .{ .ternary = .{ .a = new_a, .b = new_b, .c = new_c } },
            });
        }
    }

    const saved = self.in_for_in_of_header;
    self.in_for_in_of_header = true;
    const new_a = try self.visitNode(node.data.ternary.a);
    self.in_for_in_of_header = saved;
    const new_b = try self.visitNode(node.data.ternary.b);
    const raw_c = try self.visitNode(orig_body_idx);
    const new_c = try ensureStatementBody(self, orig_body_idx, raw_c, node.span);
    return self.ast.addNode(.{
        .tag = node.tag,
        .span = node.span,
        .data = .{ .ternary = .{ .a = new_a, .b = new_b, .c = new_c } },
    });
}

/// for-of/for-in의 left에 private_field 가 포함되면 임시 binding + body prefix
/// assignment 로 재구성 (#1491). 그렇지 않으면 null.
/// - `for (this.#x of arr) BODY` → `for (var _t of arr) { this.#x = _t; BODY }`
/// - `for ({x: this.#x} of arr) BODY` → `for (var _t of arr) { ({x: this.#x} = _t); BODY }`
/// body prefix의 assignment 는 이후 일반 assignment_expression lowering 경로를 거쳐
/// __classPrivateFieldSet / destructuring helper 로 변환됨.
/// #4254(+후속): for-in/for-of 의 LHS destructuring(binding/assignment-target)을 lowering 해야 하면
/// lowerForInOfDestructuring(body-destructure) 으로 라우팅. 두 경우:
///   - es5(unsupported.destructuring): 모든 destructuring binding (기존 for-in).
///   - es2015~17(unsupported.object_spread): object rest binding 만 (for_of 가
///     native 라 LHS 슬롯 expand 불가 → body-destructure).
/// LHS 가 binding(variable_declaration) 아니거나 lowering 불요면 null.
pub fn maybeLowerForInOfDestructuring(self: *Transformer, source: NodeIndex, node: Node) Error!?NodeIndex {
    const left = node.data.ternary.a;
    if (left.isNone()) return null;
    const left_node = self.ast.getNode(left);
    const D = es2015_destructuring.ES2015Destructuring(Transformer);
    if (left_node.tag == .variable_declaration) {
        if (try patternIsKept(self, node)) return try self.visitNode(try @import("../es2015_for_of.zig").ES2015ForOf(Transformer).moveHeadIntoBody(self, source, node));
        if (self.options.unsupported.destructuring and D.hasDestructuring(self, left_node)) {
            return try D.lowerForInOfDestructuring(self, source, node);
        }
        if (self.options.unsupported.object_spread and D.hasObjectRest(self, left_node)) {
            return try D.lowerForInOfDestructuring(self, source, node);
        }
        return null;
    }
    // #4254 후속(+#4261): assignment-target object rest LHS (`for ({a,...r} of arr)`,
    // `for ([b, {a,...r}] of arr)`). es2015~17(for_of native, object_spread 미지원)
    // 에서 native 잔존 → es2017 엔진 SyntaxError. object/array_assignment_target
    // 트리에 object rest 가 중첩 포함되면 lowering(plain `for({a} of)`/array rest
    // `for([a,...x] of)` 과트리거 회피).
    if (left_node.tag == .array_assignment_target and self.options.unsupported.destructuring)
        return try D.lowerForInOfDestructuring(self, source, node);
    if ((left_node.tag == .object_assignment_target or left_node.tag == .array_assignment_target) and
        self.options.unsupported.object_spread and
        D.destructuringTargetHasObjectRest(self, left))
    {
        return try D.lowerForInOfDestructuring(self, source, node);
    }
    return null;
}

/// Whether a function keeps the variables of an iteration that the code for a pattern in the head
/// of the loop would share between all of them.
fn patternIsKept(self: *Transformer, node: Node) Error!bool {
    const left = node.data.ternary.a;
    const D = es2015_destructuring.ES2015Destructuring(Transformer);
    if (!self.options.unsupported.block_scoping or !D.hasDestructuring(self, self.ast.getNode(left))) return false;
    const BlockScoping = es2015_block_scoping.ES2015BlockScoping(Transformer);
    var names = try BlockScoping.collectLexicalVarNames(self, left);
    defer names.deinit(self.allocator);
    if (BlockScoping.hasCapturedClosure(self, left, names.items)) return true;
    if (!self.options.unsupported.destructuring and !(self.options.unsupported.object_spread and D.hasObjectRest(self, self.ast.getNode(left)))) return false;
    try BlockScoping.collectLoopBodyLexicalNames(self, node.data.ternary.c, false, &names);
    return BlockScoping.hasCapturedClosure(self, node.data.ternary.c, names.items);
}

pub fn tryLowerForInOfWriteTarget(self: *Transformer, node: Node) Error!?NodeIndex {
    const left_idx = node.data.ternary.a;
    if (left_idx.isNone()) return null;
    const left_node = self.ast.getNode(left_idx);
    const Class = es2015_class.ES2015Class(Transformer);
    const is_pattern = left_node.tag == .object_assignment_target or left_node.tag == .array_assignment_target;
    const has_private = self.hasActivePrivateFieldLowering() and
        (left_node.tag == .private_field_expression or (is_pattern and Class.destructuringTargetHasPrivateField(self, left_idx)));
    const has_super = self.needsSuperLowering() and switch (left_node.tag) {
        .static_member_expression => Class.isSuperMember(self, left_node),
        .computed_member_expression => Class.isSuperComputedMember(self, left_node),
        else => is_pattern and Class.destructuringTargetHasSuper(self, left_idx),
    };
    if (!has_private and !has_super) return null;

    const span = node.span;
    const source_scope = self.current_scope;
    // Reserve the actual emitted body before any prefix references are born.
    const new_body = try self.ast.addNode(.{ .tag = .block_statement, .span = span, .data = .{ .list = try self.ast.addNodeList(&.{}) } });
    const body_scope = if (self.semantic_edit_enabled)
        try self.addGeneratedScope(source_scope, new_body, .block)
    else
        source_scope;
    const temp_span = try es_helpers.makeTempVarSpan(self);
    // var _t;
    const binding = try es_helpers.makeSyntheticBinding(self, temp_span);
    const temp_symbol = try self.declareSyntheticTempInScope(binding, span, self.current_scope);
    // The rewritten loop head already declares this temp. Do not let the
    // generic function-temp pass emit a second binding without its SymbolId.
    es_helpers.consumeTempVarSpan(self, temp_span);
    const declarator = try es_helpers.makeDeclarator(self, binding, NodeIndex.none, span);
    const var_decl = try es_helpers.makeVarDeclaration(self, &.{declarator}, .@"var", span);

    // (LHS = _t) assignment_expression — 이후 방문 시 lowerPrivateFieldSet / destructuring 경로 거침.
    const owner_scope = if (temp_symbol) |id| self.semantic_editor.?.symbols.items[@backingInt(id)].scope_id else source_scope;
    const tmp_ref = try es_helpers.makeTempRefFromIdentity(self, .{ .span = temp_span, .symbol_id = temp_symbol, .owner_scope = owner_scope, .reference_scope = body_scope }, span, .{ .read = true });
    const prefix_assign = try self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = span,
        .data = .{ .binary = .{
            .left = left_idx,
            .right = tmp_ref,
            .flags = @backingInt(token_mod.Kind.eq),
        } },
    });
    const prefix_stmt = try self.ast.addNode(.{
        .tag = .expression_statement,
        .span = span,
        .data = .{ .unary = .{ .operand = prefix_assign, .flags = 0 } },
    });

    // 원본 body 의 자식을 prefix_stmt 와 묶어 block_statement 생성 (body 내부는 일반 visit).
    const body_idx = node.data.ternary.c;
    try buildForBodyWithPrefix(self, body_idx, prefix_stmt, new_body, source_scope, body_scope);

    // for (var _t ... ) new_body 로 재조립한 뒤, 표준 visit로 하위 변환 적용.
    const rewritten = try self.ast.addNode(.{
        .tag = node.tag,
        .span = span,
        .data = .{ .ternary = .{ .a = var_decl, .b = node.data.ternary.b, .c = new_body } },
    });
    return try self.visitNode(rewritten);
}

/// The prefix executes outside the original body's lexical environment.
/// Keep that original block as a child rather than flattening away its owner.
fn buildForBodyWithPrefix(self: *Transformer, body_idx: NodeIndex, prefix_stmt: NodeIndex, result: NodeIndex, source_scope: @import("../../semantic/scope.zig").ScopeId, body_scope: @import("../../semantic/scope.zig").ScopeId) Error!void {
    if (self.semantic_edit_enabled) {
        const strict = @import("../class_strict_context.zig");
        try strict.moveSourceReferences(self, prefix_stmt, source_scope, source_scope, body_scope);
        try self.reparentGeneratedBodyScopes(source_scope, body_scope, prefix_stmt);
        if (!body_idx.isNone()) {
            try strict.moveSourceReferences(self, body_idx, source_scope, source_scope, body_scope);
            try self.reparentGeneratedBodyScopes(source_scope, body_scope, body_idx);
        }
    }
    self.ast.nodes.items[@backingInt(result)].data.list = try self.ast.addNodeList(if (body_idx.isNone()) &.{prefix_stmt} else &.{ prefix_stmt, body_idx });
}

/// A destructuring initializer needs statements with a real finally region.
/// Keep its source loop environment around both initialization and iteration;
/// the emitted for receives a fresh child scope rather than sharing an owner.
pub fn visitForStatement(self: *Transformer, idx: NodeIndex) Error!NodeIndex {
    const source = self.ast.getNode(idx);
    const initializer = self.readNodeIdx(source.data.extra, 0);
    const Destructuring = @import("../es2015_destructuring.zig").ES2015Destructuring(Transformer);
    if (self.options.unsupported.destructuring and try Destructuring.forReferenceNeedsIterator(self, idx))
        return self.visitNode(try Destructuring.prepareIteratorForReference(self, idx, .none));
    const needs_region = self.options.unsupported.destructuring and self.options.unsupported.block_scoping and
        !initializer.isNone() and try Destructuring.declarationNeedsIteratorStatements(self, self.ast.getNode(initializer));
    var emitted_for: NodeIndex = .none;
    if (!needs_region) return visitForStatementCore(self, idx, false, &.{}, &emitted_for);
    const pending_start = self.pending_nodes.items.len;
    const ready = try Destructuring.lowerDestructuringDeclarationStatementAt(self, initializer);
    const declarations = try self.allocator.dupe(NodeIndex, self.pending_nodes.items[pending_start..]);
    defer self.allocator.free(declarations);
    self.pending_nodes.shrinkRetainingCapacity(pending_start);
    var initializer_roots: std.ArrayList(NodeIndex) = .empty;
    defer initializer_roots.deinit(self.allocator);
    try initializer_roots.appendSlice(self.allocator, declarations);
    try initializer_roots.append(self.allocator, ready);
    const ordinary = try visitForStatementCore(self, idx, true, initializer_roots.items, &emitted_for);
    return publishIteratorForInitializer(self, idx, initializer, declarations, ready, ordinary, emitted_for);
}

fn publishIteratorForInitializer(self: *Transformer, source: NodeIndex, initializer: NodeIndex, declarations: []const NodeIndex, ready: NodeIndex, ordinary: NodeIndex, emitted_for: NodeIndex) Error!NodeIndex {
    const source_node = self.ast.getNode(source);
    const loop = self.ast.getNode(emitted_for);
    if (source_node.tag != .for_statement or loop.tag != .for_statement or
        self.readNodeIdx(source_node.data.extra, 0) != initializer or !self.readNodeIdx(loop.data.extra, 0).isNone())
        return giveUp(self, "iterator initializer publication lost its exact source/loop edges", .{});
    const source_scope = self.outputOwnedScope(source) orelse self.current_scope;
    const region = try self.ast.addNode(.{ .tag = .block_statement, .span = source_node.span, .data = .{ .list = try self.ast.addNodeList(&.{}) } });
    const output_for = try self.ast.addNode(loop);
    const loop_scope = if (self.semantic_edit_enabled) try self.addGeneratedScope(source_scope, output_for, .block) else source_scope;
    if (self.semantic_edit_enabled) {
        if (source_scope.isNone()) return giveUp(self, "iterator initializer publication has no source loop scope", .{});
        const ready_scope = self.outputOwnedScope(ready) orelse return giveUp(self, "iterator initializer publication lost its ready block scope", .{});
        if (self.outputScopeParent(ready_scope) != source_scope) return giveUp(self, "iterator initializer ready block has a foreign parent", .{});
        const origin = self.scope_owner_origins.get(@backingInt(source)) orelse @backingInt(source);
        if (origin >= self.parser_node_count or self.ast.getNode(@fromBackingInt(origin)).tag != .for_statement)
            return giveUp(self, "iterator initializer publication has no immutable source for owner", .{});
        // Unlike generic copied-owner publication, this producer proves the
        // source header's exact ready region and its unique emitted loop.
        _ = self.scope_owner_remaps.remove(origin);
        try self.scope_owner_origins.put(self.allocator, @backingInt(region), origin);
        try self.transformed_scope_owner_map.put(self.allocator, @backingInt(region), @backingInt(source_scope));
        const Destructuring = @import("../es2015_destructuring.zig").ES2015Destructuring(Transformer);
        for ([_]u32{ 1, 2, 3 }) |slot| {
            const edge = self.readNodeIdx(loop.data.extra, slot);
            try Destructuring.movePatternExpression(self, edge, source_scope, loop_scope);
        }
    }
    var region_statements: std.ArrayList(NodeIndex) = .empty;
    defer region_statements.deinit(self.allocator);
    try region_statements.appendSlice(self.allocator, declarations);
    try region_statements.append(self.allocator, ready);
    try region_statements.append(self.allocator, output_for);
    self.ast.nodes.items[@backingInt(region)].data.list = try self.ast.addNodeList(region_statements.items);
    if (self.semantic_edit_enabled) {
        self.semantic_editor.?.publishIteratorForRegion(source, initializer, region, ready, output_for, source_scope) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return giveUp(self, "invalid typed iterator for region: {s}", .{@errorName(err)});
        };
    }
    if (ordinary == emitted_for) return region;
    const wrapper = self.ast.getNode(ordinary);
    if (wrapper.tag != .block_statement) return giveUp(self, "iterator initializer publication has an unexpected loop wrapper", .{});
    var children: std.ArrayList(NodeIndex) = .empty;
    defer children.deinit(self.allocator);
    var replaced: usize = 0;
    for (0..wrapper.data.list.len) |offset| {
        const child = self.ast.readExtraNode(wrapper.data.list.start, @intCast(offset));
        if (child == emitted_for) {
            replaced += 1;
            try children.append(self.allocator, region);
        } else try children.append(self.allocator, child);
    }
    if (replaced != 1) return giveUp(self, "iterator initializer publication did not select one actual loop child", .{});
    const replacement = try self.ast.addNode(.{ .tag = .block_statement, .span = wrapper.span, .data = .{ .list = try self.ast.addNodeList(children.items) } });
    try self.remapCopiedScopeOwner(ordinary, replacement);
    return replacement;
}

fn visitForStatementCore(self: *Transformer, idx: NodeIndex, has_ready_initializer: bool, initializer_roots: []const NodeIndex, emitted_for: *NodeIndex) Error!NodeIndex {
    const node = self.ast.getNode(idx);
    const e = node.data.extra;
    const init_idx = self.readNodeIdx(e, 0);
    var orig_body_idx = self.readNodeIdx(e, 3);
    if (!self.options.unsupported.block_scoping) try prepareNativeLoopBody(self, &orig_body_idx);

    // ES2015 block scoping: let/const 변수 캡처 감지
    if (self.options.unsupported.block_scoping) {
        const BlockScoping = es2015_block_scoping.ES2015BlockScoping(Transformer);
        var lexical_names = try BlockScoping.collectLexicalVarNames(self, init_idx);
        defer lexical_names.deinit(self.allocator);
        var lexical_bindings: std.ArrayList(NodeIndex) = .empty;
        defer lexical_bindings.deinit(self.allocator);
        try BlockScoping.collectLexicalVarBindings(self, init_idx, &lexical_bindings);
        // 본문에서 선언한 let/const/class 도 반복마다 새로 생겨야 한다 — 캡처되면 추출 (#4743).
        var capture = try LoopCapture.init(self, lexical_names.items, &orig_body_idx);
        defer capture.deinit(self);

        if (lexical_names.items.len > 0 or capture.body_captured) {
            // 원본 body에서 캡처/제어흐름 분석 (new AST에서는 extra 레이아웃이 변경됨)
            const has_capture = capture.made_captured or BlockScoping.hasCapturedClosure(self, orig_body_idx, capture.names.items);
            const suspension: BodySuspension = if (has_capture) .of(self, orig_body_idx, lexical_names.items.len) else .{};
            const preserve_this = if (has_capture) BlockScoping.hasLexicalThisReference(self, orig_body_idx) else false;

            // 제어 흐름 분석도 원본에서 수행
            var flow = BlockScoping.FlowResult{};
            defer flow.labels.deinit(self.allocator);
            if (has_capture) {
                BlockScoping.analyzeControlFlow(self, orig_body_idx, &flow, 0, 0);
            }

            const new_init: NodeIndex = if (has_ready_initializer) .none else try @import("../lexical_tdz.zig").headerDeclaration(self, init_idx, try self.visitNode(init_idx));
            const new_test = try self.visitNode(self.readNodeIdx(e, 1));
            const new_update = try self.visitNode(self.readNodeIdx(e, 2));
            const body_temp_start = self.temp_var_counter;
            const raw_body = if (has_capture) try suspension.visit(self, orig_body_idx) else try self.visitNode(orig_body_idx);
            const new_body = try ensureStatementBody(self, orig_body_idx, raw_body, node.span);

            if (has_capture) {
                var active_lexical_names: std.ArrayList([]const u8) = .empty;
                defer active_lexical_names.deinit(self.allocator);
                try collectActiveLoopHeaderNames(self, lexical_names.items, lexical_bindings.items, &active_lexical_names);

                const result = try BlockScoping.buildLoopClosureWithFlow(
                    self,
                    idx,
                    new_body,
                    active_lexical_names.items,
                    &flow,
                    null,
                    node.span,
                    suspension.awaits,
                    preserve_this,
                    suspension.yields,
                    suspension.temps(self, body_temp_start),
                    capture.var_names.items,
                    lexical_bindings.items,
                    capture.var_bindings.items,
                    self.current_scope,
                    suspension.parentScope(self, idx),
                    suspension.awaits,
                );

                var header_roots: std.ArrayList(NodeIndex) = .empty;
                defer header_roots.deinit(self.allocator);
                try header_roots.appendSlice(self.allocator, initializer_roots);
                try header_roots.appendSlice(self.allocator, &.{ new_init, new_test, new_update, result.call_and_check });
                try splitCapturedLoopHeaderSymbols(
                    self,
                    header_roots.items,
                    lexical_bindings.items,
                    result.loop_function,
                    node.span,
                );

                // var _loop = function(...) { ... };
                // for (var i = 0; ...) { _loop(i); }
                const for_node = try self.addExtraNode(.for_statement, node.span, &.{
                    @backingInt(new_init),   @backingInt(new_test),
                    @backingInt(new_update), @backingInt(result.call_and_check),
                });

                emitted_for.* = for_node;

                // The helper declaration is outside the source loop; the
                // actual replacement loop retains its source lexical owner.
                try self.remapCopiedScopeOwner(idx, for_node);

                // 두 문을 블록으로 반환 (호이스팅 불필요 — for 문 바로 앞에 삽입)
                const stmts = try self.ast.addNodeList(&.{ result.loop_fn, for_node });
                const wrapper = try self.ast.addNode(.{
                    .tag = .block_statement,
                    .span = node.span,
                    .data = .{ .list = stmts },
                });
                try @import("semantic_edit.zig").publishCapturedLoopWrapper(self, wrapper, result.loop_fn, for_node, self.current_scope);
                return wrapper;
            }

            const output = try self.addExtraNode(.for_statement, node.span, &.{
                @backingInt(new_init), @backingInt(new_test), @backingInt(new_update), @backingInt(new_body),
            });
            emitted_for.* = output;
            return output;
        }
    }

    const new_init: NodeIndex = if (has_ready_initializer) .none else try @import("../lexical_tdz.zig").headerDeclaration(self, init_idx, try self.visitNode(init_idx));
    const new_test = try self.visitNode(self.readNodeIdx(e, 1));
    const new_update = try self.visitNode(self.readNodeIdx(e, 2));
    const raw_body = try self.visitNode(orig_body_idx);
    const new_body = try ensureStatementBody(self, orig_body_idx, raw_body, node.span);
    const output = try self.addExtraNode(.for_statement, node.span, &.{
        @backingInt(new_init), @backingInt(new_test), @backingInt(new_update), @backingInt(new_body),
    });
    emitted_for.* = output;
    return output;
}

const Scope = @import("../../semantic/scope.zig").Scope;
const ScopeId = @import("../../semantic/scope.zig").ScopeId;

fn switchDiscriminantParent(scopes: []const Scope, current: ScopeId, owned: ScopeId) error{InvalidSwitchOwner}!ScopeId {
    if (owned != current) return error.InvalidSwitchOwner;
    if (owned.toIndex() >= scopes.len) return error.InvalidSwitchOwner;
    if (scopes[owned.toIndex()].kind != .switch_block) return error.InvalidSwitchOwner;
    const parent = scopes[owned.toIndex()].parent;
    if (parent.isNone()) return error.InvalidSwitchOwner;
    if (parent == owned) return error.InvalidSwitchOwner;
    if (parent.toIndex() >= scopes.len) return error.InvalidSwitchOwner;
    return parent;
}

/// switch_statement: extra = [discriminant, cases.start, cases.len]
pub fn visitSwitchStatement(self: *Transformer, source: NodeIndex, node: Node) Error!NodeIndex {
    const e = node.data.extra;
    const switch_scope = self.current_scope;
    const new_disc = discriminant: {
        // The discriminant is evaluated before entering the switch lexical
        // environment. Case tests and statements still use the switch owner.
        if (self.outputOwnedScope(source)) |owned| {
            const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
            const parent = switchDiscriminantParent(scopes, switch_scope, owned) catch
                return giveUp(self, "switch discriminant requires its exact switch owner and enclosing scope", .{});
            self.current_scope = parent;
        }
        defer self.current_scope = switch_scope;
        break :discriminant try self.visitNode(self.readNodeIdx(e, 0));
    };
    const new_cases = try self.visitExtraList(.{ .start = self.readU32(e, 1), .len = self.readU32(e, 2) });
    return self.addExtraNode(.switch_statement, node.span, &.{
        @backingInt(new_disc), new_cases.start, new_cases.len,
    });
}

/// switch_case: extra_data = [test, stmts_start, stmts_len]
pub fn visitSwitchCase(self: *Transformer, source: NodeIndex, node: Node) Error!NodeIndex {
    const e = node.data.extra;
    const old_test = self.readNodeIdx(e, 0);
    const old_stmts: ast_mod.NodeList = .{ .start = self.readU32(e, 1), .len = self.readU32(e, 2) };
    const new_test = try @import("../lexical_tdz.zig").switchCaseTest(self, source, try self.visitNode(old_test));
    const new_stmts = try @import("../lexical_tdz.zig").switchDefaultStatements(self, source, try self.visitExtraList(old_stmts));
    if (new_test == old_test and new_stmts.start == old_stmts.start and new_stmts.len == old_stmts.len and self.keepsNode(source)) return source;
    return self.addExtraNode(.switch_case, node.span, &.{ @backingInt(new_test), new_stmts.start, new_stmts.len });
}

test "post super switch discriminant owner guards restore" {
    var scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(0), .kind = .function, .is_strict = true },
        .{ .parent = @fromBackingInt(1), .kind = .switch_block, .is_strict = true },
        .{ .parent = @fromBackingInt(1), .kind = .switch_block, .is_strict = true },
    };
    const owned: ScopeId = @fromBackingInt(2);
    const parent: ScopeId = @fromBackingInt(1);
    try std.testing.expectEqual(parent, try switchDiscriminantParent(&scopes, owned, owned));
    try std.testing.expectError(error.InvalidSwitchOwner, switchDiscriminantParent(&scopes, @fromBackingInt(3), owned));
    try std.testing.expectError(error.InvalidSwitchOwner, switchDiscriminantParent(&scopes, @fromBackingInt(9), @fromBackingInt(9)));
    scopes[2].kind = .block;
    try std.testing.expectError(error.InvalidSwitchOwner, switchDiscriminantParent(&scopes, owned, owned));
    scopes[2].kind = .switch_block;
    for ([_]ScopeId{ .none, owned, @fromBackingInt(9) }) |bad_parent| {
        scopes[2].parent = bad_parent;
        try std.testing.expectError(error.InvalidSwitchOwner, switchDiscriminantParent(&scopes, owned, owned));
    }
    scopes[2].parent = parent;
    try std.testing.expectEqual(parent, try switchDiscriminantParent(&scopes, owned, owned));
}
