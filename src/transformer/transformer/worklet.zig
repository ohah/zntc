//! Reanimated Worklet 변환 — "worklet" 디렉티브 감지 + 프로퍼티 할당 주입
//!
//! "worklet" 디렉티브가 있는 함수를 감지하고, scope hoisting 호환 형태로 변환한다:
//!   1. "worklet" 디렉티브 제거
//!   2. Closure 변수 추출 (함수 내 외부 참조)
//!   3. __initData.code 생성 (self-contained 코드 직렬화)
//!   4. __workletHash, __closure, __initData 프로퍼티 할당 emit
//!
//! Babel의 factory 패턴과 달리 함수 선언을 유지하고 프로퍼티만 추가하므로
//! strict_execution_order(scope hoisting)와 자연스럽게 호환된다.

const std = @import("std");
const ast_mod = @import("../../parser/ast.zig");
const ast_walk = @import("../../parser/ast_walk.zig");
const Node = ast_mod.Node;
const Tag = Node.Tag;
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const Ast = ast_mod.Ast;
const token_mod = @import("../../lexer/token.zig");
const Span = token_mod.Span;
const es_helpers = @import("../es_helpers.zig");
const transformer_mod = @import("../transformer.zig");
const semantic_mod = @import("../../semantic/analyzer.zig");
const CodegenOptions = @import("../../codegen/options.zig").CodegenOptions;
const Transformer = transformer_mod.Transformer;
const Error = Transformer.Error;
const string_list = @import("../../util/string_list.zig");

/// Closure 변수 정보. name + 원본 identifier_reference NodeIndex (scope hoisting rename용).
pub const ClosureVar = struct {
    name: []const u8,
    /// 원본 identifier_reference 노드 인덱스.
    /// buildClosureObject에서 symbol_id를 복사하여 scope hoisting rename을 지원.
    ref_idx: NodeIndex,
    /// `new X()` 형태에서 수집된 worklet class의 factory 참조.
    /// true면 `<name>` 대신 `<base_class>.<name>` 형태로 closure 값 생성.
    /// name은 이미 `<BaseClass>__classFactory`로 설정되어 있어야 함.
    class_factory_base: ?[]const u8 = null,
    /// The closure object's property key when it differs from the source name.
    /// This keeps a source variable from colliding with a reserved class-factory key.
    closure_key: ?[]const u8 = null,
    /// Class-factory metadata can share a spelling with a user local. Keep its
    /// closure entry, but don't inject a duplicate lexical binding into initData.
    skip_binding: bool = false,
};

// ================================================================
// Phase 1: "worklet" 디렉티브 감지 + 제거
// ================================================================

/// statement 가 directive prologue 형태면 따옴표 제거된 내부 문자열을 반환.
/// `.directive` (신 경로, parser post-parse 변환) 와 `.expression_statement` + `.string_literal`
/// (레거시 경로, 변환 단계에서 재구성되는 경우 대비) 둘 다 지원.
/// 괄호 / 다른 모양은 null 반환.
pub fn directiveText(ast: anytype, stmt_idx: NodeIndex) ?[]const u8 {
    if (stmt_idx.isNone()) return null;
    const stmt = ast.getNode(stmt_idx);
    const literal_span = switch (stmt.tag) {
        .directive => stmt.span,
        .expression_statement => blk: {
            const inner_idx = stmt.data.unary.operand;
            if (inner_idx.isNone()) return null;
            const inner = ast.getNode(inner_idx);
            if (inner.tag != .string_literal) return null;
            break :blk inner.span;
        },
        else => return null,
    };
    const text = ast.getText(literal_span);
    if (text.len < 2) return null;
    return text[1 .. text.len - 1];
}

/// 함수 body에서 지정된 디렉티브를 찾는다. ES5 변환(rest params 등)이 body 앞에 문장을
/// 삽입할 수 있으므로 첫 문장뿐 아니라 앞쪽 최대 5문장 내에서 탐색한다 — non-directive
/// 문장은 건너뛰고 계속 탐색.
/// 발견 시 해당 문장의 리스트 내 오프셋을 반환, 없으면 null.
pub fn findDirectiveOffset(self: *Transformer, body_idx: NodeIndex, directive: []const u8) ?u32 {
    if (body_idx.isNone()) return null;
    const body = self.ast.getNode(body_idx);
    if (body.tag != .block_statement and body.tag != .function_body) return null;

    const list = body.data.list;
    const search_len = @min(list.len, 5);
    var si: u32 = 0;
    while (si < search_len) : (si += 1) {
        const stmt_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[list.start + si]));
        const text = directiveText(self.ast, stmt_idx) orelse continue;
        if (std.mem.eql(u8, text, directive)) return si;
    }
    return null;
}

pub fn isWorkletDirectiveGeneric(self: *Transformer, body_idx: NodeIndex, directive: []const u8) bool {
    return findDirectiveOffset(self, body_idx, directive) != null;
}

/// 함수 body에서 worklet 디렉티브 문장을 제거한 새 body를 반환한다.
/// findDirectiveOffset()으로 위치를 찾아 해당 문장만 제거.
pub fn stripWorkletDirective(self: *Transformer, body_idx: NodeIndex) Error!NodeIndex {
    const body = self.ast.getNode(body_idx);
    const list = body.data.list;

    const dir_offset = findDirectiveOffset(self, body_idx, "worklet") orelse return body_idx;

    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);

    var i: u32 = 0;
    while (i < list.len) : (i += 1) {
        if (i == dir_offset) continue; // 디렉티브 문장 건너뜀
        const raw_idx = self.ast.extra_data.items[list.start + i];
        try self.scratch.append(self.allocator, @fromBackingInt(@intCast(raw_idx)));
    }

    const new_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    return self.ast.addNode(.{
        .tag = body.tag,
        .span = body.span,
        .data = .{ .list = new_list },
    });
}

// ================================================================
// Phase 2: Closure 변수 추출
// ================================================================

/// JS 글로벌 식별자 — closure 변수에서 제외. comptime HashMap으로 O(1) 조회.
const JS_GLOBALS = std.StaticStringMap(void).initComptime(.{
    .{ "undefined", {} },         .{ "NaN", {} },                   .{ "Infinity", {} },             .{ "console", {} },
    .{ "Math", {} },              .{ "JSON", {} },                  .{ "Object", {} },               .{ "Function", {} },
    .{ "Array", {} },             .{ "String", {} },                .{ "Number", {} },               .{ "BigInt", {} },
    .{ "Boolean", {} },           .{ "Symbol", {} },                .{ "Promise", {} },              .{ "Error", {} },
    .{ "AggregateError", {} },    .{ "EvalError", {} },             .{ "RangeError", {} },           .{ "ReferenceError", {} },
    .{ "SyntaxError", {} },       .{ "TypeError", {} },             .{ "URIError", {} },             .{ "InternalError", {} },
    .{ "Map", {} },               .{ "Set", {} },                   .{ "WeakMap", {} },              .{ "WeakSet", {} },
    .{ "Date", {} },              .{ "RegExp", {} },                .{ "parseInt", {} },             .{ "parseFloat", {} },
    .{ "isNaN", {} },             .{ "isFinite", {} },              .{ "decodeURI", {} },            .{ "decodeURIComponent", {} },
    .{ "encodeURI", {} },         .{ "encodeURIComponent", {} },    .{ "escape", {} },               .{ "unescape", {} },
    .{ "globalThis", {} },        .{ "global", {} },                .{ "self", {} },                 .{ "window", {} },
    .{ "null", {} },              .{ "true", {} },                  .{ "false", {} },                .{ "process", {} },
    .{ "__filename", {} },        .{ "require", {} },               .{ "module", {} },               .{ "exports", {} },
    .{ "__dirname", {} },         .{ "setTimeout", {} },            .{ "setInterval", {} },          .{ "clearTimeout", {} },
    .{ "clearInterval", {} },     .{ "requestAnimationFrame", {} }, .{ "cancelAnimationFrame", {} }, .{ "setImmediate", {} },
    .{ "clearImmediate", {} },    .{ "queueMicrotask", {} },        .{ "structuredClone", {} },      .{ "fetch", {} },
    .{ "AbortController", {} },   .{ "performance", {} },           .{ "HermesInternal", {} },       .{ "_WORKLET", {} },
    .{ "_IS_FABRIC", {} },        .{ "URL", {} },                   .{ "URLSearchParams", {} },      .{ "TextEncoder", {} },
    .{ "TextDecoder", {} },       .{ "Proxy", {} },                 .{ "Reflect", {} },              .{ "ArrayBuffer", {} },
    .{ "SharedArrayBuffer", {} }, .{ "DataView", {} },              .{ "Uint8Array", {} },           .{ "Uint8ClampedArray", {} },
    .{ "Int8Array", {} },         .{ "Uint16Array", {} },           .{ "Int16Array", {} },           .{ "Uint32Array", {} },
    .{ "Int32Array", {} },        .{ "Float32Array", {} },          .{ "Float64Array", {} },         .{ "BigInt64Array", {} },
    .{ "BigUint64Array", {} },    .{ "Atomics", {} },               .{ "WeakRef", {} },              .{ "FinalizationRegistry", {} },
    .{ "Iterator", {} },          .{ "AsyncIterator", {} },         .{ "GeneratorFunction", {} },    .{ "AsyncGeneratorFunction", {} },
    .{ "Generator", {} },         .{ "AsyncGenerator", {} },        .{ "AsyncFunction", {} },        .{ "Intl", {} },
    .{ "eval", {} },              .{ "arguments", {} },             .{ "this", {} },
});

/// Babel react-native-worklets/plugin이 글로벌로 취급하는 에러 바인딩.
/// import binding이어도 worklet closure에 넣지 않아야 UI runtime에서 동일한 글로벌을 참조한다.
const WORKLET_GLOBAL_BINDINGS = std.StaticStringMap(void).initComptime(.{
    .{ "ReanimatedError", {} },
    .{ "WorkletsError", {} },
});

/// 함수 body와 파라미터로부터 closure 변수(외부 참조)를 추출한다.
///
/// 알고리즘:
///   1. 함수 이름 + 파라미터 이름 → locals 집합에 추가
///   2. body 내 지역 선언(var/let/const/function) 이름 → locals 집합에 추가
///   3. body 내 identifier_reference 이름 → refs 집합에 추가
///   4. refs - locals - (JS_GLOBALS ∪ WORKLET_GLOBAL_BINDINGS) - worklet_globals 옵션 = closure 변수
pub fn collectClosureVars(
    self: *Transformer,
    body_idx: NodeIndex,
    params: ast_mod.NodeList,
    func_name: ?[]const u8,
) Error![]const ClosureVar {
    return collectClosureVarsAtOwner(self, body_idx, params, func_name, .none);
}

pub fn collectClosureVarsAtOwner(
    self: *Transformer,
    body_idx: NodeIndex,
    params: ast_mod.NodeList,
    func_name: ?[]const u8,
    function_owner: NodeIndex,
) Error![]const ClosureVar {
    var locals: std.StringHashMapUnmanaged(void) = .empty;
    defer locals.deinit(self.allocator);
    var refs: std.StringHashMapUnmanaged(NodeIndex) = .empty;
    defer refs.deinit(self.allocator);
    var new_classes: std.StringHashMapUnmanaged(NodeIndex) = .empty;
    defer new_classes.deinit(self.allocator);

    // 0. 함수 이름 → locals (자기 참조 제외: JS 스펙상 함수 이름은 body 내에서 접근 가능)
    if (func_name) |name| {
        if (name.len > 0) locals.put(self.allocator, name, {}) catch return error.OutOfMemory;
    }

    // 1. 파라미터 이름 수집 (parser가 formal_parameters로 정규화 보장)
    var pi: u32 = 0;
    while (pi < params.len) : (pi += 1) {
        const param_raw = self.ast.extra_data.items[params.start + pi];
        const param_idx: NodeIndex = @fromBackingInt(@intCast(param_raw));
        if (!param_idx.isNone()) {
            try collectBindingNames(self, param_idx, &locals);
        }
    }

    // 2-3. body 순회: 지역 선언 → locals, 식별자 참조 → refs (NodeIndex 포함)
    //      동시에 `new X()` 형태의 callee identifier를 new_classes에 수집
    //      (disable_worklet_classes 옵션이면 수집 안 함).
    if (self.options.disable_worklet_classes) {
        try walkBodyForClosureAnalysis(self, body_idx, &locals, &refs, function_owner);
    } else {
        try walkBodyForClosureAnalysisWithNew(self, body_idx, &locals, &refs, &new_classes, function_owner);
    }

    // 4. refs - locals - globals = closure vars
    // name을 복제: string_table 슬라이스는 이후 addString 호출로 무효화될 수 있음
    var result: std.ArrayList(ClosureVar) = .empty;
    var iter = refs.iterator();
    while (iter.next()) |entry| {
        const name = entry.key_ptr.*;
        if (locals.contains(name)) continue;
        if (isClosureExcludedGlobal(name)) continue;
        // 사용자 설정 globals (옵션)도 closure에서 제외
        if (string_list.contains(self.options.worklet_globals, name)) continue;
        const duped = self.allocator.dupe(u8, name) catch return error.OutOfMemory;
        try result.append(self.allocator, .{ .name = duped, .ref_idx = entry.value_ptr.* });
    }

    // 4b. `new X()` — 로컬/전역/사용자 globals 제외, 각 class의 factory entry 추가.
    const NewClassEntry = struct { name: []const u8, callee: NodeIndex };
    var ordered_new_classes: std.ArrayList(NewClassEntry) = .empty;
    defer ordered_new_classes.deinit(self.allocator);
    var nc_iter = new_classes.iterator();
    while (nc_iter.next()) |entry| {
        try ordered_new_classes.append(self.allocator, .{ .name = entry.key_ptr.*, .callee = entry.value_ptr.* });
    }
    std.mem.sort(NewClassEntry, ordered_new_classes.items, {}, struct {
        fn lessThan(_: void, a: NewClassEntry, b: NewClassEntry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);
    for (ordered_new_classes.items) |entry| {
        const base_name = entry.name;
        if (locals.contains(base_name)) continue;
        if (isClosureExcludedGlobal(base_name)) continue;
        if (string_list.contains(self.options.worklet_globals, base_name)) continue;
        const base_duped = self.allocator.dupe(u8, base_name) catch return error.OutOfMemory;
        // factory key: "<BaseClass>__classFactory"
        const factory_name = std.fmt.allocPrint(self.allocator, "{s}__classFactory", .{base_name}) catch return error.OutOfMemory;
        var factory_name_collision = locals.contains(factory_name);
        for (result.items) |*closure_var| {
            if (closure_var.class_factory_base != null or !std.mem.eql(u8, closure_var.name, factory_name)) continue;
            closure_var.closure_key = try uniqueWorkletClosureKey(self, result.items, &new_classes);
            factory_name_collision = true;
        }
        try result.append(self.allocator, .{
            .name = factory_name,
            .ref_idx = entry.callee,
            .class_factory_base = base_duped,
            .skip_binding = factory_name_collision,
        });
    }

    // 정렬 (결정론적 출력)
    std.mem.sort(ClosureVar, result.items, {}, struct {
        fn lessThan(_: void, a: ClosureVar, b: ClosureVar) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);

    return result.toOwnedSlice(self.allocator);
}

/// Pick a closure object key that cannot overwrite a captured source value or
/// one of the special `<Class>__classFactory` entries.
fn uniqueWorkletClosureKey(
    self: *Transformer,
    closure_vars: []const ClosureVar,
    new_classes: *const std.StringHashMapUnmanaged(NodeIndex),
) Error![]const u8 {
    var suffix: usize = 0;
    while (true) : (suffix += 1) {
        const candidate = try std.fmt.allocPrint(self.allocator, "__zntcWorkletClosure{d}", .{suffix});
        var used = false;
        for (closure_vars) |closure_var| {
            if (std.mem.eql(u8, closure_var.name, candidate) or
                (closure_var.closure_key != null and std.mem.eql(u8, closure_var.closure_key.?, candidate)))
            {
                used = true;
                break;
            }
        }
        if (!used) {
            var iter = new_classes.keyIterator();
            while (iter.next()) |base_name| {
                const factory_name = try std.fmt.allocPrint(self.allocator, "{s}__classFactory", .{base_name.*});
                const collides = std.mem.eql(u8, factory_name, candidate);
                self.allocator.free(factory_name);
                if (collides) {
                    used = true;
                    break;
                }
            }
        }
        if (!used) return candidate;
        self.allocator.free(candidate);
    }
}

/// 바인딩 패턴에서 이름을 추출한다.
/// arrow params without type annotations 는 expression 으로 파싱된 뒤
/// coverExpressionToAssignmentTarget 로 변환되므로 cover-grammar 결과 (identifier_reference,
/// assignment_target_identifier, assignment_expression) 도 binding 으로 본다.
fn collectBindingNames(self: *Transformer, idx: NodeIndex, locals: *std.StringHashMapUnmanaged(void)) Error!void {
    var it = try ast_walk.bindingIdentifiers(self.allocator, self.ast, idx, .{ .cover_grammar_assignment = true });
    defer it.deinit();
    while (try it.next()) |leaf_idx| {
        const name = self.ast.getText(self.ast.getNode(leaf_idx).data.string_ref);
        if (name.len > 0) locals.put(self.allocator, name, {}) catch return error.OutOfMemory;
    }
}

/// Each nested function owns heap-backed locals/references and a node stack.
/// Finishing a frame merges its free references into its parent, preserving
/// the former recursive traversal order without consuming the native stack.
const ClosureScopeFrame = struct {
    nodes: std.ArrayList(NodeIndex) = .empty,
    owned_locals: std.StringHashMapUnmanaged(void) = .empty,
    owned_refs: std.StringHashMapUnmanaged(NodeIndex) = .empty,
    external_locals: ?*std.StringHashMapUnmanaged(void) = null,
    external_refs: ?*std.StringHashMapUnmanaged(NodeIndex) = null,

    fn bindings(frame: *@This()) *std.StringHashMapUnmanaged(void) {
        return frame.external_locals orelse &frame.owned_locals;
    }
    fn references(frame: *@This()) *std.StringHashMapUnmanaged(NodeIndex) {
        return frame.external_refs orelse &frame.owned_refs;
    }
    fn deinit(frame: *@This(), allocator: std.mem.Allocator) void {
        frame.nodes.deinit(allocator);
        frame.owned_locals.deinit(allocator);
        frame.owned_refs.deinit(allocator);
    }
};

fn pushClosureScope(
    self: *Transformer,
    frames: *std.ArrayList(ClosureScopeFrame),
    body: NodeIndex,
    name: NodeIndex,
    params: []const u32,
) Error!void {
    var frame: ClosureScopeFrame = .{};
    errdefer frame.deinit(self.allocator);
    try collectAllIdentifiers(self, name, &frame.owned_locals);
    for (params) |raw| try collectAllIdentifiers(self, @fromBackingInt(raw), &frame.owned_locals);
    try frame.nodes.append(self.allocator, body);
    try frames.append(self.allocator, frame);
}

/// 노드 트리에서 모든 identifier (identifier_reference, binding_identifier 등)를 수집.
/// params에서 binding names를 추출하는 용도. generic pre-order 순회 — 명시 stack 사용으로
/// 깊이 한도 없음 (#2484: 이전 depth>32 silent return 이 깊은 패턴에서 leaf 누락).
fn collectAllIdentifiers(self: *Transformer, idx: NodeIndex, locals: *std.StringHashMapUnmanaged(void)) Error!void {
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    if (!idx.isNone() and @backingInt(idx) < self.ast.nodes.items.len) {
        try stack.append(self.allocator, idx);
    }
    while (stack.pop()) |cur| {
        if (cur.isNone()) continue;
        if (@backingInt(cur) >= self.ast.nodes.items.len) continue;
        const node = self.ast.getNode(cur);
        switch (node.tag) {
            .identifier_reference, .binding_identifier, .assignment_target_identifier => {
                const name = self.ast.getText(node.data.string_ref);
                if (name.len > 0) locals.put(self.allocator, name, {}) catch return error.OutOfMemory;
                continue;
            },
            else => {},
        }
        var it = ast_walk.children(self.ast, node);
        while (it.next()) |child| {
            if (child.isNone()) continue;
            try stack.append(self.allocator, child);
        }
    }
}

/// body를 재귀 순회하여 지역 선언(locals)과 식별자 참조(refs)를 수집한다.
///
/// Generic AST walker: nodeLayout() 메타데이터를 사용하여 모든 노드 타입을 자동 순회.
/// 특수 처리가 필요한 노드(함수, 변수, catch, method, object_property)만 명시적으로 처리하고,
/// 나머지는 layout 기반으로 자식 노드를 재귀 순회한다.
/// walkBodyForClosureAnalysis + `new X()` callee identifier 수집 (Phase 5 worklet class factory용).
/// 내부적으로 pre-pass로 new_expression을 찾고 전체 walk는 기존 함수에 위임.
fn walkBodyForClosureAnalysisWithNew(
    self: *Transformer,
    idx: NodeIndex,
    locals: *std.StringHashMapUnmanaged(void),
    refs: *std.StringHashMapUnmanaged(NodeIndex),
    new_classes: *std.StringHashMapUnmanaged(NodeIndex),
    function_owner: NodeIndex,
) Error!void {
    try collectNewExpressionCallees(self, idx, new_classes, function_owner);
    try walkBodyForClosureAnalysis(self, idx, locals, refs, function_owner);
}

/// AST를 순회하며 `new <Identifier>(...)` 형태의 callee identifier를 수집.
/// 명시 stack pre-order — 깊이 한도 없음 (#2484: 이전 depth>128 silent return).
fn collectNewExpressionCallees(
    self: *Transformer,
    idx: NodeIndex,
    new_classes: *std.StringHashMapUnmanaged(NodeIndex),
    function_owner: NodeIndex,
) Error!void {
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    if (!idx.isNone() and @backingInt(idx) < self.ast.nodes.items.len) {
        try stack.append(self.allocator, idx);
    }
    while (stack.pop()) |cur| {
        if (cur.isNone()) continue;
        if (@backingInt(cur) >= self.ast.nodes.items.len) continue;
        const node = self.ast.getNode(cur);
        if (node.tag == .new_expression) {
            const e = node.data.extra;
            if (e < self.ast.extra_data.items.len) {
                const callee_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
                if (!callee_idx.isNone()) {
                    const callee = self.ast.getNode(callee_idx);
                    if (callee.tag == .identifier_reference) {
                        if (@import("../worklet_class_clone.zig").ownsClosureClassReference(self, function_owner, callee_idx)) continue;
                        const name = self.ast.getText(callee.data.string_ref);
                        if (name.len > 0) {
                            new_classes.put(self.allocator, name, callee_idx) catch return error.OutOfMemory;
                        }
                    }
                }
            }
        }
        var it = ast_walk.children(self.ast, node);
        while (it.next()) |child| {
            if (child.isNone()) continue;
            try stack.append(self.allocator, child);
        }
    }
}

/// 같은 스코프 내 generic descent 는 명시 stack 으로 처리해 표현 깊이 한도를 없앤다 (#2484).
/// Nested function/arrow/method scopes also use explicit frames: input nesting
/// does not increase the native call-stack depth or discard deep captures.
fn walkBodyForClosureAnalysis(
    self: *Transformer,
    idx: NodeIndex,
    root_locals: *std.StringHashMapUnmanaged(void),
    root_refs: *std.StringHashMapUnmanaged(NodeIndex),
    function_owner: NodeIndex,
) Error!void {
    var frames: std.ArrayList(ClosureScopeFrame) = .empty;
    defer {
        for (frames.items) |*frame| frame.deinit(self.allocator);
        frames.deinit(self.allocator);
    }
    try frames.append(self.allocator, .{ .external_locals = root_locals, .external_refs = root_refs });
    if (!idx.isNone() and @backingInt(idx) < self.ast.nodes.items.len)
        try frames.items[0].nodes.append(self.allocator, idx);

    while (frames.items.len != 0) {
        const frame = &frames.items[frames.items.len - 1];
        const cur = frame.nodes.pop() orelse {
            if (frames.items.len > 1) {
                const parent = &frames.items[frames.items.len - 2];
                var entries = frame.references().iterator();
                while (entries.next()) |entry| {
                    if (!frame.bindings().contains(entry.key_ptr.*) and !parent.bindings().contains(entry.key_ptr.*))
                        try parent.references().put(self.allocator, entry.key_ptr.*, entry.value_ptr.*);
                }
            }
            var finished = frames.pop().?;
            finished.deinit(self.allocator);
            continue;
        };
        if (cur.isNone() or @backingInt(cur) >= self.ast.nodes.items.len) continue;
        const locals = frame.bindings();
        const refs = frame.references();
        const stack = &frame.nodes;
        const node = self.ast.getNode(cur);
        const tag = node.tag;

        switch (tag) {
            // 식별자 참조 수집
            .identifier_reference => {
                if (@import("../worklet_class_clone.zig").ownsClosureClassReference(self, function_owner, cur)) continue;
                const name = self.ast.getText(node.data.string_ref);
                if (name.len > 0) {
                    refs.put(self.allocator, name, cur) catch return error.OutOfMemory;
                }
                continue;
            },

            // 중첩 함수/arrow/method: 별도 스코프로 body를 순회하여 외부 참조를 수집.
            // __initData.code에 body가 포함되므로, 그 안의 free variable을
            // worklet closure에 전파해야 함 (Babel scope chain과 동일).
            .function_declaration, .function_expression, .function => {
                const e = node.data.extra;
                if (tag == .function_declaration) {
                    try collectBindingNames(self, @fromBackingInt(@intCast(self.ast.extra_data.items[e])), locals);
                }
                if (!self.ast.hasExtra(e, 3)) continue;
                const body_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + 2]));
                if (body_idx.isNone()) continue;
                const plist = self.ast.functionParamsList(node);
                const p_start = plist.start;
                const p_len = plist.len;
                const params = if (p_start <= self.ast.extra_data.items.len)
                    self.ast.extra_data.items[p_start .. p_start + @min(p_len, self.ast.extra_data.items.len - p_start)]
                else
                    &.{};
                try pushClosureScope(self, &frames, body_idx, @fromBackingInt(self.ast.extra_data.items[e]), params);
                continue;
            },
            .arrow_function_expression => {
                const e = node.data.extra;
                if (!self.ast.hasExtra(e, 2)) continue;
                const body_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + 1]));
                if (body_idx.isNone()) continue;
                try pushClosureScope(self, &frames, body_idx, .none, &.{self.ast.extra_data.items[e]});
                continue;
            },
            .method_definition => {
                const e = node.data.extra;
                if (!self.ast.hasExtra(e, 3)) continue;
                const body_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + 2]));
                if (body_idx.isNone()) continue;
                const plist = self.ast.functionParamsList(node);
                const p_start = plist.start;
                const p_len = plist.len;
                if (p_start + p_len <= self.ast.extra_data.items.len) {
                    try pushClosureScope(self, &frames, body_idx, .none, self.ast.extra_data.items[p_start .. p_start + p_len]);
                }
                continue;
            },

            // Class field keys are property names, not variable references.
            // Only computed keys execute an expression; initializers and
            // decorators remain part of the surrounding class evaluation.
            .property_definition, .accessor_property => {
                const e = node.data.extra;
                if (!self.ast.hasExtra(e, 5)) continue;
                const key_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + ast_mod.PropertyExtra.key]));
                if (!key_idx.isNone() and self.ast.getNode(key_idx).tag == .computed_property_key)
                    try stack.append(self.allocator, key_idx);
                const init_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + ast_mod.PropertyExtra.init]));
                if (!init_idx.isNone()) try stack.append(self.allocator, init_idx);
                const deco_start = self.ast.extra_data.items[e + ast_mod.PropertyExtra.deco_start];
                const deco_len = self.ast.extra_data.items[e + ast_mod.PropertyExtra.deco_len];
                if (deco_start <= self.ast.extra_data.items.len and deco_len <= self.ast.extra_data.items.len - deco_start) {
                    for (self.ast.extra_data.items[deco_start .. deco_start + deco_len]) |decorator_raw|
                        try stack.append(self.allocator, @fromBackingInt(@intCast(decorator_raw)));
                }
                continue;
            },

            // 변수 선언: binding name → locals, init 만 stack 에 push (name 은 binding, type_ann 은 TS).
            .variable_declarator => {
                const e = node.data.extra;
                if (!self.ast.hasExtra(e, 3)) continue;
                try collectBindingNames(self, @fromBackingInt(@intCast(self.ast.extra_data.items[e])), locals);
                try stack.append(self.allocator, @fromBackingInt(@intCast(self.ast.extra_data.items[e + 2])));
                continue;
            },

            // catch: param → locals, body 만 stack 에 push.
            .catch_clause => {
                try collectBindingNames(self, node.data.binary.left, locals);
                try stack.append(self.allocator, node.data.binary.right);
                continue;
            },

            // object_property: shorthand `{x}` 는 key 가 참조, long-form `{key: value}` 는 value
            // (computed key 면 key 도 함께) stack 에 push.
            .object_property => {
                if (node.data.binary.right.isNone()) {
                    try stack.append(self.allocator, node.data.binary.left);
                } else {
                    const key_idx = node.data.binary.left;
                    if (!key_idx.isNone()) {
                        const key_node = self.ast.getNode(key_idx);
                        if (key_node.tag == .computed_property_key) {
                            try stack.append(self.allocator, key_idx);
                        }
                    }
                    try stack.append(self.allocator, node.data.binary.right);
                }
                continue;
            },

            // TS/Flow type expression: 값(left)만 순회, 타입(right) 무시.
            // parser 가 binary(left=expr, right=type) 로 저장하지만 layout 이 extra 라
            // generic walker 가 자식을 못 찾아 명시 처리 필요.
            .ts_as_expression,
            .ts_satisfies_expression,
            .ts_type_assertion,
            .ts_instantiation_expression,
            .flow_as_expression,
            .flow_type_cast_expression,
            => {
                try stack.append(self.allocator, node.data.binary.left);
                continue;
            },

            // static member: object 만 stack 에 push (property 는 외부 참조 아님).
            .static_member_expression, .private_field_expression => {
                const me = node.data.extra;
                if (self.ast.hasExtra(me, 2)) {
                    try stack.append(self.allocator, @fromBackingInt(@intCast(self.ast.extra_data.items[me])));
                }
                continue;
            },

            else => {},
        }

        // generic descent — 공통 ChildIterator
        var it = ast_walk.children(self.ast, node);
        while (it.next()) |child| {
            if (child.isNone()) continue;
            try stack.append(self.allocator, child);
        }
    }
}

/// JS 글로벌 식별자인지 확인 (O(1) comptime HashMap 조회).
fn isGlobal(name: []const u8) bool {
    return JS_GLOBALS.has(name);
}

/// worklet closure에서 제외해야 하는 글로벌 식별자인지 확인.
fn isClosureExcludedGlobal(name: []const u8) bool {
    return isGlobal(name) or WORKLET_GLOBAL_BINDINGS.has(name);
}

// ================================================================
// Phase 4: 프로퍼티 할당 AST 빌드
// ================================================================

/// funcName.__propName = value 형태의 assignment expression statement를 생성한다.
fn buildPropAssignment(self: *Transformer, func_name_span: Span, prop_name: []const u8, value: NodeIndex, func_name_node_idx: NodeIndex) Error!NodeIndex {
    const zero_span = Span{ .start = 0, .end = 0 };

    // funcName (원본 binding_identifier의 symbol_id를 물려받아 scope hoisting rename 지원)
    const name_idx: NodeIndex = if (func_name_node_idx.isNone()) .none else blk: {
        const func_node = self.ast.getNode(func_name_node_idx);
        break :blk @fromBackingInt(@intCast(self.ast.extra_data.items[func_node.data.extra]));
    };
    const obj_ref = try self.makeIdentifierRefWithSymbol(func_name_span, name_idx);
    if (self.semantic_edit_enabled and !name_idx.isNone()) {
        if (self.getSymbolIdAt(name_idx)) |raw_id| {
            // This generated read is emitted beside the function declaration.
            // Keep its exact binding identity and record it for semantic edits.
            try self.removeSemanticReference(obj_ref);
            try self.addSyntheticRefInScope(obj_ref, @fromBackingInt(@intCast(raw_id)), self.current_scope, .{ .read = true });
        }
    }

    // .__propName
    const prop_ref = try es_helpers.makePropertyName(self, prop_name);

    // funcName.__propName (static_member_expression: extra = [object, property, flags])
    const member = try self.addExtraNode(.static_member_expression, zero_span, &.{
        @backingInt(obj_ref),
        @backingInt(prop_ref),
        0, // flags
    });

    // funcName.__propName = value
    const assign = try self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = zero_span,
        .data = .{ .binary = .{ .left = member, .right = value, .flags = @backingInt(token_mod.Kind.eq) } },
    });

    // expression statement wrapper
    return self.ast.addNode(.{
        .tag = .expression_statement,
        .span = zero_span,
        .data = .{ .unary = .{ .operand = assign, .flags = 0 } },
    });
}

/// worklet 함수 뒤에 붙는 프로퍼티 할당문들.
pub const PropertyAssignments = struct {
    nodes: [5]NodeIndex,
    len: usize,

    pub fn slice(self: *const PropertyAssignments) []const NodeIndex {
        return self.nodes[0..self.len];
    }
};

/// worklet 함수에 대한 __workletHash, __closure, __initData 프로퍼티 할당문들을 생성한다.
/// 개발 빌드에서는 오류 위치와 버전 확인에 쓰는 __stackDetails, __pluginVersion 이 더 붙는다.
/// 릴리스 번들에 넣으면 worklet 을 만들 때마다 Error 를 만들고, 개발자 PC 의 경로가 남는다.
pub fn buildWorkletPropertyAssignments(
    self: *Transformer,
    func_name: []const u8,
    closure_vars: []const ClosureVar,
    init_code: []const u8,
    hash: u32,
    source_location: []const u8,
    metadata_scope: @import("../../semantic/scope.zig").ScopeId,
    /// 원본 함수 노드 인덱스. 이 노드의 name span을 사용하면
    /// codegen의 scope hoisting rename이 자동 적용된다.
    func_node_idx: NodeIndex,
) Error!PropertyAssignments {
    // Every emitted metadata expression belongs to this explicitly supplied
    // output scope, including closure values and the function-binding reads.
    // The visitor may still be inside the function whose declaration owns
    // the metadata, so its current scope is not the expression's use scope.
    const saved_scope = self.current_scope;
    self.current_scope = metadata_scope;
    defer self.current_scope = saved_scope;

    // 원본 함수의 binding_identifier span 사용 (scope hoisting rename 호환)
    const func_name_span = blk: {
        if (!func_node_idx.isNone()) {
            const func_node = self.ast.getNode(func_node_idx);
            const name_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[func_node.data.extra]));
            if (!name_idx.isNone()) {
                const name_node = self.ast.getNode(name_idx);
                if (name_node.tag == .binding_identifier) {
                    break :blk name_node.data.string_ref;
                }
            }
        }
        // fallback: 새 span 생성
        break :blk try self.ast.addString(func_name);
    };
    const zero_span = Span{ .start = 0, .end = 0 };

    // 1. funcName.__workletHash = <hash>;
    var hash_buf: [16]u8 = undefined;
    const hash_str = std.fmt.bufPrint(&hash_buf, "{d}", .{hash}) catch return error.OutOfMemory;
    const hash_span = try self.ast.addString(hash_str);
    const hash_node = try self.ast.addNode(.{
        .tag = .numeric_literal,
        .span = hash_span,
        .data = .{ .string_ref = hash_span },
    });
    const hash_stmt = try buildPropAssignment(self, func_name_span, "__workletHash", hash_node, func_node_idx);

    // 2. funcName.__closure = { var1: var1, var2: var2, ... };
    const closure_obj = try buildClosureObject(self, closure_vars);
    const closure_stmt = try buildPropAssignment(self, func_name_span, "__closure", closure_obj, func_node_idx);

    // 3. funcName.__initData = { code: "...", location: "..." };
    const is_release = @import("define.zig").isProductionBuild(self.options.define);
    const init_data_obj = try buildInitDataObject(self, init_code, if (is_release) null else source_location, zero_span);
    const init_data_stmt = try buildPropAssignment(self, func_name_span, "__initData", init_data_obj, func_node_idx);
    if (is_release) return .{ .nodes = .{ hash_stmt, closure_stmt, init_data_stmt, .none, .none }, .len = 3 };

    // 4. funcName.__stackDetails = [new global.Error(), lineOffset, -27];
    // Babel react-native-worklets plugin 포맷 (workletFactory.ts:298-327).
    // Reanimated runtime이 worklet 예외 처리 시 __stackDetails[0]에서 Error 객체를 읽음.
    // 빈 배열이면 stack trace 관련 경로에서 silently 실패할 수 있음 (#1203).
    // lineOffset = 1 - (closure_vars.len + 2) — closure destructuring에 의한 라인 시프트 보정.
    const line_offset: i32 = if (closure_vars.len > 0) 1 - @as(i32, @intCast(closure_vars.len + 2)) else 1;
    const stack_array = try buildStackDetailsArray(self, line_offset, zero_span, metadata_scope);
    const stack_stmt = try buildPropAssignment(self, func_name_span, "__stackDetails", stack_array, func_node_idx);

    // 5. funcName.__pluginVersion = "<version>";
    // Reanimated dev mode가 jsVersion과 대조 (serializable.native.ts:464) —
    // 불일치 시 WorkletsError throw. 번들러가 사용자 react-native-worklets 버전을
    // 전달하지 않으면 WORKLET_PLUGIN_VERSION fallback.
    // 매 worklet당 allocPrint 방지를 위해 Transformer.init에서 pre-computed span 사용.
    const version_span = self.plugins.worklet.plugin_version_span orelse try self.ast.addString("\"" ++ WORKLET_PLUGIN_VERSION ++ "\"");
    const version_node = try self.ast.addNode(.{
        .tag = .string_literal,
        .span = version_span,
        .data = .{ .string_ref = version_span },
    });
    const version_stmt = try buildPropAssignment(self, func_name_span, "__pluginVersion", version_node, func_node_idx);

    return .{ .nodes = .{ hash_stmt, closure_stmt, init_data_stmt, stack_stmt, version_stmt }, .len = 5 };
}

/// Babel react-native-worklets/plugin 호환을 위한 worklet 플러그인 버전.
/// Babel은 package.json의 version을 주입 — ZNTC는 정적 문자열 사용.
pub const WORKLET_PLUGIN_VERSION = "zntc-0.0.1";

/// { var1: var1, var2: var2, ... } 객체 리터럴 노드를 생성한다.
/// explicit key-value 형식으로 생성하고, value의 identifier_reference에
/// 원본 참조의 symbol_id를 복사하여 scope hoisting rename을 지원한다.
/// __stackDetails 배열 노드 생성: `[new global.Error(), <lineOffset>, -27]`.
/// Babel workletFactory.ts:298-327 대응. Reanimated가 worklet 예외 발생 시 stack trace 생성에 사용.
fn buildStackDetailsArray(
    self: *Transformer,
    line_offset: i32,
    zero_span: Span,
    metadata_scope: @import("../../semantic/scope.zig").ScopeId,
) Error!NodeIndex {
    // global identifier
    const global_id = try self.makeLexicalScopeRefAtScope("global", metadata_scope);
    // Error — `global.Error` 의 속성 이름
    const error_id = try es_helpers.makePropertyName(self, "Error");
    // global.Error member expression
    const global_error = try self.addExtraNode(.static_member_expression, zero_span, &.{
        @backingInt(global_id), @backingInt(error_id), 0,
    });
    // new global.Error()
    const empty_args = try self.ast.addNodeList(&.{});
    const new_expr = try self.addExtraNode(.new_expression, zero_span, &.{
        @backingInt(global_error), empty_args.start, empty_args.len, 0,
    });

    // 숫자 literal 2개 (lineOffset, -27)
    const line_num = try makeI32Literal(self, line_offset);
    const neg27 = try makeI32Literal(self, -27);

    const list = try self.ast.addNodeList(&.{ new_expr, line_num, neg27 });
    return self.ast.addNode(.{
        .tag = .array_expression,
        .span = zero_span,
        .data = .{ .list = list },
    });
}

/// 정수 값을 numeric_literal 노드로 변환. 음수면 unary_expression(`-`)으로 감싼다.
/// (JS 스펙상 음수 리터럴은 unary minus + 양수 리터럴의 조합)
fn makeI32Literal(self: *Transformer, value: i32) Error!NodeIndex {
    // @abs 는 i32→u32 라 minInt(-2147483648)도 2147483648 로 안전. (기존 @intCast(-value) 는
    // -minInt 가 i32 범위를 넘어 overflow panic.) 부호는 아래 value>=0 분기가 그대로 처리.
    const abs_val: u32 = @abs(value);
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{abs_val}) catch return error.OutOfMemory;
    const span = try self.ast.addString(s);
    const num = try self.ast.addNode(.{
        .tag = .numeric_literal,
        .span = span,
        .data = .{ .string_ref = span },
    });
    if (value >= 0) return num;
    // unary_expression: extra = [operand, operator_kind]
    const extra = try self.ast.addExtras(&.{ @backingInt(num), @backingInt(token_mod.Kind.minus) });
    return self.ast.addNode(.{
        .tag = .unary_expression,
        .span = span,
        .data = .{ .extra = extra },
    });
}

/// Closure object values are fresh reads at the generated factory site.
/// Preserve their exact semantic evidence as well as their SymbolId so
/// coverage and downstream scope analysis see the use.
fn makeClosureRead(self: *Transformer, name: Span, source: NodeIndex) Error!NodeIndex {
    const ref = try self.makeIdentifierRefWithSymbol(name, source);
    if (self.semantic_edit_enabled) {
        try self.recordCopiedRead(ref, self.current_scope);
        try self.trackUserReadFromBinding(ref, source, self.current_scope);
    }
    return ref;
}

fn buildClosureObject(self: *Transformer, closure_vars: []const ClosureVar) Error!NodeIndex {
    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);
    const zero_span = Span{ .start = 0, .end = 0 };

    for (closure_vars) |cv| {
        const name_value = try @import("../../lexer/scanner.zig").Scanner.decodeIdentifierEscapesAlloc(self.allocator, cv.name);
        defer if (name_value.ptr != cv.name.ptr) self.allocator.free(name_value);
        // A copied user name already has an authoritative source/value datum.
        // Keep source spelling source-backed instead of rewrapping its escapes
        // as a logical StringTable value. Fresh factory names stay canonical.
        const source_name_span = source: {
            if (cv.class_factory_base == null) {
                const original = self.ast.getNode(cv.ref_idx);
                if (original.tag == .identifier_reference or original.tag == .assignment_target_identifier or original.tag == .jsx_identifier) {
                    const datum = original.data.string_ref;
                    const text = self.ast.getText(datum);
                    const same_value = if (datum.start & ast_mod.Ast.STRING_TABLE_BIT != 0)
                        std.mem.eql(u8, text, name_value)
                    else
                        @import("../../lexer/scanner.zig").Scanner.identifierValueEquals(text, name_value);
                    if (same_value) break :source datum;
                }
            }
            break :source try self.ast.addString(name_value);
        };
        const closure_key = cv.closure_key orelse cv.name;
        const key_span = if (std.mem.eql(u8, closure_key, cv.name))
            source_name_span
        else
            try self.ast.addString(closure_key);
        const key = try es_helpers.makePropertyNameFromSpan(self, key_span);
        // 값 생성: 일반 closure는 identifier_reference, worklet class factory는
        // `<BaseClass>.<name>` 형태의 static_member_expression.
        const value = if (cv.class_factory_base) |base| blk: {
            // `<BaseClass>` — ref_idx 는 `new BaseClass()` 의 callee 라 그 클래스 심볼을 물려받는다.
            const callee = self.ast.getNode(cv.ref_idx);
            const base_ref = if (self.getSymbolIdAt(cv.ref_idx) == null and callee.tag == .identifier_reference)
                try makeClosureRead(self, callee.data.string_ref, cv.ref_idx)
            else
                try self.makeUserRefNamed(base, cv.ref_idx);
            const factory_ref = try es_helpers.makePropertyNameFromSpan(self, key_span);
            break :blk try self.addExtraNode(.static_member_expression, zero_span, &.{
                @backingInt(base_ref), @backingInt(factory_ref), 0,
            });
        } else blk: {
            break :blk try makeClosureRead(self, source_name_span, cv.ref_idx);
        };
        const prop = try self.ast.addNode(.{
            .tag = .object_property,
            .span = zero_span,
            .data = .{ .binary = .{ .left = key, .right = value, .flags = 0 } },
        });
        try self.scratch.append(self.allocator, prop);
    }

    const obj_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    return self.ast.addNode(.{
        .tag = .object_expression,
        .span = zero_span,
        .data = .{ .list = obj_list },
    });
}

/// { code: "...", location: "..." } 객체 리터럴 노드를 생성한다.
fn buildInitDataObject(self: *Transformer, init_code: []const u8, source_location: ?[]const u8, zero_span: Span) Error!NodeIndex {
    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);

    // code property
    {
        const key = try es_helpers.makePropertyName(self, "code");

        // escape the init code string for JS literal
        const escaped = try escapeStringForJs(self.allocator, init_code);
        var quoted_buf: std.ArrayList(u8) = .empty;
        defer quoted_buf.deinit(self.allocator);
        try quoted_buf.append(self.allocator, '"');
        try quoted_buf.appendSlice(self.allocator, escaped);
        try quoted_buf.append(self.allocator, '"');
        self.allocator.free(escaped);

        const value_span = try self.ast.addString(quoted_buf.items);
        const value = try self.ast.addNode(.{
            .tag = .string_literal,
            .span = value_span,
            .data = .{ .string_ref = value_span },
        });
        const prop = try self.ast.addNode(.{
            .tag = .object_property,
            .span = zero_span,
            .data = .{ .binary = .{ .left = key, .right = value, .flags = 0 } },
        });
        try self.scratch.append(self.allocator, prop);
    }

    // location property
    if (source_location) |location| {
        const key = try es_helpers.makePropertyName(self, "location");

        var loc_buf: [1024]u8 = undefined;
        const loc_str = std.fmt.bufPrint(&loc_buf, "\"{s}\"", .{location}) catch return error.OutOfMemory;
        const value_span = try self.ast.addString(loc_str);
        const value = try self.ast.addNode(.{
            .tag = .string_literal,
            .span = value_span,
            .data = .{ .string_ref = value_span },
        });
        const prop = try self.ast.addNode(.{
            .tag = .object_property,
            .span = zero_span,
            .data = .{ .binary = .{ .left = key, .right = value, .flags = 0 } },
        });
        try self.scratch.append(self.allocator, prop);
    }

    // NOTE: sourceMap 필드는 실제 source map 데이터를 생성할 때만 추가해야 함.
    // 빈 문자열을 주입하면 Reanimated 네이티브가 JSON 파싱 시도 → 파싱 실패로
    // UI Runtime 초기화가 abort되어 _microtaskQueueFinalizers 등이 세팅 안 됨.
    // Babel plugin도 sourceMap 생성 성공 시에만 주입 (workletFactory.ts:187-191).
    // ZNTC는 worklet 수준 source map 미지원 → 필드 생략.

    const obj_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    return self.ast.addNode(.{
        .tag = .object_expression,
        .span = zero_span,
        .data = .{ .list = obj_list },
    });
}

const string_escape = @import("../../string_escape.zig");

fn escapeStringForJs(allocator: std.mem.Allocator, input: []const u8) Error![]const u8 {
    return string_escape.escapeToOwned(allocator, input);
}

// ================================================================
// Phase 3: Init Code 생성
// ================================================================

/// worklet 함수의 __initData.code를 생성한다.
///
/// 문자열 기반 코드 생성: closure 변수 destructuring + 원본 함수 body를 조합.
/// Codegen 기반 AST 재생성은 향후 최적화로 전환 가능.
///
/// 생성 형태:
///   function funcName(params){const{v1,v2}=this.__closure;...originalBody...}
pub fn generateInitCode(
    self: *Transformer,
    func_name: []const u8,
    body_idx: NodeIndex,
    closure_vars: []const ClosureVar,
    params: ast_mod.NodeList,
    flags: u32,
) Error![]const u8 {
    const zero_span = Span{ .start = 0, .end = 0 };

    // arrow ExpressionBody 보정: body가 block/function_body가 아니면
    // `{ return expr; }`로 감싸 implicit return 의미를 복원한다.
    // (es2015_arrow는 visited body만 래핑하고 original_body_idx는 pre-visit expression을 그대로 넘기므로,
    //  __initData.code 경로에서 return이 누락되어 UI thread가 undefined를 반환하는 문제를 수정.)
    var new_body_idx = blk: {
        if (body_idx.isNone()) break :blk body_idx;
        const body_node = self.ast.getNode(body_idx);
        if (body_node.tag == .block_statement or body_node.tag == .function_body) {
            break :blk body_idx;
        }
        const ret_stmt = try self.ast.addNode(.{
            .tag = .return_statement,
            .span = body_node.span,
            .data = .{ .unary = .{ .operand = body_idx, .flags = 0 } },
        });
        const list = try self.ast.addNodeList(&.{ret_stmt});
        break :blk try self.ast.addNode(.{
            .tag = .block_statement,
            .span = body_node.span,
            .data = .{ .list = list },
        });
    };
    if (closure_vars.len > 0) {
        const destr_stmt = try buildClosureDestructuring(self, closure_vars, zero_span);
        new_body_idx = try self.prependStatementsToBody(new_body_idx, &.{destr_stmt});
    }

    // synthetic function: function funcName(params) { ...body... }
    const name_node = try es_helpers.makeSyntheticBinding(self, try self.ast.addString(func_name));
    const none = @backingInt(NodeIndex.none);

    const params_node = try self.ast.addFormalParameters(params, zero_span);
    const synthetic_func = try self.addExtraNode(.function_declaration, zero_span, &.{
        @backingInt(name_node),    @backingInt(params_node),
        @backingInt(new_body_idx), flags,
        none,
    });

    // 단일 문장 프로그램 생성
    const prog_list = try self.ast.addNodeList(&.{synthetic_func});
    const program = try self.ast.addNode(.{
        .tag = .program,
        .span = zero_span,
        .data = .{ .list = prog_list },
    });

    // __initData.code is a detached serialized program. Its closure destructuring
    // bindings and the body references must resolve in one graph, independently
    // of the outer module graph (where captured references still name outer
    // symbols). Analyze this exact program before codegen so every emitted
    // identifier is looked up by the payload's own SymbolId and ScopeId.
    // SemanticAnalyzer retains stable copies of generated names that share the
    // AST's string table. Keep those rows in a short-lived arena so this
    // detached graph does not leak through the transformer's general allocator.
    var payload_arena = std.heap.ArenaAllocator.init(self.allocator);
    defer payload_arena.deinit();
    var payload_semantic = try analyzeSerializedProgram(payload_arena.allocator(), self.ast, program);
    defer payload_semantic.deinit();

    // Codegen으로 code string 생성 (minified, TS 타입 스트리핑 완료된 AST 사용)
    var codegen = initSerializedCodegen(self.allocator, self.ast, &payload_semantic);
    const code = codegen.generate(program) catch return error.OutOfMemory;
    // codegen의 buf는 codegen이 소유 → 복제 필요
    const duped = self.allocator.dupe(u8, code) catch return error.OutOfMemory;
    codegen.deinit();
    return duped;
}

fn analyzeSerializedProgram(allocator: std.mem.Allocator, ast: *Ast, program: NodeIndex) Error!semantic_mod.SemanticAnalyzer {
    const previous_transformed_root = ast.transformed_root;
    ast.transformed_root = program;
    defer ast.transformed_root = previous_transformed_root;

    var semantic = semantic_mod.SemanticAnalyzer.init(allocator, ast);
    semantic.is_ts = ast.is_typescript;
    errdefer semantic.deinit();
    semantic.analyze() catch return error.OutOfMemory;
    return semantic;
}

fn initSerializedCodegen(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    semantic: *const semantic_mod.SemanticAnalyzer,
) @import("../../codegen/codegen.zig").Codegen {
    const codegen_mod = @import("../../codegen/codegen.zig");
    return codegen_mod.Codegen.initWithOptions(allocator, ast, serializedCodegenOptions(semantic));
}

fn serializedCodegenOptions(semantic: *const semantic_mod.SemanticAnalyzer) CodegenOptions {
    return .{
        .minify_whitespace = true,
        // Worklet names and __closure keys are serialization contracts; this
        // graph supplies identity without applying the outer bundle's mangle.
        .semantic_symbol_ids = semantic.symbol_ids.items,
        .semantic_symbols = semantic.symbols.items,
        .semantic_scope_maps = semantic.scope_maps.items,
        .generated_iife_scope_owner_map = &semantic.scope_owner_map,
        .require_generated_iife_symbols = true,
        .namespace_declaration_owners = &semantic.namespace_declaration_owners,
    };
}

/// const { var1, var2, ... } = this.__closure; 문을 생성한다.
fn buildClosureDestructuring(self: *Transformer, closure_vars: []const ClosureVar, zero_span: Span) Error!NodeIndex {
    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);
    const none = @backingInt(NodeIndex.none);

    // object binding pattern: { var1, var2, ... }
    // codegen에서 binding_property.right가 NodeIndex.none이면 `{key}` shorthand로 출력됨.
    // Babel/Metro 출력 (`const {X,Y}`)과 형태 일치 — Reanimated가 worklet code string을 파싱할 때 동일 형태 기대.
    // key 는 buildClosureObject 가 만든 `__closure` 객체의 속성 이름(원래 이름)과 같아야 한다.
    for (closure_vars) |cv| {
        if (cv.skip_binding) continue;
        const closure_key = cv.closure_key orelse cv.name;
        const key_span = try self.ast.addString(closure_key);
        const key = try es_helpers.makePropertyNameFromSpan(self, key_span);
        const binding = if (std.mem.eql(u8, closure_key, cv.name))
            NodeIndex.none
        else
            try es_helpers.makeExactSyntheticBinding(self, cv.name);
        const prop = try self.ast.addNode(.{
            .tag = .binding_property,
            .span = zero_span,
            .data = .{ .binary = .{ .left = key, .right = binding, .flags = 0 } },
        });
        try self.scratch.append(self.allocator, prop);
    }

    const pattern_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    const pattern = try self.ast.addNode(.{
        .tag = .object_pattern,
        .span = zero_span,
        .data = .{ .list = pattern_list },
    });

    // this.__closure
    const this_node = try self.ast.addNode(.{
        .tag = .this_expression,
        .span = zero_span,
        .data = .{ .none = 0 },
    });
    const closure_prop = try es_helpers.makePropertyName(self, "__closure");
    const this_closure = try self.addExtraNode(.static_member_expression, zero_span, &.{
        @backingInt(this_node),
        @backingInt(closure_prop),
        0, // flags
    });

    // variable_declarator: pattern = this.__closure
    const declarator = try self.addExtraNode(.variable_declarator, zero_span, &.{
        @backingInt(pattern),
        none, // type annotation
        @backingInt(this_closure), // init
    });

    // const 선언 (kind = 2: const)
    const decl_list = try self.ast.addNodeList(&.{declarator});
    return self.addExtraNode(.variable_declaration, zero_span, &.{
        2, // const
        decl_list.start,
        decl_list.len,
    });
}

test "Worklet serialized program resolves aliases and shadowed names by SymbolId" {
    const Scanner = @import("../../lexer/scanner.zig").Scanner;
    const Parser = @import("../../parser/parser.zig").Parser;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        \\function payload(param) {
        \\  const { external: alias, same } = this.__closure;
        \\  function shadow(same) { return same; }
        \\  return alias + same + param + payload() + shadow(1);
        \\}
    ;

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    const program = try parser.parse();
    var semantic = try analyzeSerializedProgram(allocator, &parser.ast, program);
    defer semantic.deinit();

    const find = struct {
        fn node(ast: *const Ast, name: []const u8, tag: Tag, occurrence: usize) ?u32 {
            var seen: usize = 0;
            for (ast.nodes.items, 0..) |candidate, index| {
                if (candidate.tag != tag or !std.mem.eql(u8, ast.getText(candidate.span), name)) continue;
                if (seen != occurrence) {
                    seen += 1;
                    continue;
                }
                return @intCast(index);
            }
            return null;
        }
    }.node;

    const alias_binding = find(&parser.ast, "alias", .binding_identifier, 0) orelse return error.TestUnexpectedResult;
    const alias_ref = find(&parser.ast, "alias", .identifier_reference, 0) orelse return error.TestUnexpectedResult;
    const same_outer_binding = find(&parser.ast, "same", .binding_identifier, 0) orelse return error.TestUnexpectedResult;
    const same_inner_binding = find(&parser.ast, "same", .binding_identifier, 1) orelse return error.TestUnexpectedResult;
    const same_inner_ref = find(&parser.ast, "same", .identifier_reference, 0) orelse return error.TestUnexpectedResult;
    const same_outer_ref = find(&parser.ast, "same", .identifier_reference, 1) orelse return error.TestUnexpectedResult;
    const param_binding = find(&parser.ast, "param", .binding_identifier, 0) orelse return error.TestUnexpectedResult;
    const param_ref = find(&parser.ast, "param", .identifier_reference, 0) orelse return error.TestUnexpectedResult;
    const payload_binding = find(&parser.ast, "payload", .binding_identifier, 0) orelse return error.TestUnexpectedResult;
    const payload_ref = find(&parser.ast, "payload", .identifier_reference, 0) orelse return error.TestUnexpectedResult;

    const ids = semantic.symbol_ids.items;
    try std.testing.expectEqual(ids[alias_binding], ids[alias_ref]);
    try std.testing.expectEqual(ids[same_outer_binding], ids[same_outer_ref]);
    try std.testing.expectEqual(ids[same_inner_binding], ids[same_inner_ref]);
    try std.testing.expectEqual(ids[param_binding], ids[param_ref]);
    try std.testing.expectEqual(ids[payload_binding], ids[payload_ref]);
    try std.testing.expect(ids[alias_binding] != null);
    try std.testing.expect(ids[same_outer_binding] != null);
    try std.testing.expect(ids[same_outer_binding] != ids[same_inner_binding]);

    const alias_sid = ids[alias_binding] orelse return error.TestUnexpectedResult;
    const outer_same_sid = ids[same_outer_binding] orelse return error.TestUnexpectedResult;
    const inner_same_sid = ids[same_inner_binding] orelse return error.TestUnexpectedResult;
    const payload_sid = ids[payload_binding] orelse return error.TestUnexpectedResult;
    const param_sid = ids[param_binding] orelse return error.TestUnexpectedResult;
    var overrides: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    try overrides.put(allocator, alias_sid, "__closureAlias");
    try overrides.put(allocator, outer_same_sid, "__outerSame");
    try overrides.put(allocator, payload_sid, "__payloadSelf");
    try overrides.put(allocator, param_sid, "__payloadParam");

    var correct_options = serializedCodegenOptions(&semantic);
    correct_options.semantic_symbol_name_overrides = &overrides;
    var correct_codegen = @import("../../codegen/codegen.zig").Codegen.initWithOptions(allocator, &parser.ast, correct_options);
    defer correct_codegen.deinit();
    const expected = try allocator.dupe(u8, try correct_codegen.generate(program));
    try std.testing.expect(std.mem.indexOf(u8, expected, "external:__closureAlias") != null);
    try std.testing.expect(std.mem.indexOf(u8, expected, "same:__outerSame") != null);
    try std.testing.expect(std.mem.indexOf(u8, expected, "__closureAlias+__outerSame+__payloadParam+__payloadSelf()") != null);
    try std.testing.expect(std.mem.indexOf(u8, expected, "function shadow(same){return same") != null);

    const Mutation = struct {
        node: u32,
        symbol_id: ?u32,
    };
    const mutations = [_]Mutation{
        .{ .node = alias_binding, .symbol_id = null },
        .{ .node = alias_ref, .symbol_id = null },
        .{ .node = alias_binding, .symbol_id = inner_same_sid },
        .{ .node = same_outer_binding, .symbol_id = null },
        .{ .node = same_outer_ref, .symbol_id = null },
        .{ .node = same_outer_ref, .symbol_id = inner_same_sid },
        .{ .node = payload_binding, .symbol_id = null },
        .{ .node = payload_ref, .symbol_id = null },
        .{ .node = param_binding, .symbol_id = null },
        .{ .node = param_ref, .symbol_id = null },
    };
    var detected_mutations: usize = 0;
    for (mutations) |mutation| {
        const mutant_ids = try allocator.dupe(?u32, ids);
        mutant_ids[mutation.node] = mutation.symbol_id;
        var mutant_options = serializedCodegenOptions(&semantic);
        mutant_options.semantic_symbol_ids = mutant_ids;
        mutant_options.semantic_symbol_name_overrides = &overrides;
        var mutant_codegen = @import("../../codegen/codegen.zig").Codegen.initWithOptions(allocator, &parser.ast, mutant_options);
        defer mutant_codegen.deinit();
        const mutant_output = mutant_codegen.generate(program) catch {
            detected_mutations += 1;
            continue;
        };
        try std.testing.expect(!std.mem.eql(u8, expected, mutant_output));
        detected_mutations += 1;
    }
    try std.testing.expectEqual(mutations.len, detected_mutations);
}

test "Worklet serialized identity resists ten hostile binding shapes" {
    const Scanner = @import("../../lexer/scanner.zig").Scanner;
    const Parser = @import("../../parser/parser.zig").Parser;

    const Fixture = struct {
        source: []const u8,
        binding: []const u8,
        reference: []const u8,
    };
    const fixtures = [_]Fixture{
        .{ .source = "function payload(){ const {external: alias} = this.__closure; return alias; }", .binding = "alias", .reference = "alias" },
        .{ .source = "function payload(){ const {value} = this.__closure; return value; }", .binding = "value", .reference = "value" },
        .{ .source = "function payload(){ const {value = fallback} = this.__closure; return value; }", .binding = "value", .reference = "value" },
        .{ .source = "function payload(){ const {nested: {leaf}} = this.__closure; return leaf; }", .binding = "leaf", .reference = "leaf" },
        .{ .source = "function payload(){ const {value, ...rest} = this.__closure; return rest.value; }", .binding = "rest", .reference = "rest" },
        .{ .source = "function payload(){ function recurse(){ return recurse(); } return recurse(); }", .binding = "recurse", .reference = "recurse" },
        .{ .source = "function payload(){ try { throw 1; } catch (caught) { return caught; } }", .binding = "caught", .reference = "caught" },
        .{ .source = "function payload(){ for (const item of items) consume(item); return 0; }", .binding = "item", .reference = "item" },
        .{ .source = "function payload(){ let selected = 1; switch (selected) { case 1: selected += 1; } return selected; }", .binding = "selected", .reference = "selected" },
        .{ .source = "function payload(){ function nested(input){ return input; } return nested(value); }", .binding = "input", .reference = "input" },
    };

    const find = struct {
        fn node(ast: *const Ast, name: []const u8, tag: Tag) ?u32 {
            for (ast.nodes.items, 0..) |candidate, index| {
                if (candidate.tag == tag and std.mem.eql(u8, ast.getText(candidate.span), name)) return @intCast(index);
            }
            return null;
        }
    }.node;

    for (fixtures) |fixture| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var scanner = try Scanner.init(allocator, fixture.source);
        var parser = Parser.init(allocator, &scanner);
        parser.configureFromExtension(".ts");
        const program = try parser.parse();
        var semantic = try analyzeSerializedProgram(allocator, &parser.ast, program);
        defer semantic.deinit();

        const binding = find(&parser.ast, fixture.binding, .binding_identifier) orelse return error.TestUnexpectedResult;
        const reference = find(&parser.ast, fixture.reference, .identifier_reference) orelse return error.TestUnexpectedResult;
        try std.testing.expect(semantic.symbol_ids.items[binding] != null);
        try std.testing.expectEqual(semantic.symbol_ids.items[binding], semantic.symbol_ids.items[reference]);
    }
}

test "Worklet serialized codegen requires detached enum and namespace identities" {
    const Scanner = @import("../../lexer/scanner.zig").Scanner;
    const Parser = @import("../../parser/parser.zig").Parser;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        \\namespace Outer { export namespace Inner { export const value = 1; } }
        \\enum Mode { Idle = 1, Busy = 2 }
        \\function payload() { return Outer.Inner.value + Mode.Busy; }
    ;

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    const program = try parser.parse();
    var semantic = try analyzeSerializedProgram(allocator, &parser.ast, program);
    defer semantic.deinit();

    var namespace_names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    var namespace_parameter_count: usize = 0;
    for (semantic.symbols.items, 0..) |symbol, sid| {
        if (symbol.synthetic_kind != .namespace_iife_parameter) continue;
        const name = try std.fmt.allocPrint(allocator, "__workletNamespace{d}", .{namespace_parameter_count});
        try namespace_names.put(allocator, @intCast(sid), name);
        namespace_parameter_count += 1;
    }
    try std.testing.expect(namespace_parameter_count > 0);

    var codegen_options = serializedCodegenOptions(&semantic);
    codegen_options.semantic_symbol_name_overrides = &namespace_names;
    var codegen = @import("../../codegen/codegen.zig").Codegen.initWithOptions(allocator, &parser.ast, codegen_options);
    defer codegen.deinit();
    const output = try codegen.generate(program);
    try std.testing.expect(output.len > 0);
    var namespace_name_it = namespace_names.valueIterator();
    while (namespace_name_it.next()) |name| {
        try std.testing.expect(std.mem.indexOf(u8, output, name.*) != null);
    }
}
