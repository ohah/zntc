//! AST Plugin 타입 + 유틸리티
//!
//! Plugin(plugin.zig)의 AST 훅(onFunction 등)이 사용하는 타입과 컨텍스트.
//! FunctionInfo, AstTransformCtx를 정의하고, 플러그인이 AST를 안전하게 조작하는 API를 제공.
//!
//! 사용 예:
//!   const plugins = [_]Plugin{ worklet_plugin.plugin() };
//!   var t = Transformer.init(alloc, ast, .{ .plugins = &plugins });

const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const ast_mod = @import("../parser/ast.zig");
const Node = ast_mod.Node;
const Tag = Node.Tag;
pub const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const Ast = ast_mod.Ast;
const Scanner = @import("../lexer/scanner.zig").Scanner;
const token_mod = @import("../lexer/token.zig");
const Span = token_mod.Span;
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const symbol_mod = @import("../semantic/symbol.zig");
const SymbolId = symbol_mod.SymbolId;
const SymbolKind = symbol_mod.SymbolKind;
const ast_walk = @import("../parser/ast_walk.zig");

// forward declaration — transformer.zig에서 실제 타입을 import
const transformer_mod = @import("transformer.zig");
const Transformer = transformer_mod.Transformer;
const Error = Transformer.Error;

/// Plugin callbacks may reject an operation that cannot be represented in
/// the current AST context. Keep this here so AstTransformCtx can report that
/// rejection without importing the bundler facade that re-exports it.
pub const PluginError = error{
    PluginFailed,
    /// `Transformer.failure` has the reason.
    LoweringFailed,
    OutOfMemory,
};

/// What a hook said when it failed. It owns its strings.
pub const PluginFailure = struct {
    allocator: std.mem.Allocator,
    plugin_name: []const u8,
    hook_name: []const u8,
    message: []const u8,
    file_path: []const u8,
    line: u32 = 0,
    column: u32 = 0,
    /// Where the hook threw, as the JavaScript engine writes it. Empty when there is none.
    stack: []const u8 = "",

    pub fn init(
        allocator: std.mem.Allocator,
        plugin_name: []const u8,
        hook_name: []const u8,
        message: []const u8,
        file_path: []const u8,
        line: u32,
        column: u32,
        stack: []const u8,
    ) !PluginFailure {
        const plugin_name_copy = try allocator.dupe(u8, plugin_name);
        errdefer allocator.free(plugin_name_copy);
        const hook_name_copy = try allocator.dupe(u8, hook_name);
        errdefer allocator.free(hook_name_copy);
        const message_copy = try allocator.dupe(u8, message);
        errdefer allocator.free(message_copy);
        const file_path_copy = try allocator.dupe(u8, file_path);
        errdefer allocator.free(file_path_copy);
        const stack_copy = try allocator.dupe(u8, stack);
        return .{
            .allocator = allocator,
            .plugin_name = plugin_name_copy,
            .hook_name = hook_name_copy,
            .message = message_copy,
            .file_path = file_path_copy,
            .line = line,
            .column = column,
            .stack = stack_copy,
        };
    }

    pub fn deinit(self: PluginFailure) void {
        self.allocator.free(self.plugin_name);
        self.allocator.free(self.hook_name);
        self.allocator.free(self.message);
        self.allocator.free(self.file_path);
        self.allocator.free(self.stack);
    }

    pub fn formatMessage(self: PluginFailure, allocator: std.mem.Allocator) ![]const u8 {
        // A function of the options, like `manualChunks`, belongs to no plugin.
        if (self.plugin_name.len == 0) {
            const place: []const u8 = if (self.file_path.len > 0) " (" else "";
            return std.fmt.allocPrint(allocator, "{s} failed: {s}{s}{s}{s}", .{
                self.hook_name, self.message, place, self.file_path, if (place.len > 0) ")" else "",
            });
        }
        if (self.file_path.len > 0 and self.line > 0) {
            return std.fmt.allocPrint(
                allocator,
                "Plugin \"{s}\" failed in {s}: {s} ({s}:{d}:{d})",
                .{ self.plugin_name, self.hook_name, self.message, self.file_path, self.line, self.column },
            );
        }
        if (self.file_path.len > 0) {
            return std.fmt.allocPrint(
                allocator,
                "Plugin \"{s}\" failed in {s}: {s} ({s})",
                .{ self.plugin_name, self.hook_name, self.message, self.file_path },
            );
        }
        return std.fmt.allocPrint(
            allocator,
            "Plugin \"{s}\" failed in {s}: {s}",
            .{ self.plugin_name, self.hook_name, self.message },
        );
    }
};

// worklet 유틸리티 (기존 코드 재사용)
pub const worklet_mod = @import("transformer/worklet.zig");

// ================================================================
// FunctionInfo — 읽기 전용 함수 정보
// ================================================================

/// onFunction 훅에 전달되는 함수 노드 정보.
/// 읽기 전용 — 수정은 AstTransformCtx API를 통해 수행.
pub const FunctionInfo = struct {
    /// 변환된 함수 노드의 인덱스
    node_idx: NodeIndex,
    /// 노드 태그 (function declaration/expression, arrow, or method definition)
    node_tag: Tag,
    /// 함수 이름 (null = 익명 함수/화살표)
    name: ?[]const u8,
    /// 함수 body 노드 인덱스 (변환 후)
    body_idx: NodeIndex,
    /// 파라미터 리스트 (변환 후) — formal_parameters 노드의 NodeList
    params: ast_mod.NodeList,
    /// 원본 (변환 전) — Babel과 동일하게 변환 전 AST로 closure 분석
    original_params: ast_mod.NodeList,
    original_body_idx: NodeIndex,
    /// 함수 플래그 (bit 0=async, bit 1=generator)
    flags: u32,
    /// 소스 파일 경로 (__initData.location 등에 사용)
    source_path: []const u8,
    /// auto-workletization으로 활성화된 경우 true.
    /// 'worklet' 디렉티브 없이도 worklet 변환이 필요한 함수.
    is_auto_worklet: bool = false,
};

// ================================================================
// AstTransformCtx — 플러그인 API
// ================================================================

/// AST 변환 컨텍스트.
/// 플러그인이 AST를 안전하게 읽고/쓰는 API를 제공한다.
/// 내부적으로 Transformer를 위임 호출하므로 별도 상태를 가지지 않는다.
pub const AstTransformCtx = struct {
    transformer: *Transformer,
    /// Exact lexical scope for supported function-declaration trailing code.
    insertion_scope: ScopeId = .none,
    /// Trailing statements are valid only when the hook owner is a function
    /// declaration in a statement list. Expressions and methods are nested in
    /// expression/member lists, where appending statements would corrupt AST
    /// structure and make generated JavaScript invalid.
    trailing_statements_allowed: bool = false,

    /// 플러그인이 body를 수정한 경우 새 body 인덱스.
    /// dispatcher가 이 값을 확인하여 result 노드의 extra_data를 패치한다.
    modified_body: ?NodeIndex = null,

    /// 플러그인이 함수 노드 전체를 교체한 경우 새 노드 인덱스.
    /// function_expression worklet → IIFE factory 변환 등에 사용.
    replaced_node: ?NodeIndex = null,

    /// 현재 함수 방문의 closure 분석 캐시.
    /// 여러 플러그인(worklet_plugin, napi_entry 등)이 같은 closure 결과를 공유한다.
    /// ctx 소유권 — dispatcher가 종료 시 deinitClosureCache() 호출로 해제.
    closure_cache: ?struct {
        /// 캐시 대상 함수 식별자 — 향후 ctx 재사용 시 다른 함수 요청을 자동 재계산하도록.
        node_idx: NodeIndex,
        vars: []const worklet_mod.ClosureVar,
    } = null,

    // --- 디렉티브 ---

    /// 함수 body의 첫 문장이 지정된 디렉티브인지 확인.
    /// 예: hasDirective(body, "worklet") → true/false
    pub fn hasDirective(self: *AstTransformCtx, body_idx: NodeIndex, directive: []const u8) bool {
        return worklet_mod.isWorkletDirectiveGeneric(self.transformer, body_idx, directive);
    }

    /// 함수 body에서 첫 디렉티브 문장을 제거한 새 body를 반환.
    /// 동시에 modified_body를 설정하여 dispatcher가 result 노드를 패치할 수 있게 한다.
    pub fn stripDirective(self: *AstTransformCtx, body_idx: NodeIndex) Error!NodeIndex {
        const new_body = try worklet_mod.stripWorkletDirective(self.transformer, body_idx);
        self.modified_body = new_body;
        return new_body;
    }

    // --- 스코프 분석 ---

    /// 함수의 closure 변수(외부 참조)를 추출.
    /// 항상 **변환 전 원본** body/params로 분석 (Babel 호환) — 호출부 실수 방지.
    /// 같은 ctx에서 반복 호출 시 캐시 반환 (issue #1114).
    /// 반환된 슬라이스는 ctx가 소유 — 호출부가 free하지 말 것.
    pub fn getClosureVars(
        self: *AstTransformCtx,
        info: *const FunctionInfo,
    ) Error![]const worklet_mod.ClosureVar {
        if (self.closure_cache) |cached| {
            if (cached.node_idx == info.node_idx) return cached.vars;
            // 다른 함수 요청 — 기존 캐시 해제 후 재계산
            self.deinitClosureCache();
        }
        const vars = try worklet_mod.collectClosureVarsAtOwner(
            self.transformer,
            info.original_body_idx,
            info.original_params,
            if (info.node_tag == .method_definition) null else info.name,
            info.node_idx,
        );
        self.closure_cache = .{ .node_idx = info.node_idx, .vars = vars };
        return vars;
    }

    /// 캐시된 closure 결과 해제. dispatcher가 dispatchFunctionPlugins 종료 시 호출.
    pub fn deinitClosureCache(self: *AstTransformCtx) void {
        if (self.closure_cache) |cached| {
            const alloc = self.getAllocator();
            for (cached.vars) |cv| {
                alloc.free(cv.name);
                if (cv.class_factory_base) |b| alloc.free(b);
                if (cv.closure_key) |key| alloc.free(key);
            }
            alloc.free(cached.vars);
            self.closure_cache = null;
        }
    }

    // --- AST 노드 생성 (Transformer/Ast 위임) ---

    pub fn addNode(self: *AstTransformCtx, node: Node) Error!NodeIndex {
        return self.transformer.ast.addNode(node);
    }

    /// Register an identifier-only var/let/const binding created by a plugin
    /// in the exact lexical scope that owns this function's trailing list.
    /// A graphless transformer has no SymbolId to return; when semantic output
    /// is enabled, a missing insertion scope is an invariant violation.
    pub fn registerSyntheticBinding(self: *AstTransformCtx, binding: NodeIndex, kind: SymbolKind) PluginError!?SymbolId {
        if (!self.trailing_statements_allowed) return error.PluginFailed;
        const transformer = self.transformer;
        if (!transformer.semantic_edit_enabled) return null;
        if (self.insertion_scope.isNone())
            return giveUp(self.transformer, "plugin-generated binding has no exact insertion ScopeId", .{});

        const node = transformer.ast.getNode(binding);
        if (node.tag != .binding_identifier)
            return giveUp(self.transformer, "plugin-generated binding registration requires an identifier node", .{});

        switch (kind) {
            .variable_var, .variable_let, .variable_const => {},
            else => return giveUp(self.transformer, "plugin trailing binding has an unsupported SymbolKind", .{}),
        }

        // The parsed plugin snippet may use an escaped spelling such as
        // `\\u0078`. Normalize the binding before it enters the semantic
        // scope map so equivalent spellings share the same producer identity.
        const raw_name = transformer.ast.getText(node.data.string_ref);
        var decode_buffer: [256]u8 = undefined;
        if (Scanner.decodeIdentifierEscapesInto(raw_name, &decode_buffer)) |decoded_name| {
            if (!std.mem.eql(u8, raw_name, decoded_name)) {
                const normalized_span = try transformer.ast.addString(decoded_name);
                transformer.ast.nodes.items[@backingInt(binding)].span = normalized_span;
                transformer.ast.nodes.items[@backingInt(binding)].data.string_ref = normalized_span;
            }
        }
        const name_span = transformer.ast.getNode(binding).data.string_ref;
        const name = transformer.ast.getText(name_span);

        // Keep the source lexical scope as origin_scope. SemanticEditor moves
        // `var` to its nearest var owner while preserving that origin.
        const expected_owner = if (kind == .variable_var)
            transformer.nearestVarScope(self.insertion_scope)
        else
            self.insertion_scope;
        var reused_var_symbol = false;
        const symbol_id = blk: {
            if (kind == .variable_var) {
                const scopes = if (transformer.semantic_editor) |*editor| editor.scopes.items else transformer.scopes;
                const scope_maps = if (transformer.semantic_editor) |*editor| editor.scope_maps.items else transformer.scope_maps;
                const symbols = if (transformer.semantic_editor) |*editor| editor.symbols.items else transformer.symbols;
                if (expected_owner.toIndex() >= scopes.len or expected_owner.toIndex() >= scope_maps.len)
                    return giveUp(self.transformer, "plugin-generated var has an invalid owner ScopeId", .{});
                if (scope_maps[expected_owner.toIndex()].get(name)) |raw_id| {
                    if (raw_id >= symbols.len) return giveUp(self.transformer, "plugin-generated var found an invalid SymbolId", .{});
                    const symbol = symbols[raw_id];
                    if (symbol.scope_id != expected_owner)
                        return giveUp(self.transformer, "plugin-generated var scope map points outside its owner", .{});
                    const existing_name = if (symbol.synthetic_name.len > 0)
                        symbol.synthetic_name
                    else
                        transformer.ast.getText(symbol.name);
                    if (!Scanner.identifierNamesEqual(existing_name, name))
                        return giveUp(self.transformer, "plugin-generated var scope map name does not match its SymbolId", .{});
                    const can_redeclare = symbol.kind == .parameter or symbol.kind == .variable_var or symbol.kind.isFunctionLike();
                    if (can_redeclare) {
                        if (raw_id > std.math.maxInt(u32))
                            return giveUp(self.transformer, "plugin-generated var SymbolId exceeds its representation", .{});
                        const existing_id: SymbolId = @fromBackingInt(@intCast(raw_id));
                        try transformer.bindSyntheticVarRedeclaration(binding, existing_id, self.insertion_scope);
                        reused_var_symbol = true;
                        break :blk existing_id;
                    }
                }
            }
            break :blk (try transformer.declareSyntheticInScope(binding, node.span, kind, self.insertion_scope)) orelse return null;
        };
        const editor = if (transformer.semantic_editor) |*semantic_editor| semantic_editor else return giveUp(self.transformer, "plugin-generated binding lost its semantic editor", .{});
        const raw_symbol_id: usize = @intCast(@backingInt(symbol_id));
        if (raw_symbol_id >= editor.symbols.items.len)
            return giveUp(self.transformer, "plugin-generated binding has an invalid SymbolId", .{});
        const symbol = editor.symbols.items[raw_symbol_id];
        if (symbol.scope_id != expected_owner or (!reused_var_symbol and symbol.origin_scope != self.insertion_scope))
            return giveUp(self.transformer, "plugin-generated binding has an inexact producer ScopeId", .{});
        return symbol_id;
    }

    /// Attach a plugin-created reference to the exact SymbolId returned by
    /// `registerSyntheticBinding`; this avoids a later name-based lookup.
    pub fn bindReferenceToSymbol(self: *AstTransformCtx, reference: NodeIndex, symbol_id: SymbolId) Error!void {
        if (!self.transformer.semantic_edit_enabled) return;
        const tag = self.transformer.ast.getNode(reference).tag;
        switch (tag) {
            .identifier_reference, .assignment_target_identifier, .jsx_identifier => {},
            else => return giveUp(self.transformer, "plugin exact reference registration requires an identifier reference", .{}),
        }
        try self.transformer.trackExactOutputReference(reference, @backingInt(symbol_id));
    }

    pub fn addString(self: *AstTransformCtx, text: []const u8) Error!Span {
        return self.transformer.ast.addString(text);
    }

    pub fn addExtraNode(self: *AstTransformCtx, tag: Tag, span: Span, extras: []const u32) Error!NodeIndex {
        return self.transformer.addExtraNode(tag, span, extras);
    }

    pub fn addNodeList(self: *AstTransformCtx, items: []const NodeIndex) Error!NodeList {
        return self.transformer.ast.addNodeList(items);
    }

    // --- 코드 삽입 ---

    /// 현재 노드 뒤에 문장을 삽입한다.
    /// visitExtraList의 trailing_nodes 메커니즘을 통해 부모 리스트에 추가.
    pub fn addTrailingStatement(self: *AstTransformCtx, stmt: NodeIndex) PluginError!void {
        return self.addTrailingStatements(&.{stmt});
    }

    /// Append one parsed batch atomically. ArrayList reserves capacity before
    /// changing its length, so an allocation failure cannot leave a prefix of
    /// the plugin's generated statements attached to the function.
    pub fn addTrailingStatements(self: *AstTransformCtx, statements: []const NodeIndex) PluginError!void {
        if (!self.trailing_statements_allowed) {
            self.transformer.plugin_injection_failed = true;
            return error.PluginFailed;
        }
        try self.transformer.trailing_nodes.appendSlice(self.transformer.allocator, statements);
    }

    /// body 앞에 문장들을 삽입한 새 body를 반환.
    pub fn prependToBody(self: *AstTransformCtx, body: NodeIndex, stmts: []const NodeIndex) Error!NodeIndex {
        return self.transformer.prependStatementsToBody(body, stmts);
    }

    // --- AST 읽기 ---

    pub fn getNode(self: *AstTransformCtx, idx: NodeIndex) Node {
        return self.transformer.ast.getNode(idx);
    }

    pub fn getText(self: *AstTransformCtx, span: Span) []const u8 {
        return self.transformer.ast.getText(span);
    }

    pub fn getSource(self: *AstTransformCtx) []const u8 {
        return self.transformer.ast.source;
    }

    pub fn getAllocator(self: *AstTransformCtx) std.mem.Allocator {
        return self.transformer.allocator;
    }

    // --- 코드 파싱 (JS AST 플러그인용) ---

    /// 코드 문자열을 파싱하여 statement NodeIndex 배열을 반환한다.
    /// JS AST 플러그인의 trailingCode 문자열을 AST 노드로 변환하는 데 사용.
    /// 반환된 슬라이스는 caller가 getAllocator().free()로 해제해야 한다.
    pub fn parseAndInjectStatements(self: *AstTransformCtx, code: []const u8) PluginError![]const NodeIndex {
        if (!self.trailing_statements_allowed) return self.rejectInjectedCode();
        const Parser = @import("../parser/parser.zig").Parser;
        const alloc = self.transformer.allocator;

        var scanner = Scanner.init(alloc, code) catch return error.OutOfMemory;
        defer scanner.deinit();

        const parser_ptr = alloc.create(Parser) catch return error.OutOfMemory;
        parser_ptr.* = Parser.init(alloc, &scanner);
        defer {
            parser_ptr.deinit();
            alloc.destroy(parser_ptr);
        }

        _ = parser_ptr.parse() catch return error.OutOfMemory;
        if (parser_ptr.errors.items.len != 0) return self.rejectInjectedCode();

        const root_idx = parser_ptr.ast.nodes.items.len - 1;
        const root = parser_ptr.ast.nodes.items[root_idx];
        if (root.tag != .program) return self.rejectInjectedCode();

        const list = root.data.list;
        if (list.len == 0) return &.{};

        // 파싱된 노드를 transformer의 AST에 복사
        var result = alloc.alloc(NodeIndex, list.len) catch return error.OutOfMemory;
        errdefer alloc.free(result);
        var count: usize = 0;
        var si: u32 = 0;
        while (si < list.len) : (si += 1) {
            const stmt_raw = parser_ptr.ast.extra_data.items[list.start + si];
            const stmt_idx: NodeIndex = @fromBackingInt(@intCast(stmt_raw));
            if (stmt_idx.isNone()) continue;

            if (!(try self.isCopyableInjectedTree(&parser_ptr.ast, stmt_idx)))
                return self.rejectInjectedCode();

            // 파싱된 AST의 노드를 transformer AST에 복사
            const copied = try self.copyNodeFromParsedAst(&parser_ptr.ast, stmt_idx);
            if (copied.isNone()) return self.rejectInjectedCode();
            result[count] = copied;
            count += 1;
        }

        if (count == 0) {
            alloc.free(result);
            return &.{};
        }

        var generated_symbols: std.StringHashMapUnmanaged(SymbolId) = .empty;
        var generated_symbol_names: std.ArrayList([]const u8) = .empty;
        defer {
            generated_symbols.deinit(alloc);
            for (generated_symbol_names.items) |name| alloc.free(name);
            generated_symbol_names.deinit(alloc);
        }

        for (result[0..count]) |statement| try self.registerInjectedFunctionScopes(statement);

        // Register every generated declaration before binding any reference
        // in the snippet. This preserves forward references and TDZ identity
        // when a plugin injects multiple statements at once.
        for (result[0..count]) |statement| try self.registerInjectedDeclarations(statement, &generated_symbols, &generated_symbol_names);
        for (result[0..count]) |statement| try self.bindInjectedReferences(statement, &generated_symbols);
        try self.recordInjectedDynamicLookups(result[0..count]);
        return result[0..count];
    }

    fn rejectInjectedCode(self: *AstTransformCtx) PluginError![]const NodeIndex {
        self.transformer.plugin_injection_failed = true;
        return error.PluginFailed;
    }

    /// Validate all tags before recursive copying. Some older copy arms are
    /// intentionally compact and assume parser-produced child layouts, so a
    /// whole-tree gate keeps a nested unsupported node from becoming a
    /// partially populated parent.
    fn isCopyableInjectedTree(self: *AstTransformCtx, source: *const Ast, root: NodeIndex) Error!bool {
        const reachable = try ast_walk.collectReachableNodeIndicesFrom(self.transformer.allocator, source, root);
        defer self.transformer.allocator.free(reachable);

        for (reachable) |raw| {
            if (raw >= source.nodes.items.len) return false;
            const node = source.nodes.items[raw];
            if (!isCopyableInjectedTag(node.tag)) return false;
            switch (node.tag) {
                .formal_parameters => {
                    const list = node.data.list;
                    if (list.len != 0 or list.start > source.extra_data.items.len or
                        list.len > source.extra_data.items.len - list.start) return false;
                },
                .arrow_function_expression => if (!(try self.isCaptureOnlyArrow(source, @fromBackingInt(@intCast(raw))))) return false,
                .switch_statement => if (!(try self.isSwitchDeclarationFree(source, @fromBackingInt(@intCast(raw))))) return false,
                .break_statement => if (!node.data.unary.operand.isNone()) return false,
                else => {},
            }
        }
        return true;
    }

    /// A switch creates its own lexical scope for case declarations. This
    /// copier only models the insertion scope, so reject declarations anywhere
    /// inside the switch while allowing declaration-free cases and bare breaks.
    fn isSwitchDeclarationFree(self: *AstTransformCtx, source: *const Ast, switch_idx: NodeIndex) Error!bool {
        const reachable = try ast_walk.collectReachableNodeIndicesFrom(self.transformer.allocator, source, switch_idx);
        defer self.transformer.allocator.free(reachable);
        for (reachable) |raw| {
            if (raw >= source.nodes.items.len) return false;
            if (source.nodes.items[raw].tag == .variable_declaration) return false;
        }
        return true;
    }

    /// A parameterless concise arrow has no local bindings. For this narrow
    /// form, its identifier references are captures from insertion_scope and
    /// can safely receive the exact source SymbolIds there. Reject lexical
    /// `this`/`arguments`, direct eval, async functions, and nested bindings:
    /// they need a distinct function environment that this injector does not
    /// construct.
    fn isCaptureOnlyArrow(self: *AstTransformCtx, source: *const Ast, arrow_idx: NodeIndex) Error!bool {
        if (arrow_idx.isNone() or @backingInt(arrow_idx) >= source.nodes.items.len) return false;
        const arrow = source.getNode(arrow_idx);
        if (arrow.tag != .arrow_function_expression) return false;
        const extra = arrow.data.extra;
        if (extra > source.extra_data.items.len or source.extra_data.items.len - extra < 3) return false;
        const params_idx = source.readExtraNode(extra, ast_mod.ArrowExtra.params);
        const body_idx = source.readExtraNode(extra, ast_mod.ArrowExtra.body);
        const flags = source.extra_data.items[extra + ast_mod.ArrowExtra.flags];
        if (flags != 0 or params_idx.isNone() or body_idx.isNone() or
            @backingInt(params_idx) >= source.nodes.items.len or @backingInt(body_idx) >= source.nodes.items.len) return false;
        const params = source.getNode(params_idx);
        if (params.tag != .formal_parameters or params.data.list.len != 0 or
            params.data.list.start > source.extra_data.items.len or
            params.data.list.len > source.extra_data.items.len - params.data.list.start) return false;
        if (source.getNode(body_idx).tag == .block_statement) return false;

        const reachable = try ast_walk.collectReachableNodeIndicesFrom(self.transformer.allocator, source, body_idx);
        defer self.transformer.allocator.free(reachable);
        for (reachable) |raw| {
            if (raw >= source.nodes.items.len) return false;
            const node = source.nodes.items[raw];
            switch (node.tag) {
                .this_expression,
                .variable_declaration,
                .variable_declarator,
                .binding_identifier,
                .assignment_target_identifier,
                .expression_statement,
                .return_statement,
                .throw_statement,
                => return false,
                .identifier_reference => {
                    const name = source.getText(node.data.string_ref);
                    if (Scanner.identifierNamesEqual(name, "arguments") or Scanner.identifierNamesEqual(name, "eval")) return false;
                },
                .arrow_function_expression => if (!(try self.isCaptureOnlyArrow(source, @fromBackingInt(@intCast(raw))))) return false,
                else => {},
            }
        }
        return true;
    }

    fn isCopyableInjectedTag(tag: Tag) bool {
        return switch (tag) {
            .identifier_reference,
            .assignment_target_identifier,
            .binding_identifier,
            .string_literal,
            .numeric_literal,
            .bigint_literal,
            .boolean_literal,
            .null_literal,
            .regexp_literal,
            .this_expression,
            .template_element,
            .expression_statement,
            .if_statement,
            .switch_statement,
            .switch_case,
            .break_statement,
            .return_statement,
            .throw_statement,
            .spread_element,
            .unary_expression,
            .update_expression,
            .assignment_expression,
            .binary_expression,
            .logical_expression,
            .object_property,
            .object_expression,
            .array_expression,
            .sequence_expression,
            .template_literal,
            .computed_property_key,
            .conditional_expression,
            .parenthesized_expression,
            .formal_parameters,
            .arrow_function_expression,
            .variable_declaration,
            .variable_declarator,
            .static_member_expression,
            .computed_member_expression,
            .call_expression,
            .new_expression,
            .tagged_template_expression,
            => true,
            else => false,
        };
    }

    fn registerInjectedFunctionScopes(self: *AstTransformCtx, root: NodeIndex) Error!void {
        const transformer = self.transformer;
        if (!transformer.semantic_edit_enabled) return;
        if (self.insertion_scope.isNone())
            return giveUp(self.transformer, "injected arrow scope has no exact insertion ScopeId", .{});

        const Work = struct { node: NodeIndex, scope: ScopeId };
        const allocator = transformer.allocator;
        const visited = try allocator.alloc(bool, transformer.ast.nodes.items.len);
        defer allocator.free(visited);
        @memset(visited, false);

        var stack: std.ArrayList(Work) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, .{ .node = root, .scope = self.insertion_scope });
        while (stack.pop()) |work| {
            if (work.node.isNone()) continue;
            const raw = @backingInt(work.node);
            if (raw >= transformer.ast.nodes.items.len or visited[raw]) continue;
            visited[raw] = true;

            const node = transformer.ast.nodes.items[raw];
            var child_scope = work.scope;
            if (node.tag == .arrow_function_expression) {
                child_scope = try transformer.addInjectedFunctionScope(work.scope, work.node);
            }
            var children = ast_walk.children(transformer.ast, node);
            while (children.next()) |child| {
                if (!child.isNone()) try stack.append(allocator, .{ .node = child, .scope = child_scope });
            }
        }
    }

    fn recordInjectedDynamicLookups(self: *AstTransformCtx, statements: []const NodeIndex) Error!void {
        const transformer = self.transformer;
        if (!transformer.semantic_edit_enabled) return;
        var direct_eval = false;
        for (statements) |statement| {
            const reachable = try ast_walk.collectReachableNodeIndicesFrom(transformer.allocator, transformer.ast, statement);
            defer transformer.allocator.free(reachable);
            for (reachable) |raw| {
                const node = transformer.ast.nodes.items[raw];
                if (node.tag != .call_expression) continue;
                var callee = transformer.ast.readExtraNode(node.data.extra, 0);
                while (!callee.isNone()) {
                    const target = transformer.ast.getNode(callee);
                    if (target.tag == .parenthesized_expression or Tag.isTransparentTypeWrapper(target.tag)) {
                        callee = target.data.unary.operand;
                        continue;
                    }
                    if (target.tag == .identifier_reference and Scanner.identifierNamesEqual(transformer.ast.getText(target.data.string_ref), "eval"))
                        direct_eval = true;
                    break;
                }
            }
        }
        if (direct_eval) try transformer.markInjectedDirectEvalScopeChain(self.insertion_scope);
    }

    fn registerInjectedDeclarations(
        self: *AstTransformCtx,
        root: NodeIndex,
        generated_symbols: *std.StringHashMapUnmanaged(SymbolId),
        generated_symbol_names: *std.ArrayList([]const u8),
    ) PluginError!void {
        if (!self.transformer.semantic_edit_enabled) return;
        if (self.insertion_scope.isNone())
            return giveUp(self.transformer, "plugin trailing code has no exact insertion ScopeId", .{});

        const reachable = try ast_walk.collectReachableNodeIndicesFrom(self.transformer.allocator, self.transformer.ast, root);
        defer self.transformer.allocator.free(reachable);

        for (reachable) |raw| {
            if (raw >= self.transformer.ast.nodes.items.len) continue;
            const declaration = self.transformer.ast.nodes.items[raw];
            if (declaration.tag != .variable_declaration) continue;

            const symbol_kind: SymbolKind = switch (self.transformer.ast.variableDeclarationKind(declaration)) {
                .@"var" => .variable_var,
                .let => .variable_let,
                .@"const" => .variable_const,
                .using, .await_using => return giveUp(self.transformer, "using declarations are unsupported in plugin trailing code", .{}),
            };
            const extra = declaration.data.extra;
            const start = self.transformer.ast.extra_data.items[extra + 1];
            const len = self.transformer.ast.extra_data.items[extra + 2];
            var i: u32 = 0;
            while (i < len) : (i += 1) {
                const declarator_raw = self.transformer.ast.extra_data.items[start + i];
                if (declarator_raw >= self.transformer.ast.nodes.items.len)
                    return giveUp(self.transformer, "plugin trailing declaration has an invalid declarator", .{});
                const declarator = self.transformer.ast.nodes.items[declarator_raw];
                if (declarator.tag != .variable_declarator)
                    return giveUp(self.transformer, "plugin trailing declaration has an unsupported declarator", .{});
                const binding = self.transformer.ast.readExtraNode(declarator.data.extra, 0);
                const symbol_id = (try self.registerSyntheticBinding(binding, symbol_kind)) orelse
                    return giveUp(self.transformer, "plugin trailing declaration lost its exact SymbolId", .{});
                const name = self.transformer.ast.getText(self.transformer.ast.getNode(binding).data.string_ref);
                const stable_name = try self.transformer.allocator.dupe(u8, name);
                generated_symbol_names.append(self.transformer.allocator, stable_name) catch {
                    self.transformer.allocator.free(stable_name);
                    return error.OutOfMemory;
                };
                try generated_symbols.put(self.transformer.allocator, stable_name, symbol_id);
            }
        }
    }

    /// Collect only identifier nodes that occur in lexical reference positions.
    /// The parser also tags static member and object property names as
    /// `identifier_reference`; those names must not resolve to lexical symbols.
    const InjectedReference = struct { raw: u32, scope: ScopeId };

    fn collectInjectedReferenceNodeIndices(self: *AstTransformCtx, root: NodeIndex) Error![]InjectedReference {
        const transformer = self.transformer;
        const allocator = transformer.allocator;
        const ast = transformer.ast;
        if (root.isNone() or ast.nodes.items.len == 0) return &.{};

        var visited = try allocator.alloc(bool, ast.nodes.items.len);
        defer allocator.free(visited);
        @memset(visited, false);

        var references: std.ArrayList(InjectedReference) = .empty;
        errdefer references.deinit(allocator);
        const Work = struct { node: NodeIndex, scope: ScopeId };
        var stack: std.ArrayList(Work) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, .{ .node = root, .scope = self.insertion_scope });

        while (stack.pop()) |work| {
            const idx = work.node;
            if (idx.isNone()) continue;
            const raw = @backingInt(idx);
            if (raw >= ast.nodes.items.len or visited[raw]) continue;
            visited[raw] = true;

            const node = ast.nodes.items[raw];
            switch (node.tag) {
                .identifier_reference, .assignment_target_identifier, .jsx_identifier => {
                    try references.append(allocator, .{ .raw = raw, .scope = work.scope });
                    continue;
                },
                .static_member_expression => {
                    // Its first extra is the object and its second extra is the
                    // IdentifierName property. Only the object is an expression.
                    const extra = node.data.extra;
                    if (extra < ast.extra_data.items.len) {
                        const object: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[extra]));
                        if (!object.isNone()) try stack.append(allocator, .{ .node = object, .scope = work.scope });
                    }
                    continue;
                },
                .object_property => {
                    // Match semantic analysis: `{foo}` uses foo as a lexical
                    // reference, `{foo: value}` uses only value, and `{[key]:
                    // value}` evaluates both the computed key and the value.
                    const key = node.data.binary.left;
                    const value = node.data.binary.right;
                    if (!key.isNone()) {
                        const key_node = ast.getNode(key);
                        if (value.isNone() or key_node.tag == .computed_property_key)
                            try stack.append(allocator, .{ .node = key, .scope = work.scope });
                    }
                    if (!value.isNone()) try stack.append(allocator, .{ .node = value, .scope = work.scope });
                    continue;
                },
                else => {},
            }

            var child_scope = work.scope;
            if (node.tag == .arrow_function_expression and transformer.semantic_edit_enabled) {
                const editor = transformer.semantic_editor orelse
                    return giveUp(self.transformer, "injected arrow scope has no semantic editor", .{});
                const scope_raw = editor.scope_owner_map.get(raw) orelse
                    return giveUp(self.transformer, "injected arrow has no exact function scope owner", .{});
                child_scope = @fromBackingInt(scope_raw);
            }
            var children = ast_walk.children(ast, node);
            while (children.next()) |child| {
                if (!child.isNone() and @backingInt(child) < ast.nodes.items.len)
                    try stack.append(allocator, .{ .node = child, .scope = child_scope });
            }
        }

        return references.toOwnedSlice(allocator);
    }

    /// Bind references parsed from plugin text at the scope where the
    /// trailing statement is inserted. The spelling is used once here to
    /// resolve the source binding; all later consumers receive its exact ID.
    fn bindInjectedReferences(
        self: *AstTransformCtx,
        root: NodeIndex,
        generated_symbols: *const std.StringHashMapUnmanaged(SymbolId),
    ) Error!void {
        const transformer = self.transformer;
        if (self.insertion_scope.isNone()) {
            // Graphless transformer calls have no lexical identity contract.
            // A semantic edit, however, cannot silently lose this owner.
            if (transformer.semantic_edit_enabled)
                return giveUp(self.transformer, "plugin trailing code has no exact insertion ScopeId", .{});
            return;
        }

        const scopes = if (transformer.semantic_editor) |*editor| editor.scopes.items else transformer.scopes;
        const scope_maps = if (transformer.semantic_editor) |*editor| editor.scope_maps.items else transformer.scope_maps;
        if (self.insertion_scope.toIndex() >= scopes.len or self.insertion_scope.toIndex() >= scope_maps.len)
            return giveUp(self.transformer, "plugin trailing code has an invalid insertion ScopeId", .{});

        const references = try self.collectInjectedReferenceNodeIndices(root);
        defer transformer.allocator.free(references);

        for (references) |injected_reference| {
            const raw = injected_reference.raw;
            if (raw >= transformer.ast.nodes.items.len) continue;
            const reference: NodeIndex = @fromBackingInt(@intCast(raw));
            const node = transformer.ast.nodes.items[raw];

            const raw_name = transformer.ast.getText(node.data.string_ref);
            var decode_buffer: [256]u8 = undefined;
            var name = raw_name;
            if (Scanner.decodeIdentifierEscapesInto(raw_name, &decode_buffer)) |decoded_name| {
                if (!std.mem.eql(u8, raw_name, decoded_name)) {
                    const normalized_span = try transformer.ast.addString(decoded_name);
                    transformer.ast.nodes.items[raw].span = normalized_span;
                    transformer.ast.nodes.items[raw].data.string_ref = normalized_span;
                    name = decoded_name;
                }
            }
            if (generated_symbols.get(name)) |symbol_id| {
                try self.bindReferenceToSymbol(reference, symbol_id);
            } else if (transformer.lexicalSymbolIdAtScope(name, injected_reference.scope)) |raw_id| {
                if (transformer.semantic_edit_enabled) {
                    try transformer.trackExactOutputReference(reference, raw_id);
                } else {
                    if (transformer.symbol_ids.items.len <= raw)
                        try transformer.symbol_ids.appendNTimes(transformer.allocator, null, raw + 1 - transformer.symbol_ids.items.len);
                    if (transformer.symbol_ids.items[raw]) |existing| {
                        if (existing != raw_id) return giveUp(self.transformer, "plugin trailing reference changed SymbolId", .{});
                    } else transformer.symbol_ids.items[raw] = raw_id;
                }
            } else {
                try transformer.markExplicitGlobalReference(reference);
            }
        }
    }

    /// 파싱된 AST에서 노드를 재귀적으로 transformer AST에 복사한다.
    fn copyNodeFromParsedAst(self: *AstTransformCtx, src_ast: *const Ast, src_idx: NodeIndex) Error!NodeIndex {
        if (src_idx.isNone()) return .none;
        const src_node = src_ast.nodes.items[@backingInt(src_idx)];

        // 소스 텍스트 참조 → string_table로 복사 (span이 src_ast.source를 참조하므로)
        var new_span = src_node.span;
        if (src_node.span.start & ast_mod.Ast.STRING_TABLE_BIT == 0 and
            src_node.span.start < src_node.span.end and
            src_node.span.end <= @as(u32, @intCast(src_ast.source.len)))
        {
            const text = src_ast.source[src_node.span.start..src_node.span.end];
            new_span = self.transformer.ast.addString(text) catch return error.OutOfMemory;
        }

        // data 복사는 태그에 따라 다름 — 간단한 노드만 지원
        return switch (src_node.tag) {
            // 리프 노드: data를 그대로 복사하되 span 갱신
            .identifier_reference,
            .assignment_target_identifier,
            .binding_identifier,
            .string_literal,
            .numeric_literal,
            .boolean_literal,
            .null_literal,
            .this_expression,
            => self.transformer.ast.addNode(.{
                .tag = src_node.tag,
                .span = new_span,
                .data = .{ .string_ref = new_span },
            }),

            // BigInt literals are source-span values with no target lowering.
            // Keep the parser's data variant intact while relocating the span.
            .bigint_literal => self.transformer.ast.addNode(.{
                .tag = .bigint_literal,
                .span = new_span,
                .data = src_node.data,
            }),

            // Injected statements are appended after their containing function
            // has been visited, so copied regex literals must explicitly pass
            // through the normal target-specific regex transform.
            .regexp_literal => blk: {
                const copied = try self.transformer.ast.addNode(.{
                    .tag = .regexp_literal,
                    .span = new_span,
                    .data = .{ .string_ref = new_span },
                });
                break :blk try self.transformer.visitNode(copied);
            },

            // Template chunks are leaves whose source span stores raw text.
            .template_element => self.transformer.ast.addNode(.{
                .tag = .template_element,
                .span = new_span,
                .data = .{ .none = src_node.data.none },
            }),

            // 단항: operand 재귀 복사
            .expression_statement,
            .return_statement,
            .throw_statement,
            .break_statement,
            .spread_element,
            => blk: {
                const source_operand = src_node.data.unary.operand;
                const new_operand = try self.copyNodeFromParsedAst(src_ast, source_operand);
                if (!source_operand.isNone() and new_operand.isNone()) break :blk .none;
                break :blk self.transformer.ast.addNode(.{
                    .tag = src_node.tag,
                    .span = new_span,
                    .data = .{ .unary = .{ .operand = new_operand, .flags = src_node.data.unary.flags } },
                });
            },

            // Unary operators use extra = [operand, operator], unlike the
            // statement nodes above which store their child in .unary.
            .unary_expression => blk: {
                const e = src_node.data.extra;
                if (e > src_ast.extra_data.items.len or src_ast.extra_data.items.len - e < 2) break :blk .none;
                const operand_source = src_ast.readExtraNode(e, 0);
                if (operand_source.isNone()) break :blk .none;
                const operand = try self.copyNodeFromParsedAst(src_ast, operand_source);
                if (operand.isNone()) break :blk .none;
                const operator = src_ast.extra_data.items[e + 1];
                break :blk self.addExtraNode(.unary_expression, new_span, &.{
                    @backingInt(operand), operator,
                });
            },

            // Update operators use the same extra = [operand, operator]
            // layout, while their operand is an assignment target.
            .update_expression => blk: {
                const e = src_node.data.extra;
                if (e > src_ast.extra_data.items.len or src_ast.extra_data.items.len - e < 2) break :blk .none;
                const operand_source = src_ast.readExtraNode(e, 0);
                if (operand_source.isNone()) break :blk .none;
                const operand = try self.copyNodeFromParsedAst(src_ast, operand_source);
                if (operand.isNone()) break :blk .none;
                const operator = src_ast.extra_data.items[e + 1];
                break :blk self.addExtraNode(.update_expression, new_span, &.{
                    @backingInt(operand), operator,
                });
            },

            // 이항: left/right 재귀 복사
            .assignment_expression,
            .binary_expression,
            .logical_expression,
            .object_property,
            => blk: {
                const new_left = try self.copyNodeFromParsedAst(src_ast, src_node.data.binary.left);
                const new_right = try self.copyNodeFromParsedAst(src_ast, src_node.data.binary.right);
                break :blk self.transformer.ast.addNode(.{
                    .tag = src_node.tag,
                    .span = new_span,
                    .data = .{ .binary = .{ .left = new_left, .right = new_right, .flags = src_node.data.binary.flags } },
                });
            },

            // 리스트: 각 요소 재귀 복사
            .object_expression,
            .array_expression,
            .sequence_expression,
            .template_literal,
            .formal_parameters,
            => blk: {
                const src_list = src_node.data.list;
                if (src_list.start > src_ast.extra_data.items.len or
                    src_list.len > src_ast.extra_data.items.len - src_list.start) break :blk .none;
                const scratch_top = self.transformer.scratch.items.len;
                defer self.transformer.scratch.shrinkRetainingCapacity(scratch_top);
                var i: u32 = 0;
                while (i < src_list.len) : (i += 1) {
                    const elem_raw = src_ast.extra_data.items[src_list.start + i];
                    if (elem_raw >= src_ast.nodes.items.len) break :blk .none;
                    const copied = try self.copyNodeFromParsedAst(src_ast, @fromBackingInt(@intCast(elem_raw)));
                    if (copied.isNone()) break :blk .none;
                    try self.transformer.scratch.append(self.transformer.allocator, copied);
                }
                const new_list = try self.transformer.ast.addNodeList(
                    self.transformer.scratch.items[scratch_top..],
                );
                break :blk self.transformer.ast.addNode(.{
                    .tag = src_node.tag,
                    .span = new_span,
                    .data = .{ .list = new_list },
                });
            },

            // Computed object property names contain an expression whose
            // lexical references must survive the plugin AST copy.
            .computed_property_key => blk: {
                const operand = try self.copyNodeFromParsedAst(src_ast, src_node.data.unary.operand);
                break :blk self.transformer.ast.addNode(.{
                    .tag = .computed_property_key,
                    .span = new_span,
                    .data = .{ .unary = .{ .operand = operand, .flags = src_node.data.unary.flags } },
                });
            },

            // If branches without blocks introduce no new lexical scope owner.
            // The tree gate below rejects block bodies and any other unsupported
            // descendant before the parser-produced ternary children are copied.
            .if_statement => blk: {
                const source = src_node.data.ternary;
                const test_expr = try self.copyNodeFromParsedAst(src_ast, source.a);
                const consequent = try self.copyNodeFromParsedAst(src_ast, source.b);
                const alternate = try self.copyNodeFromParsedAst(src_ast, source.c);
                if (test_expr.isNone() or consequent.isNone() or
                    (!source.c.isNone() and alternate.isNone())) break :blk .none;
                break :blk self.transformer.ast.addNode(.{
                    .tag = .if_statement,
                    .span = new_span,
                    .data = .{ .ternary = .{ .a = test_expr, .b = consequent, .c = alternate } },
                });
            },

            // The switch-scope gate above excludes declarations, leaving the
            // discriminant, case tests, and case statements in insertion scope.
            .switch_statement => blk: {
                const e = src_node.data.extra;
                if (e > src_ast.extra_data.items.len or src_ast.extra_data.items.len - e < 3) break :blk .none;
                const discriminant_source = src_ast.readExtraNode(e, 0);
                if (discriminant_source.isNone()) break :blk .none;
                const discriminant = try self.copyNodeFromParsedAst(src_ast, discriminant_source);
                if (discriminant.isNone()) break :blk .none;

                const cases_start = src_ast.extra_data.items[e + 1];
                const cases_len = src_ast.extra_data.items[e + 2];
                if (cases_start > src_ast.extra_data.items.len or cases_len > src_ast.extra_data.items.len - cases_start)
                    break :blk .none;

                var cases: std.ArrayList(NodeIndex) = .empty;
                defer cases.deinit(self.transformer.allocator);
                var i: u32 = 0;
                while (i < cases_len) : (i += 1) {
                    const raw = src_ast.extra_data.items[cases_start + i];
                    if (raw >= src_ast.nodes.items.len) break :blk .none;
                    const copied = try self.copyNodeFromParsedAst(src_ast, @fromBackingInt(@intCast(raw)));
                    if (copied.isNone()) break :blk .none;
                    try cases.append(self.transformer.allocator, copied);
                }
                const cases_list = try self.transformer.ast.addNodeList(cases.items);
                break :blk self.addExtraNode(.switch_statement, new_span, &.{
                    @backingInt(discriminant), cases_list.start, cases_list.len,
                });
            },

            .switch_case => blk: {
                const e = src_node.data.extra;
                if (e > src_ast.extra_data.items.len or src_ast.extra_data.items.len - e < 3) break :blk .none;
                const test_source = src_ast.readExtraNode(e, 0);
                const test_node = try self.copyNodeFromParsedAst(src_ast, test_source);
                if (!test_source.isNone() and test_node.isNone()) break :blk .none;

                const statements_start = src_ast.extra_data.items[e + 1];
                const statements_len = src_ast.extra_data.items[e + 2];
                if (statements_start > src_ast.extra_data.items.len or
                    statements_len > src_ast.extra_data.items.len - statements_start) break :blk .none;

                var statements: std.ArrayList(NodeIndex) = .empty;
                defer statements.deinit(self.transformer.allocator);
                var i: u32 = 0;
                while (i < statements_len) : (i += 1) {
                    const raw = src_ast.extra_data.items[statements_start + i];
                    if (raw >= src_ast.nodes.items.len) break :blk .none;
                    const copied = try self.copyNodeFromParsedAst(src_ast, @fromBackingInt(@intCast(raw)));
                    if (copied.isNone()) break :blk .none;
                    try statements.append(self.transformer.allocator, copied);
                }
                const statement_list = try self.transformer.ast.addNodeList(statements.items);
                break :blk self.addExtraNode(.switch_case, new_span, &.{
                    @backingInt(test_node), statement_list.start, statement_list.len,
                });
            },

            // Conditional expressions contain three independently evaluated
            // branches. Copy each branch so references in the selected output
            // keep their source SymbolIds after plugin insertion.
            .conditional_expression => blk: {
                const source = src_node.data.ternary;
                const a = try self.copyNodeFromParsedAst(src_ast, source.a);
                const b = try self.copyNodeFromParsedAst(src_ast, source.b);
                const c = try self.copyNodeFromParsedAst(src_ast, source.c);
                if ((!source.a.isNone() and a.isNone()) or
                    (!source.b.isNone() and b.isNone()) or
                    (!source.c.isNone() and c.isNone())) break :blk .none;
                break :blk self.transformer.ast.addNode(.{
                    .tag = .conditional_expression,
                    .span = new_span,
                    .data = .{ .ternary = .{ .a = a, .b = b, .c = c } },
                });
            },

            // Parentheses are a transparent expression wrapper, but their
            // operand still carries lexical references that must be copied.
            .parenthesized_expression => blk: {
                const source = src_node.data.unary;
                const operand = try self.copyNodeFromParsedAst(src_ast, source.operand);
                if (!source.operand.isNone() and operand.isNone()) break :blk .none;
                break :blk self.transformer.ast.addNode(.{
                    .tag = .parenthesized_expression,
                    .span = new_span,
                    .data = .{ .unary = .{ .operand = operand, .flags = source.flags } },
                });
            },

            // Identifier-only var/let/const declarations. Keeping the binding
            // node in the copied AST lets insertion-scope registration attach
            // its producer-selected SymbolId before references are resolved.
            .variable_declaration => blk: {
                const kind = src_ast.variableDeclarationKind(src_node);
                if (kind != .@"var" and kind != .let and kind != .@"const") break :blk .none;
                const e = src_node.data.extra;
                if (e > src_ast.extra_data.items.len or src_ast.extra_data.items.len - e < 3) break :blk .none;
                const src_start = src_ast.extra_data.items[e + 1];
                const src_len = src_ast.extra_data.items[e + 2];
                if (src_start > src_ast.extra_data.items.len or src_len > src_ast.extra_data.items.len - src_start)
                    break :blk .none;

                var i: u32 = 0;
                while (i < src_len) : (i += 1) {
                    const raw = src_ast.extra_data.items[src_start + i];
                    if (raw >= src_ast.nodes.items.len) break :blk .none;
                    const declarator = src_ast.nodes.items[raw];
                    if (declarator.tag != .variable_declarator) break :blk .none;
                    const de = declarator.data.extra;
                    if (de > src_ast.extra_data.items.len or src_ast.extra_data.items.len - de < 3)
                        break :blk .none;
                    const binding = src_ast.readExtraNode(de, 0);
                    if (binding.isNone() or src_ast.getNode(binding).tag != .binding_identifier or
                        !src_ast.readExtraNode(de, 1).isNone()) break :blk .none;
                }

                const scratch_top = self.transformer.scratch.items.len;
                defer self.transformer.scratch.shrinkRetainingCapacity(scratch_top);
                i = 0;
                while (i < src_len) : (i += 1) {
                    const raw = src_ast.extra_data.items[src_start + i];
                    const copied = try self.copyNodeFromParsedAst(src_ast, @fromBackingInt(@intCast(raw)));
                    if (copied.isNone()) break :blk .none;
                    try self.transformer.scratch.append(self.transformer.allocator, copied);
                }
                const list = try self.transformer.ast.addNodeList(self.transformer.scratch.items[scratch_top..]);
                const extra = try self.transformer.ast.addExtras(&.{
                    src_ast.extra_data.items[e],
                    list.start,
                    list.len,
                });
                break :blk self.transformer.ast.addNode(.{
                    .tag = .variable_declaration,
                    .span = new_span,
                    .data = .{ .extra = extra },
                });
            },

            // A variable declarator's binding and initializer are copied
            // independently. Type annotations are rejected because plugin
            // trailing code is parsed as JavaScript.
            .variable_declarator => blk: {
                const e = src_node.data.extra;
                if (e > src_ast.extra_data.items.len or src_ast.extra_data.items.len - e < 3) break :blk .none;
                const name = src_ast.readExtraNode(e, 0);
                const type_annotation = src_ast.readExtraNode(e, 1);
                const initializer = src_ast.readExtraNode(e, 2);
                if (name.isNone() or src_ast.getNode(name).tag != .binding_identifier or !type_annotation.isNone())
                    break :blk .none;
                const copied_name = try self.copyNodeFromParsedAst(src_ast, name);
                const copied_initializer = if (initializer.isNone()) .none else try self.copyNodeFromParsedAst(src_ast, initializer);
                if (copied_name.isNone() or (!initializer.isNone() and copied_initializer.isNone())) break :blk .none;
                const extra = try self.transformer.ast.addExtras(&.{
                    @backingInt(copied_name),
                    @backingInt(NodeIndex.none),
                    @backingInt(copied_initializer),
                });
                break :blk self.transformer.ast.addNode(.{
                    .tag = .variable_declarator,
                    .span = new_span,
                    .data = .{ .extra = extra },
                });
            },

            // extra 노드 (static_member_expression, call_expression 등):
            // extra_data를 복사하되, 자식 노드 인덱스는 재귀 복사
            .static_member_expression => blk: {
                const e = src_node.data.extra;
                const obj = try self.copyNodeFromParsedAst(src_ast, @fromBackingInt(@intCast(src_ast.extra_data.items[e])));
                const prop = try self.copyNodeFromParsedAst(src_ast, @fromBackingInt(@intCast(src_ast.extra_data.items[e + 1])));
                const flags = src_ast.extra_data.items[e + 2];
                break :blk self.addExtraNode(.static_member_expression, new_span, &.{
                    @backingInt(obj), @backingInt(prop), flags,
                });
            },

            // Computed member keys are evaluated expressions. Copy both the
            // receiver and key so inserted references keep their source
            // SymbolIds after the plugin AST is attached to the retained graph.
            .computed_member_expression => blk: {
                const e = src_node.data.extra;
                if (e > src_ast.extra_data.items.len or src_ast.extra_data.items.len - e < 3) break :blk .none;
                const object_source = src_ast.readExtraNode(e, 0);
                const property_source = src_ast.readExtraNode(e, 1);
                if (object_source.isNone() or property_source.isNone()) break :blk .none;
                const object = try self.copyNodeFromParsedAst(src_ast, object_source);
                const property = try self.copyNodeFromParsedAst(src_ast, property_source);
                if (object.isNone() or property.isNone()) break :blk .none;
                const flags = src_ast.extra_data.items[e + 2];
                break :blk self.addExtraNode(.computed_member_expression, new_span, &.{
                    @backingInt(object), @backingInt(property), flags,
                });
            },

            // Calls and constructors share the same extra-data layout. Copy
            // the callee and each argument so inserted references keep their
            // exact identity through the output graph audit.
            .call_expression, .new_expression => blk: {
                const e = src_node.data.extra;
                if (e > src_ast.extra_data.items.len or src_ast.extra_data.items.len - e < 4) break :blk .none;
                const callee_source = src_ast.readExtraNode(e, 0);
                const args_start = src_ast.extra_data.items[e + 1];
                const args_len = src_ast.extra_data.items[e + 2];
                const flags = src_ast.extra_data.items[e + 3];
                if (callee_source.isNone() or args_start > src_ast.extra_data.items.len or
                    args_len > src_ast.extra_data.items.len - args_start) break :blk .none;
                const callee = try self.copyNodeFromParsedAst(src_ast, callee_source);
                if (callee.isNone()) break :blk .none;

                const scratch_top = self.transformer.scratch.items.len;
                defer self.transformer.scratch.shrinkRetainingCapacity(scratch_top);
                var i: u32 = 0;
                while (i < args_len) : (i += 1) {
                    const raw = src_ast.extra_data.items[args_start + i];
                    if (raw >= src_ast.nodes.items.len) break :blk .none;
                    const argument = try self.copyNodeFromParsedAst(src_ast, @fromBackingInt(@intCast(raw)));
                    if (argument.isNone()) break :blk .none;
                    try self.transformer.scratch.append(self.transformer.allocator, argument);
                }
                const args = try self.transformer.ast.addNodeList(self.transformer.scratch.items[scratch_top..]);
                break :blk self.addExtraNode(src_node.tag, new_span, &.{
                    @backingInt(callee), args.start, args.len, flags,
                });
            },

            // Tagged templates store [tag expression, template literal, flags].
            // Both children may carry source SymbolIds through the retained graph.
            .tagged_template_expression => blk: {
                const e = src_node.data.extra;
                if (e > src_ast.extra_data.items.len or src_ast.extra_data.items.len - e < 3) break :blk .none;
                const tag_source = src_ast.readExtraNode(e, 0);
                const template_source = src_ast.readExtraNode(e, 1);
                if (tag_source.isNone() or template_source.isNone()) break :blk .none;
                const tag = try self.copyNodeFromParsedAst(src_ast, tag_source);
                const template = try self.copyNodeFromParsedAst(src_ast, template_source);
                if (tag.isNone() or template.isNone()) break :blk .none;
                const flags = src_ast.extra_data.items[e + 2];
                break :blk self.addExtraNode(.tagged_template_expression, new_span, &.{
                    @backingInt(tag), @backingInt(template), flags,
                });
            },

            // Empty-parameter concise arrows capture every lexical identifier
            // from the surrounding insertion scope. Their separate function
            // scope has no bindings to register, so retaining the arrow node
            // preserves both syntax and exact captured SymbolIds.
            .arrow_function_expression => blk: {
                if (!(try self.isCaptureOnlyArrow(src_ast, src_idx))) break :blk .none;
                const e = src_node.data.extra;
                if (e > src_ast.extra_data.items.len or src_ast.extra_data.items.len - e < 3) break :blk .none;
                const params_source = src_ast.readExtraNode(e, ast_mod.ArrowExtra.params);
                const body_source = src_ast.readExtraNode(e, ast_mod.ArrowExtra.body);
                if (params_source.isNone() or body_source.isNone()) break :blk .none;
                const params = try self.copyNodeFromParsedAst(src_ast, params_source);
                const body = try self.copyNodeFromParsedAst(src_ast, body_source);
                if (params.isNone() or body.isNone()) break :blk .none;
                const flags = src_ast.extra_data.items[e + ast_mod.ArrowExtra.flags];
                break :blk self.addExtraNode(.arrow_function_expression, new_span, &.{
                    @backingInt(params), @backingInt(body), flags,
                });
            },

            // 지원하지 않는 노드: data에 AST 인덱스가 포함될 수 있으므로
            // raw 복사는 dangling index 위험. 안전하게 스킵.
            else => .none,
        };
    }

    // --- 코드 생성 ---

    /// 함수 body를 self-contained 코드 문자열로 직렬화.
    /// closure 변수가 있으면 `const {v1, v2} = this.__closure;`를 body 앞에 삽입.
    /// 반환된 슬라이스는 caller가 getAllocator().free()로 해제해야 한다.
    pub fn generateCode(
        self: *AstTransformCtx,
        func_name: []const u8,
        body_idx: NodeIndex,
        closure_vars: []const worklet_mod.ClosureVar,
        params: ast_mod.NodeList,
        flags: u32,
    ) Error![]const u8 {
        return worklet_mod.generateInitCode(
            self.transformer,
            func_name,
            body_idx,
            closure_vars,
            params,
            flags,
        );
    }
};

const trailing_scope_fixture_count = 10;

test "plugin injected direct eval publishes exact dynamic scope history" {
    const Case = struct { code: []const u8, direct: bool, top_level: bool = false };
    const cases = [_]Case{
        .{ .code = "throw eval('shared');", .direct = true },
        .{ .code = "throw \\u0065val('shared');", .direct = true },
        .{ .code = "throw globalThis.eval('shared');", .direct = false },
        .{ .code = "console.log('eval(shared)');", .direct = false },
        .{ .code = "throw eval('shared');", .direct = true, .top_level = true },
        .{ .code = "throw globalThis.eval('shared');", .direct = false, .top_level = true },
    };
    const State = struct {
        code: []const u8,
        insertion: ScopeId = .none,
        fn inject(context: ?*anyopaque, api: *AstTransformCtx, info: FunctionInfo) @import("../bundler/ports/plugin.zig").PluginError!void {
            if (!std.mem.eql(u8, info.name orelse return, "marker")) return;
            const state: *@This() = @ptrCast(@alignCast(context.?));
            state.insertion = api.insertion_scope;
            const statements = try api.parseAndInjectStatements(state.code);
            defer api.getAllocator().free(statements);
            for (statements) |statement| try api.addTrailingStatement(statement);
        }
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var scanner = try Scanner.init(a, if (case.top_level)
            "var shared = 40; function marker() {} marker();"
        else
            "function outer(shared) { function marker() {} marker(); } outer(40);");
        var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
        _ = try parser.parse();
        var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
        analyzer.enable_exact_declaration_anchors = true;
        analyzer.enable_source_external_origins = true;
        analyzer.collect_unresolved_reference_nodes = true;
        try analyzer.analyze();
        var state = State{ .code = case.code };
        const plugins = [_]transformer_mod.Plugin{.{ .name = "injected-eval", .context = &state, .onFunction = State.inject }};
        var transformer = try Transformer.init(a, &parser.ast, .{ .plugins = &plugins });
        try transformer.initSymbolIds(analyzer.symbol_ids.items);
        transformer.symbols = analyzer.symbols.items;
        transformer.references = analyzer.references.items;
        transformer.scopes = analyzer.scopes.items;
        transformer.scope_maps = analyzer.scope_maps.items;
        transformer.scope_owner_map = analyzer.scope_owner_map;
        transformer.node_scope_provenance = analyzer.node_scope_provenance;
        transformer.scope_history = analyzer.scope_history;
        transformer.source_owned_retirements = analyzer.source_owned_retirements;
        transformer.unresolved_references = &analyzer.unresolved_references;
        transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
        transformer.semantic_edit_enabled = true;
        _ = try transformer.transform();
        const edited = (try transformer.finishSemanticEdit()) orelse return error.TestUnexpectedResult;
        try std.testing.expect(!state.insertion.isNone());
        var scope = state.insertion;
        while (!scope.isNone()) {
            try std.testing.expectEqual(case.direct, edited.scopes[scope.toIndex()].subtree_has_direct_eval);
            try std.testing.expect(!edited.scopes[scope.toIndex()].subtree_has_with);
            try std.testing.expect(!edited.scope_history.source_scopes[scope.toIndex()].subtree_has_direct_eval);
            try std.testing.expectEqual(analyzer.scopes.items[scope.toIndex()].parent, edited.scopes[scope.toIndex()].parent);
            scope = edited.scopes[scope.toIndex()].parent;
        }
        const history = try @import("../semantic/scope_frame_history.zig").validateAndIndex(a, transformer.ast, edited.scopes, &edited.scope_owner_map, &edited.scope_history, null);
        try std.testing.expect(history.valid);
    }
}

const trailing_scope_fixture_names = [_][]const u8{
    "shared", "shared", "value2", "value3", "value4", "value5", "value6", "value7", "value8", "value9",
};
const trailing_scope_fixture_kinds = [_][]const u8{
    "const", "let", "var", "const", "let", "var", "var", "let", "var", "const",
};
const trailing_scope_fixture_symbol_kinds = [_]SymbolKind{
    .variable_const, .variable_let, .variable_var, .variable_const, .variable_let,
    .variable_var,   .variable_var, .variable_let, .variable_var,   .variable_const,
};

const TrailingScopeFixtureState = struct {
    insertion_scopes: [trailing_scope_fixture_count]?u32 = @splat(null),
};

fn injectIdentityFixtureTrailingCode(
    ctx: ?*anyopaque,
    api: *AstTransformCtx,
    func: FunctionInfo,
) @import("../bundler/ports/plugin.zig").PluginError!void {
    const name = func.name orelse return;
    if (!std.mem.startsWith(u8, name, "marker")) return;
    const index = std.fmt.parseInt(usize, name["marker".len..], 10) catch return error.PluginFailed;
    if (index >= trailing_scope_fixture_count) return error.PluginFailed;
    const state: *TrailingScopeFixtureState = @ptrCast(@alignCast(ctx orelse return error.PluginFailed));
    state.insertion_scopes[index] = @backingInt(api.insertion_scope);
    const code = try std.fmt.allocPrint(
        api.getAllocator(),
        "__pluginBinding{d}; {s} __pluginBinding{d} = {s}; __pluginBinding{d};",
        .{ index, trailing_scope_fixture_kinds[index], index, trailing_scope_fixture_names[index], index },
    );
    defer api.getAllocator().free(code);
    const statements = try api.parseAndInjectStatements(code);
    defer api.getAllocator().free(statements);
    for (statements) |statement| try api.addTrailingStatement(statement);
}

test "NAPI trailing declarations and references keep exact binding and insertion scope" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scanner = try @import("../lexer/scanner.zig").Scanner.init(alloc,
        \\let shared = 0; function marker0() {}
        \\{ const shared = 1; function marker1() {} }
        \\function outer2() { let value2 = 2; function marker2() {} { const value3 = 3; function marker3() {} } }
        \\function outer4(value7) { let value4 = 4; function marker4() {} function marker7() {} function inner5() { let value5 = 5; function marker5() {} { let value6 = 6; function marker6() {} } } }
        \\let value8 = 8; class C { method() { function marker8() {} } }
        \\let value9 = 9; const arrow9 = () => { function marker9() {} };
    );
    var parser = @import("../parser/parser.zig").Parser.init(alloc, &scanner);
    _ = try parser.parse();

    var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(alloc, &parser.ast);
    try analyzer.analyze();
    var expected_scopes: [trailing_scope_fixture_count]?u32 = @splat(null);
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .function_declaration or node.data.extra >= parser.ast.extra_data.items.len) continue;
        const name_raw = parser.ast.extra_data.items[node.data.extra];
        if (name_raw >= parser.ast.nodes.items.len) continue;
        const name_node = parser.ast.nodes.items[name_raw];
        if (name_node.tag != .binding_identifier) continue;
        const name = parser.ast.getText(name_node.data.string_ref);
        for (0..trailing_scope_fixture_count) |index| {
            const expected_name = try std.fmt.allocPrint(alloc, "marker{d}", .{index});
            if (!std.mem.eql(u8, name, expected_name)) continue;
            const function_scope = analyzer.scope_owner_map.get(@intCast(raw)) orelse return error.TestUnexpectedResult;
            expected_scopes[index] = @backingInt(analyzer.scopes.items[function_scope].parent);
        }
    }

    var expected_ids: [trailing_scope_fixture_count]?usize = @splat(null);
    for (0..trailing_scope_fixture_count) |index| {
        try std.testing.expect(expected_scopes[index] != null);
        var scope: ScopeId = @fromBackingInt(expected_scopes[index].?);
        var hops: usize = 0;
        while (!scope.isNone() and hops < analyzer.scopes.items.len) : (hops += 1) {
            const scope_index = scope.toIndex();
            if (analyzer.scope_maps.items[scope_index].get(trailing_scope_fixture_names[index])) |symbol| {
                expected_ids[index] = symbol;
                break;
            }
            scope = analyzer.scopes.items[scope_index].parent;
        }
        try std.testing.expect(expected_ids[index] != null);
    }
    var state = TrailingScopeFixtureState{};

    const plugins = [_]transformer_mod.Plugin{.{
        .name = "exact-trailing-reference-test",
        .context = @ptrCast(&state),
        .onFunction = injectIdentityFixtureTrailingCode,
    }};
    var transformer = try Transformer.init(alloc, &parser.ast, .{ .plugins = &plugins });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;

    const root = try transformer.transform();
    const live_editor = if (transformer.semantic_editor) |*editor| editor else return error.TestUnexpectedResult;
    var live_generated_symbol_count: usize = 0;
    for (transformer.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .binding_identifier) continue;
        const name = transformer.ast.getText(node.data.string_ref);
        for (0..trailing_scope_fixture_count) |index| {
            const expected_name = try std.fmt.allocPrint(alloc, "__pluginBinding{d}", .{index});
            if (!std.mem.eql(u8, name, expected_name)) continue;
            const binding: NodeIndex = @fromBackingInt(@intCast(raw));
            const sid = transformer.getSymbolIdAt(binding) orelse return error.TestUnexpectedResult;
            const symbol = live_editor.symbols.items[sid];
            const insertion_scope: ScopeId = @fromBackingInt(state.insertion_scopes[index].?);
            const expected_owner = if (symbol.kind == .variable_var)
                transformer.nearestVarScope(insertion_scope)
            else
                insertion_scope;
            try std.testing.expectEqual(trailing_scope_fixture_symbol_kinds[index], symbol.kind);
            try std.testing.expectEqual(expected_owner, symbol.scope_id);
            try std.testing.expectEqual(insertion_scope, symbol.origin_scope);
            live_generated_symbol_count += 1;
        }
    }
    try std.testing.expectEqual(trailing_scope_fixture_count, live_generated_symbol_count);
    const edited = (try transformer.finishSemanticEdit()).?;
    var found_references: [trailing_scope_fixture_count]bool = @splat(false);
    var found_reference_count: usize = 0;

    for (edited.references) |reference| {
        if (reference.node_index.isNone()) continue;
        const ref_node = transformer.ast.getNode(reference.node_index);
        if (ref_node.tag != .identifier_reference) continue;
        const ref_name = transformer.ast.getText(ref_node.data.string_ref);
        var fixture_index: ?usize = null;
        for (0..trailing_scope_fixture_count) |index| {
            if (std.mem.eql(u8, ref_name, trailing_scope_fixture_names[index]) and
                state.insertion_scopes[index] == @backingInt(reference.scope_id))
            {
                fixture_index = index;
                break;
            }
        }
        const index = fixture_index orelse continue;
        try std.testing.expect(!found_references[index]);
        found_references[index] = true;
        found_reference_count += 1;
        const sid = @backingInt(reference.symbol_id);
        try std.testing.expectEqual(@as(?u32, @intCast(sid)), edited.symbol_ids[@backingInt(reference.node_index)]);
        try std.testing.expectEqual(@as(u32, @intCast(expected_ids[index].?)), sid);
        try std.testing.expectEqual(expected_scopes[index].?, @backingInt(reference.scope_id));
        try std.testing.expectEqual(expected_scopes[index].?, state.insertion_scopes[index].?);
        try std.testing.expect(reference.flags.read);
    }

    try std.testing.expectEqual(trailing_scope_fixture_count, found_reference_count);
    for (found_references) |found| try std.testing.expect(found);
    try std.testing.expect(state.insertion_scopes[0].? != state.insertion_scopes[1].?);
    const nested_var_scope: ScopeId = @fromBackingInt(state.insertion_scopes[6].?);
    try std.testing.expect(nested_var_scope != transformer.nearestVarScope(nested_var_scope));

    var generated_symbol_ids: [trailing_scope_fixture_count]?u32 = @splat(null);
    var generated_binding_count: usize = 0;
    for (transformer.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .binding_identifier) continue;
        const name = transformer.ast.getText(node.data.string_ref);
        for (0..trailing_scope_fixture_count) |index| {
            const expected_name = try std.fmt.allocPrint(alloc, "__pluginBinding{d}", .{index});
            if (!std.mem.eql(u8, name, expected_name)) continue;
            try std.testing.expect(generated_symbol_ids[index] == null);
            const sid = edited.symbol_ids[raw] orelse return error.TestUnexpectedResult;
            generated_symbol_ids[index] = sid;
            generated_binding_count += 1;
            const symbol = edited.symbols.items[sid];
            try std.testing.expectEqual(trailing_scope_fixture_symbol_kinds[index], symbol.kind);
            const insertion_scope: ScopeId = @fromBackingInt(state.insertion_scopes[index].?);
            const expected_owner = if (symbol.kind == .variable_var)
                transformer.nearestVarScope(insertion_scope)
            else
                insertion_scope;
            try std.testing.expectEqual(@backingInt(expected_owner), @backingInt(symbol.scope_id));
        }
    }
    try std.testing.expectEqual(trailing_scope_fixture_count, generated_binding_count);

    var generated_reference_counts: [trailing_scope_fixture_count]usize = @splat(0);
    for (edited.references) |reference| {
        if (reference.node_index.isNone()) continue;
        const node = transformer.ast.getNode(reference.node_index);
        if (node.tag != .identifier_reference) continue;
        const name = transformer.ast.getText(node.data.string_ref);
        for (0..trailing_scope_fixture_count) |index| {
            const expected_name = try std.fmt.allocPrint(alloc, "__pluginBinding{d}", .{index});
            if (!std.mem.eql(u8, name, expected_name)) continue;
            const sid = generated_symbol_ids[index] orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(sid, @backingInt(reference.symbol_id));
            try std.testing.expectEqual(state.insertion_scopes[index].?, @backingInt(reference.scope_id));
            try std.testing.expectEqual(@as(?u32, sid), edited.symbol_ids[@backingInt(reference.node_index)]);
            generated_reference_counts[index] += 1;
        }
    }
    for (generated_reference_counts) |count| try std.testing.expectEqual(@as(usize, 2), count);
    _ = root;
}

const StaticMemberInjectedReferenceState = struct {
    binding: NodeIndex = .none,
    lexical_reference: NodeIndex = .none,
    property_nodes: [16]NodeIndex = @splat(.none),
    property_count: usize = 0,
};

const ObjectPropertyInjectedReferenceState = struct {
    binding: NodeIndex = .none,
    static_key_nodes: [16]NodeIndex = @splat(.none),
    static_key_count: usize = 0,
    computed_key_count: usize = 0,
};

fn injectObjectPropertyReferenceFixture(
    ctx: ?*anyopaque,
    api: *AstTransformCtx,
    func: FunctionInfo,
) @import("../bundler/ports/plugin.zig").PluginError!void {
    if (func.name == null or !std.mem.eql(u8, func.name.?, "marker")) return;
    const state: *ObjectPropertyInjectedReferenceState = @ptrCast(@alignCast(ctx orelse return error.PluginFailed));
    const statements = try api.parseAndInjectStatements(
        "const foo = 1; " ++
            "const obj0 = { foo: 0 }; " ++
            "const obj1 = { foo: 1, value: foo }; " ++
            "const obj2 = { outer: { foo: 2 } }; " ++
            "const obj3 = { [foo]: 3 }; " ++
            "const obj4 = { foo }; " ++
            "const obj5 = { outer: { [foo.foo]: 5 } }; " ++
            "const obj6 = [{ foo: foo }]; " ++
            "const obj7 = { [foo]: { foo: 7 } }; " ++
            "const obj8 = { outer: { foo: 8, [foo]: foo } }; " ++
            "const obj9 = { foo: 9, outer: [{ foo }, { [foo]: { foo: 10 } }] }; " ++
            "foo;",
    );
    defer api.getAllocator().free(statements);

    for (statements) |statement| {
        const statement_node = api.getNode(statement);
        if (statement_node.tag == .variable_declaration and state.binding.isNone()) {
            const extra = statement_node.data.extra;
            const start = api.transformer.ast.extra_data.items[extra + 1];
            const declarator_raw = api.transformer.ast.extra_data.items[start];
            const declarator = api.transformer.ast.nodes.items[declarator_raw];
            const binding = api.transformer.ast.readExtraNode(declarator.data.extra, 0);
            if (std.mem.eql(u8, api.getText(api.getNode(binding).data.string_ref), "foo"))
                state.binding = binding;
        }

        const reachable = try ast_walk.collectReachableNodeIndicesFrom(api.getAllocator(), api.transformer.ast, statement);
        defer api.getAllocator().free(reachable);
        for (reachable) |raw| {
            const reachable_node = api.transformer.ast.nodes.items[raw];
            if (reachable_node.tag == .computed_property_key) state.computed_key_count += 1;
            if (reachable_node.tag != .object_property) continue;
            const key = reachable_node.data.binary.left;
            const value = reachable_node.data.binary.right;
            if (key.isNone() or value.isNone()) continue;
            const key_node = api.getNode(key);
            if (key_node.tag != .identifier_reference or
                !std.mem.eql(u8, api.getText(key_node.data.string_ref), "foo")) continue;
            if (state.static_key_count >= state.static_key_nodes.len) return error.PluginFailed;
            state.static_key_nodes[state.static_key_count] = key;
            state.static_key_count += 1;
        }
        try api.addTrailingStatement(statement);
    }
}

test "NAPI injected object property keys do not bind lexical SymbolIds" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scanner = try @import("../lexer/scanner.zig").Scanner.init(alloc, "function marker() {}");
    var parser = @import("../parser/parser.zig").Parser.init(alloc, &scanner);
    _ = try parser.parse();
    var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(alloc, &parser.ast);
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    var state = ObjectPropertyInjectedReferenceState{};
    const plugins = [_]transformer_mod.Plugin{.{
        .name = "object-property-reference-context-test",
        .context = @ptrCast(&state),
        .onFunction = injectObjectPropertyReferenceFixture,
    }};
    var transformer = try Transformer.init(alloc, &parser.ast, .{ .plugins = &plugins });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    _ = try transformer.transform();

    try std.testing.expect(!state.binding.isNone());
    try std.testing.expectEqual(@as(usize, 8), state.static_key_count);
    try std.testing.expectEqual(@as(usize, 5), state.computed_key_count);
    const binding_symbol_id = transformer.getSymbolIdAt(state.binding) orelse return error.TestUnexpectedResult;
    for (state.static_key_nodes[0..state.static_key_count]) |key| {
        try std.testing.expectEqual(.identifier_reference, transformer.ast.getNode(key).tag);
        try std.testing.expectEqualStrings("foo", transformer.ast.getText(transformer.ast.getNode(key).data.string_ref));
        try std.testing.expect(transformer.getSymbolIdAt(key) == null);
    }

    const edited = (try transformer.finishSemanticEdit()).?;
    try std.testing.expectEqual(@as(u32, 11), edited.symbols.items[binding_symbol_id].reference_count);
    var exact_foo_reads: usize = 0;
    for (edited.references) |reference| {
        if (reference.flags.declare or @backingInt(reference.symbol_id) != binding_symbol_id) continue;
        try std.testing.expectEqual(.identifier_reference, transformer.ast.getNode(reference.node_index).tag);
        try std.testing.expectEqualStrings("foo", transformer.ast.getText(transformer.ast.getNode(reference.node_index).data.string_ref));
        exact_foo_reads += 1;
    }
    try std.testing.expectEqual(@as(usize, 11), exact_foo_reads);
}

fn injectStaticMemberReferenceFixture(
    ctx: ?*anyopaque,
    api: *AstTransformCtx,
    func: FunctionInfo,
) @import("../bundler/ports/plugin.zig").PluginError!void {
    if (func.name == null or !std.mem.eql(u8, func.name.?, "marker")) return;
    const state: *StaticMemberInjectedReferenceState = @ptrCast(@alignCast(ctx orelse return error.PluginFailed));
    const statements = try api.parseAndInjectStatements(
        "const foo = 1; obj.foo; x.foo; y.foo.foo; z.foo; obj.foo; foo.foo; " ++
            "y.foo.foo.foo; x.foo; z.foo; obj.foo.foo; foo;",
    );
    defer api.getAllocator().free(statements);

    for (statements) |statement| {
        const node = api.getNode(statement);
        if (node.tag == .variable_declaration) {
            const extra = node.data.extra;
            const start = api.transformer.ast.extra_data.items[extra + 1];
            const declarator_raw = api.transformer.ast.extra_data.items[start];
            const declarator = api.transformer.ast.nodes.items[declarator_raw];
            state.binding = api.transformer.ast.readExtraNode(declarator.data.extra, 0);
        } else if (node.tag == .expression_statement) {
            const expression = node.data.unary.operand;
            const expression_node = api.getNode(expression);
            if (expression_node.tag == .identifier_reference and
                std.mem.eql(u8, api.getText(expression_node.data.string_ref), "foo"))
            {
                state.lexical_reference = expression;
            }
        }

        const reachable = try ast_walk.collectReachableNodeIndicesFrom(api.getAllocator(), api.transformer.ast, statement);
        defer api.getAllocator().free(reachable);
        for (reachable) |raw| {
            const reachable_node = api.transformer.ast.nodes.items[raw];
            if (reachable_node.tag != .static_member_expression) continue;
            const property_raw = api.transformer.ast.extra_data.items[reachable_node.data.extra + 1];
            if (state.property_count >= state.property_nodes.len) return error.PluginFailed;
            state.property_nodes[state.property_count] = @fromBackingInt(@intCast(property_raw));
            state.property_count += 1;
        }
        try api.addTrailingStatement(statement);
    }
}

test "NAPI injected static member names do not bind lexical SymbolIds" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scanner = try @import("../lexer/scanner.zig").Scanner.init(alloc, "var obj, x, y, z; function marker() {}");
    var parser = @import("../parser/parser.zig").Parser.init(alloc, &scanner);
    _ = try parser.parse();
    var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(alloc, &parser.ast);
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    var state = StaticMemberInjectedReferenceState{};
    const plugins = [_]transformer_mod.Plugin{.{
        .name = "static-member-reference-context-test",
        .context = @ptrCast(&state),
        .onFunction = injectStaticMemberReferenceFixture,
    }};
    var transformer = try Transformer.init(alloc, &parser.ast, .{ .plugins = &plugins });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    _ = try transformer.transform();

    try std.testing.expectEqual(@as(usize, 14), state.property_count);
    try std.testing.expect(!state.binding.isNone());
    try std.testing.expect(!state.lexical_reference.isNone());
    const binding_symbol_id = transformer.getSymbolIdAt(state.binding) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(binding_symbol_id, transformer.getSymbolIdAt(state.lexical_reference).?);
    for (state.property_nodes[0..state.property_count]) |property| {
        try std.testing.expectEqual(.identifier_reference, transformer.ast.getNode(property).tag);
        try std.testing.expectEqualStrings("foo", transformer.ast.getText(transformer.ast.getNode(property).data.string_ref));
        try std.testing.expect(transformer.getSymbolIdAt(property) == null);
    }

    const edited = (try transformer.finishSemanticEdit()).?;
    try std.testing.expectEqual(@as(u32, 2), edited.symbols.items[binding_symbol_id].reference_count);
    for (edited.references) |reference| {
        for (state.property_nodes[0..state.property_count]) |property| {
            try std.testing.expect(reference.node_index != property);
        }
    }
    try std.testing.expectEqual(@as(u32, binding_symbol_id), edited.symbol_ids[@backingInt(state.lexical_reference)].?);
}

const VarRedeclarationFixtureState = struct {
    bindings: [7]NodeIndex = @splat(.none),
    binding_count: usize = 0,
    insertion_scope: ?u32 = null,
    parameter_binding: NodeIndex = .none,
    parameter_reference: NodeIndex = .none,
    escaped_reference: NodeIndex = .none,
    nested_insertion_scope: ?u32 = null,
};

fn injectVarRedeclarationFixture(
    ctx: ?*anyopaque,
    api: *AstTransformCtx,
    func: FunctionInfo,
) @import("../bundler/ports/plugin.zig").PluginError!void {
    const state: *VarRedeclarationFixtureState = @ptrCast(@alignCast(ctx orelse return error.PluginFailed));
    const code = if (func.name) |name| blk: {
        if (std.mem.eql(u8, name, "marker")) {
            state.insertion_scope = @backingInt(api.insertion_scope);
            break :blk "var existing = 41; var injected = 1; var injected = 2; var marker = 5; var \\u0078 = 1; var x = 2; var y = 31; throw \\u0078;";
        }
        if (std.mem.eql(u8, name, "nestedMarker")) {
            state.nested_insertion_scope = @backingInt(api.insertion_scope);
            break :blk "var value = value + 1; throw value;";
        }
        return;
    } else return;
    const statements = try api.parseAndInjectStatements(code);
    defer api.getAllocator().free(statements);
    for (statements) |statement| {
        const node = api.getNode(statement);
        if (node.tag == .variable_declaration) {
            const extra = node.data.extra;
            const start = api.transformer.ast.extra_data.items[extra + 1];
            const len = api.transformer.ast.extra_data.items[extra + 2];
            var i: u32 = 0;
            while (i < len) : (i += 1) {
                const declarator_raw = api.transformer.ast.extra_data.items[start + i];
                const declarator = api.transformer.ast.nodes.items[declarator_raw];
                const binding = api.transformer.ast.readExtraNode(declarator.data.extra, 0);
                if (std.mem.eql(u8, func.name.?, "marker")) {
                    if (state.binding_count >= state.bindings.len) return error.PluginFailed;
                    state.bindings[state.binding_count] = binding;
                    state.binding_count += 1;
                } else {
                    if (!std.mem.eql(u8, api.getText(api.getNode(binding).data.string_ref), "value"))
                        return error.PluginFailed;
                    state.parameter_binding = binding;
                }
            }
        } else if (node.tag == .throw_statement) {
            const reference = node.data.unary.operand;
            if (std.mem.eql(u8, func.name.?, "marker")) {
                state.escaped_reference = reference;
            } else {
                state.parameter_reference = reference;
            }
        }
        try api.addTrailingStatement(statement);
    }
}

test "NAPI plugin var redeclarations reuse the exact existing SymbolId" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scanner = try @import("../lexer/scanner.zig").Scanner.init(
        alloc,
        "\"use strict\"; var existing = 40; var \\u0079 = 30; function marker() {} function outer(value) { { function nestedMarker() {} } }",
    );
    var parser = @import("../parser/parser.zig").Parser.init(alloc, &scanner);
    _ = try parser.parse();
    var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(alloc, &parser.ast);
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    var state = VarRedeclarationFixtureState{};
    const plugins = [_]transformer_mod.Plugin{.{
        .name = "var-redeclaration-identity-test",
        .context = @ptrCast(&state),
        .onFunction = injectVarRedeclarationFixture,
    }};
    var transformer = try Transformer.init(alloc, &parser.ast, .{ .plugins = &plugins });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;

    _ = try transformer.transform();
    try std.testing.expectEqual(state.bindings.len, state.binding_count);
    const insertion_scope: ScopeId = @fromBackingInt(state.insertion_scope orelse return error.TestUnexpectedResult);
    const var_scope = transformer.nearestVarScope(insertion_scope);
    const source_symbol_id = analyzer.scope_maps.items[var_scope.toIndex()].get("existing") orelse
        return error.TestUnexpectedResult;
    const function_symbol_id = analyzer.scope_maps.items[var_scope.toIndex()].get("marker") orelse
        return error.TestUnexpectedResult;
    const escaped_source_symbol_id = analyzer.scope_maps.items[var_scope.toIndex()].get("y") orelse
        return error.TestUnexpectedResult;
    var parameter_symbol_id: ?usize = null;
    for (analyzer.symbols.items, 0..) |symbol, raw| {
        if (symbol.kind == .parameter and std.mem.eql(u8, parser.ast.getText(symbol.name), "value")) {
            parameter_symbol_id = raw;
            break;
        }
    }
    const existing_binding_id = transformer.getSymbolIdAt(state.bindings[0]) orelse return error.TestUnexpectedResult;
    const first_injected_binding_id = transformer.getSymbolIdAt(state.bindings[1]) orelse return error.TestUnexpectedResult;
    const second_injected_binding_id = transformer.getSymbolIdAt(state.bindings[2]) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, @intCast(source_symbol_id)), existing_binding_id);
    try std.testing.expectEqual(first_injected_binding_id, second_injected_binding_id);
    try std.testing.expectEqual(@as(u32, @intCast(function_symbol_id)), transformer.getSymbolIdAt(state.bindings[3]).?);
    try std.testing.expectEqual(@as(u32, @intCast(escaped_source_symbol_id)), transformer.getSymbolIdAt(state.bindings[6]).?);
    try std.testing.expectEqual(transformer.getSymbolIdAt(state.bindings[4]).?, transformer.getSymbolIdAt(state.bindings[5]).?);
    try std.testing.expectEqual(transformer.getSymbolIdAt(state.bindings[4]).?, transformer.getSymbolIdAt(state.escaped_reference).?);
    try std.testing.expect(parameter_symbol_id != null);
    try std.testing.expect(!state.parameter_binding.isNone());
    try std.testing.expect(transformer.getSymbolIdAt(state.parameter_binding) != null);
    try std.testing.expectEqual(@as(u32, @intCast(parameter_symbol_id.?)), transformer.getSymbolIdAt(state.parameter_binding).?);

    const editor = if (transformer.semantic_editor) |*semantic_editor| semantic_editor else return error.TestUnexpectedResult;
    for (state.bindings, 0..) |binding, index| {
        const symbol_id = transformer.getSymbolIdAt(binding) orelse return error.TestUnexpectedResult;
        const symbol = editor.symbols.items[symbol_id];
        try std.testing.expectEqual(var_scope, symbol.scope_id);
        if (index != 3) try std.testing.expectEqual(.variable_var, symbol.kind);
    }
    const parameter_insertion_scope: ScopeId = @fromBackingInt(state.nested_insertion_scope orelse return error.TestUnexpectedResult);
    const parameter_owner_scope = editor.symbols.items[parameter_symbol_id.?].scope_id;
    try std.testing.expectEqual(parameter_owner_scope, transformer.nearestVarScope(parameter_insertion_scope));
    try std.testing.expectEqual(parameter_owner_scope, editor.symbols.items[transformer.getSymbolIdAt(state.parameter_binding).?].scope_id);
    const edited = (try transformer.finishSemanticEdit()).?;
    for (state.bindings) |binding| {
        const symbol_id = transformer.getSymbolIdAt(binding) orelse return error.TestUnexpectedResult;
        var found_declaration = false;
        for (edited.references) |reference| {
            if (reference.flags.declare and reference.declaration_node_index == binding and
                @backingInt(reference.symbol_id) == symbol_id)
            {
                found_declaration = true;
                break;
            }
        }
        try std.testing.expect(found_declaration);
    }

    var post_transform_analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(alloc, transformer.ast);
    post_transform_analyzer.enable_stmt_info = true;
    try post_transform_analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), post_transform_analyzer.errors.items.len);
    const repeated_symbol_id = post_transform_analyzer.symbol_ids.items[@backingInt(state.bindings[1])] orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(
        post_transform_analyzer.symbol_ids.items[@backingInt(state.bindings[2])],
        @as(?u32, @intCast(repeated_symbol_id)),
    );
    var found_indexed_redeclaration = false;
    for (post_transform_analyzer.references.items) |reference| {
        if (reference.flags.declare and reference.declaration_node_index == state.bindings[2] and
            @backingInt(reference.symbol_id) == repeated_symbol_id)
        {
            try std.testing.expect(reference.stmt_idx != @import("../semantic/symbol.zig").Reference.NO_STMT);
            try std.testing.expect(reference.scope_stmt_idx != @import("../semantic/symbol.zig").Reference.NO_STMT);
            found_indexed_redeclaration = true;
            break;
        }
    }
    try std.testing.expect(found_indexed_redeclaration);
    const escaped_repeat_id = post_transform_analyzer.symbol_ids.items[@backingInt(state.bindings[4])] orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(
        post_transform_analyzer.symbol_ids.items[@backingInt(state.bindings[5])],
        @as(?u32, @intCast(escaped_repeat_id)),
    );
    const post_parameter_id = post_transform_analyzer.symbol_ids.items[@backingInt(state.parameter_binding)] orelse
        return error.TestUnexpectedResult;
    const post_parameter_ref_id = post_transform_analyzer.symbol_ids.items[@backingInt(state.parameter_reference)] orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(post_parameter_id, post_parameter_ref_id);
}

test "plugin trailing statement batches remain empty when append allocation fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scanner = try Scanner.init(alloc, "function marker() {}");
    var parser = @import("../parser/parser.zig").Parser.init(alloc, &scanner);
    _ = try parser.parse();
    const program_idx: NodeIndex = @fromBackingInt(@intCast(parser.ast.nodes.items.len - 1));
    const program = parser.ast.getNode(program_idx);
    const statement_raw = parser.ast.extra_data.items[program.data.list.start];
    const statement: NodeIndex = @fromBackingInt(@intCast(statement_raw));

    var transformer = try Transformer.init(alloc, &parser.ast, .{});
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = 1,
        .resize_fail_index = 0,
    });
    const failing_alloc = failing.allocator();
    const existing = try failing_alloc.alloc(NodeIndex, 1);
    existing[0] = statement;
    transformer.trailing_nodes = .{
        .items = existing,
        .capacity = existing.len,
        .pointer_stability = .{},
    };
    transformer.allocator = failing_alloc;
    defer transformer.trailing_nodes.deinit(failing_alloc);
    var api = AstTransformCtx{
        .transformer = &transformer,
        .trailing_statements_allowed = true,
    };

    try std.testing.expectError(error.OutOfMemory, api.addTrailingStatements(&.{ statement, statement }));
    try std.testing.expectEqual(@as(usize, 1), transformer.trailing_nodes.items.len);
    try std.testing.expectEqual(statement, transformer.trailing_nodes.items[0]);
}

test "plugin trailing parser initialization OOM releases scanner state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scanner = try Scanner.init(alloc, "function marker() {}");
    var parser = @import("../parser/parser.zig").Parser.init(alloc, &scanner);
    _ = try parser.parse();

    var transformer = try Transformer.init(alloc, &parser.ast, .{});
    var api = AstTransformCtx{
        .transformer = &transformer,
        .trailing_statements_allowed = true,
    };

    for (0..2) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        transformer.allocator = failing.allocator();
        try std.testing.expectError(
            error.OutOfMemory,
            api.parseAndInjectStatements("console.log('scanner allocation failure probe');"),
        );
        try std.testing.expect(!transformer.plugin_injection_failed);
        try std.testing.expectEqual(@as(usize, 0), transformer.trailing_nodes.items.len);
    }
}
