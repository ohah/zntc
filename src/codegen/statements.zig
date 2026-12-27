//! Codegen helpers for comments and statement-level emission.

const std = @import("std");
const keep_names = @import("keep_names.zig");
const ast_mod = @import("../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Kind = @import("../lexer/token.zig").Kind;
const Comment = @import("../lexer/scanner.zig").Comment;
const string_escape = @import("../string_escape.zig");
const writer = @import("writer.zig");
const call_emit = @import("calls.zig");
const bindings_emit = @import("bindings.zig");
const ast_walk = @import("../parser/ast_walk.zig");
const precedence = @import("precedence.zig");
const Level = precedence.Level;

const writeNewline = writer.writeNewline;
const writeIndent = writer.writeIndent;
const writeSpace = writer.writeSpace;
const trimTrailingSemicolonBeforeMinifyBoundary = writer.trimTrailingSemicolonBeforeMinifyBoundary;

/// 주석 원문이 줄 주석(`//`)인지.
fn isLineComment(src: []const u8) bool {
    return src.len >= 2 and src[0] == '/' and src[1] == '/';
}

/// `/* @__PURE__ */` 만 적힌 주석인지. 표시는 호출 노드가 갖고 있다가 직접 쓴다. 원문도 쓰면
/// 호출이 사라진 자리(`side()` 만 남은 `/* @__PURE__ */ g(side())`)에서 다른 호출의 표시가 된다.
fn isPureAnnotation(src: []const u8) bool {
    const text = if (isLineComment(src)) src[2..] else if (src.len >= 4) src[2 .. src.len - 2] else return false;
    const mark = std.mem.trim(u8, text, " \t\r\n*");
    return std.mem.eql(u8, mark, "@__PURE__") or std.mem.eql(u8, mark, "#__PURE__");
}

/// 출력에 남는 주석인지. minify 모드에서는 legal comment (@license, @preserve, /*!)만 남는다 (D022).
fn isKeptComment(self: anytype, comment: Comment) bool {
    if (self.options.minify_whitespace and !comment.is_legal) return false;
    return !isPureAnnotation(self.ast.source[comment.start..comment.end]);
}

/// 주석 하나를 방출하고 뒤처리. **줄 주석 뒤에는 minify 여부와 무관하게 실제 개행을
/// 쓴다** — `writeNewline` 은 minify 에서 no-op 이라, 그대로 두면 `//` 뒤의 코드가
/// 전부 주석에 먹혀 번들이 깨진다 (`// @license` 같은 legal 주석은 minify 에서도
/// 살아남으므로 실제로 발생한다).
fn writeCommentAndTerminator(self: anytype, src: []const u8) !void {
    try self.write(src);
    if (self.options.minify_whitespace and isLineComment(src)) {
        try self.write(self.options.newline);
        return;
    }
    try writeNewline(self);
    try writeIndent(self);
}

/// 주석 출력. pos가 null이면 남은 모든 주석 출력 (trailing).
pub fn emitComments(self: anytype, pos: ?u32) !void {
    while (self.next_comment_idx < self.comments.len) {
        const comment = self.comments[self.next_comment_idx];
        if (pos) |p| {
            if (comment.start > p) break;
        }
        if (!isKeptComment(self, comment)) {
            self.next_comment_idx += 1;
            continue;
        }
        // 주석은 lexer가 직접 수집한 원문 span — 합성 노드 아님 (#1407 safe).
        // writeNewline 이 indent 를 먹으므로 후속 content 위해 복원 (#1508).
        try writeCommentAndTerminator(self, self.ast.source[comment.start..comment.end]);
        self.next_comment_idx += 1;
    }
}

/// skip_nodes로 마킹되어 codegen 시 생략되는지 확인. emitNode 내부의 early-return과
/// 동일 판정 — list emission에서 newline/indent를 미리 쓰지 않기 위해 사전 체크용.
pub fn isSkipped(self: anytype, idx: NodeIndex) bool {
    if (idx.isNone()) return false;
    // A module that only had its import reads rewritten still lists its types.
    if (self.ast.isTypeOnlyStatement(self.ast.getNode(idx))) return true;
    const meta = self.options.linking_metadata orelse return false;
    const node_idx = @backingInt(idx);
    return node_idx < meta.skip_nodes.capacity() and meta.skip_nodes.isSet(node_idx);
}

/// program/block 안 statement 가 출력 단계에서 elide 되는지. mangle skip_nodes 외에
/// `minify_whitespace` 모드에서는 `empty_statement` 도 elide — minify pass 가
/// dead declaration 을 empty_statement 로 변환한 결과 (`;;;` 누적) 가 그대로 출력
/// 되던 cosmetic 갭 정리. esbuild/oxc 도 동일 동작.
inline fn isElidedStmt(self: anytype, idx: NodeIndex) bool {
    if (isSkipped(self, idx)) return true;
    if (self.options.omit_strict_directives and !idx.isNone() and self.ast.getNode(idx).tag == .directive) return true;
    // `NodeIndex.none` 은 sentinel max — bound check 가 자연 차단.
    const ni = @backingInt(idx);
    if (ni >= self.ast.nodes.items.len) return false;
    return isEmptied(self, idx);
}

/// An empty statement without a place in the source stands for one that was taken out.
pub fn isEmptied(self: anytype, idx: NodeIndex) bool {
    const node = self.ast.getNode(idx);
    return node.tag == .empty_statement and (self.options.minify_whitespace or node.span.len() == 0);
}

fn lastNonElidedStmt(self: anytype, indices: []const u32) ?NodeIndex {
    var i = indices.len;
    while (i > 0) {
        i -= 1;
        const idx: NodeIndex = @fromBackingInt(@intCast(indices[i]));
        if (idx.isNone()) continue;
        if (isElidedStmt(self, idx)) continue;
        return idx;
    }
    return null;
}

fn stmtNeedsTrailingSemicolonBeforeBlockClose(self: anytype, idx: NodeIndex) bool {
    if (idx.isNone()) return false;
    const node = self.ast.getNode(idx);
    return switch (node.tag) {
        .for_statement => blk: {
            const e = node.data.extra;
            if (e + 3 >= self.ast.extra_data.items.len) break :blk false;
            break :blk stmtNeedsTrailingSemicolonBeforeBlockClose(self, @fromBackingInt(@intCast(self.ast.extra_data.items[e + 3])));
        },
        .for_in_statement, .for_of_statement, .for_await_of_statement => stmtNeedsTrailingSemicolonBeforeBlockClose(self, node.data.ternary.c),
        .while_statement => stmtNeedsTrailingSemicolonBeforeBlockClose(self, node.data.binary.right),
        .if_statement => blk: {
            const t = node.data.ternary;
            if (!t.c.isNone() and !isElidedAlternate(self, t.c)) {
                break :blk stmtNeedsTrailingSemicolonBeforeBlockClose(self, t.c);
            }
            break :blk stmtNeedsTrailingSemicolonBeforeBlockClose(self, t.b);
        },
        .labeled_statement, .with_statement => stmtNeedsTrailingSemicolonBeforeBlockClose(self, node.data.binary.right),
        .empty_statement => true,
        else => false,
    };
}

pub fn emitProgram(self: anytype, node: Node) !void {
    const list = node.data.list;
    const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
    var emitted = false;
    var names_emitted = !self.options.keep_names;
    var preamble = self.options.program_preamble;
    for (indices) |raw_idx| {
        const node_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
        if (node_idx.isNone()) continue;
        // skip_nodes된 statement는 emitNode가 early-return하지만 newline은 이미 찍혀
        // 빈 줄이 남는다 (#1602). 사전 체크로 해당 slot 전체를 건너뛴다.
        if (isElidedStmt(self, node_idx)) continue;
        const tag = self.ast.getNode(node_idx).tag;
        if (preamble.len > 0 and tag != .hashbang and tag != .directive) {
            if (emitted) try writeNewline(self);
            try self.write(preamble);
            preamble = "";
            emitted = false;
            const first_statement = self.ast.getNode(node_idx);
            // The first lowered statement can be a zero-width generated node.
            // Flush comments at its source position before nested emitters can
            // attach a leading Program comment inside the generated expression.
            if (first_statement.span.start & ast_mod.Ast.STRING_TABLE_BIT == 0) {
                try emitComments(self, first_statement.span.start);
            }
        }
        if (!names_emitted and tag != .hashbang and tag != .directive) {
            for (indices) |raw| {
                if (isElidedStmt(self, @fromBackingInt(@intCast(raw)))) continue;
                const target = keep_names.hoistedFunctionName(self, raw) orelse continue;
                if (emitted) try writeNewline(self);
                try keep_names.emitNameStatement(self, target.name, target.original);
                emitted = true;
            }
            names_emitted = true;
        }
        // minify 시 standalone block_statement (`if(true){...}` fold 잔여 등) 가
        // declaration 을 가지지 않으면 unwrap — `{f()}` → `f();` (probe11).
        if (self.options.minify_whitespace) {
            if (tryUnwrapStandaloneBlock(self, node_idx)) |inner| {
                for (inner) |inner_raw| {
                    const inner_idx: NodeIndex = @fromBackingInt(@intCast(inner_raw));
                    if (inner_idx.isNone()) continue;
                    if (isElidedStmt(self, inner_idx)) continue;
                    if (emitted) try writeNewline(self);
                    try self.emitNode(inner_idx);
                    emitted = true;
                }
                continue;
            }
        }
        if (emitted) try writeNewline(self);
        try self.emitNode(node_idx);
        // A hashbang always ends at a physical newline, even in minified code.
        if (tag == .hashbang and self.options.minify_whitespace)
            try self.write(self.options.newline);
        emitted = true;
    }
    if (preamble.len > 0) {
        if (emitted) try writeNewline(self);
        try self.write(preamble);
    }
    if (emitted) try writeNewline(self);
    // 파일 끝에 남은 주석들 출력
    try emitComments(self, null);
}

/// `idx` 가 outer scope 와 의미 동일하게 unwrap 가능한 standalone block_statement
/// 면 그 안 statement indices 반환.
///
/// 차단 조건:
/// - let/const → block-scoped binding leak. unwrap 시 outer scope 에 노출.
/// - function_declaration / class_declaration → 동일 (block-scoped function in
///   strict mode + class always block-scoped).
/// - var when `esm_var_assign_only` → 일반 모드에선 var hoisting 으로 outer 와
///   동등 (semantically OK), 그러나 ESM wrap 모드의 hoist scan (`esm_wrap.zig`
///   의 `hoisted_var_names` 수집) 이 top-level statement 만 iterate 해서 block
///   안 var 를 못 잡는다 → unwrap 후 codegen 이 var 키워드 제거하면 미선언
///   할당. `singleUnwrappableStmt` 와 동일 정책.
fn tryUnwrapStandaloneBlock(self: anytype, idx: NodeIndex) ?[]const u32 {
    const node = self.ast.getNode(idx);
    if (node.tag != .block_statement) return null;
    const list = node.data.list;
    const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
    for (indices) |raw| {
        const child_idx: NodeIndex = @fromBackingInt(@intCast(raw));
        if (child_idx.isNone()) continue;
        const child = self.ast.getNode(child_idx);
        switch (child.tag) {
            .variable_declaration => {
                const kind = self.ast.variableDeclarationKind(child);
                if (kind != .@"var") return null; // let/const → leak
                if (self.options.esm_var_assign_only) return null; // hoist scan 미커버
            },
            .function_declaration, .class_declaration => return null,
            else => {},
        }
    }
    return indices;
}

pub fn emitBlock(self: anytype, node: Node) !void {
    try emitBracedList(self, node);
}

/// 제어흐름 본문(`if`/`else`/`for`/`while`/`for-in`/`for-of`/`do-while`) 또는 standalone
/// statement 자리(상수-조건 DCE 로 남은 분기)의 노드를 emit. minify 시 그 자리가 "벗겨도
/// 안전한" statement 하나뿐인 block 이면 `{}` 를 제거하고 그 statement 만 출력
/// (`if(x){f()}` → `if(x)f()`). 그 외에는 노드를 그대로 emit.
pub fn emitStatementBody(self: anytype, body_idx: NodeIndex) !void {
    if (unwrappedStatementBody(self, body_idx)) |inner| {
        try self.emitNode(inner);
        return;
    }
    if (try emitMultiExprBlockAsSequence(self, body_idx)) return;
    try self.emitNode(body_idx);
}

/// `body_idx` 가 block 이고 unwrap as sequence 가능한지만 check (emit 안 함).
/// emitIfVerbatim 의 `else` 키워드 직후 spacing 결정에 사용.
pub fn canEmitMultiExprBlockAsSequence(self: anytype, body_idx: NodeIndex) bool {
    if (!self.options.minify_whitespace) return false;
    if (!self.options.minify_syntax) return false;
    if (body_idx.isNone()) return false;
    const body = self.ast.getNode(body_idx);
    if (body.tag != .block_statement) return false;
    const list = body.data.list;
    const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
    var count: usize = 0;
    for (indices) |raw| {
        const idx: NodeIndex = @fromBackingInt(@intCast(raw));
        if (isElidedStmt(self, idx)) continue;
        const n = self.ast.getNode(idx);
        if (n.tag != .expression_statement) return false;
        count += 1;
    }
    return count >= 2;
}

/// minify 시 block 안 모든 statement 가 expression_statement 이고 2개 이상이면
/// `{stmt1; stmt2; ...}` → `stmt1, stmt2, ...;` 로 emit (block + 각 `;` 제거,
/// comma operator sequence). `if/while/for` body 등 의 size 절약.
/// declaration 또는 control flow statement 가 끼면 false (block 그대로 emit).
fn emitMultiExprBlockAsSequence(self: anytype, body_idx: NodeIndex) !bool {
    if (!canEmitMultiExprBlockAsSequence(self, body_idx)) return false;
    // statement-start 마킹 (#4472). 이 경로는 `if (c) { a; b; }` 의 body block 을
    // `if(c) a,b;` 로 접는다 — 즉 sequence 의 **첫 원소가 statement 선두**에 놓인다.
    //
    // emitExpressionStatement 는 operand 를 emit 하기 전에 stmt_start 를 찍어,
    // object destructuring 할당(`({a} = b)`)과 object literal(`({})`)이 선두에 올 때
    // 괄호가 붙도록 한다. 그런데 아래 inner 는 expression_statement 를 건너뛰고
    // operand 를 직접 emit 하므로 그 마킹이 없었다 → `if(c){a:x}=f(),g();` 처럼
    // 괄호가 빠진 코드가 나왔다. 브라우저는 선두 `{` 를 블록으로, `a:` 를 라벨로
    // 읽어 `SyntaxError: Unexpected token ':'` — 빌드는 green 인데 런타임에 죽는다.
    //
    // 두 번째 원소부터는 `,` 뒤라 expression 위치이므로 `{` 가 object literal 로
    // 명확히 파싱된다 — 마킹은 첫 원소에만 필요하고, 여기서 찍으면 inner 가 그
    // 사이에 아무것도 쓰지 않으므로 정확히 첫 원소에 걸린다.
    //
    // inner 를 공유하는 ternary branch 경로(`c ? a,b : d`)는 statement 선두가
    // 아니라서 이 마킹을 하면 안 된다 — 그래서 inner 가 아니라 여기서 찍는다.
    self.stmt_start = self.buf.items.len;
    try emitMultiExprBlockSeqInner(self, body_idx);
    try self.writeByte(';');
    return true;
}

/// `canEmitMultiExprBlockAsSequence` 가 true 인 block 의 expr statement 들을
/// `a,b,c` (trailing `;` 없음) 로 emit. ternary branch 등 `;` 가 부적합한 위치 공유.
fn emitMultiExprBlockSeqInner(self: anytype, body_idx: NodeIndex) !void {
    const body = self.ast.getNode(body_idx);
    const list = body.data.list;
    const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
    var first = true;
    for (indices) |raw| {
        const idx: NodeIndex = @fromBackingInt(@intCast(raw));
        if (isElidedStmt(self, idx)) continue;
        if (!first) try self.writeByte(',');
        const n = self.ast.getNode(idx);
        try self.emitNode(n.data.unary.operand);
        first = false;
    }
}

/// `if` branch 가 ternary 의 한 쪽 (`c ? X : Y`) 으로 출력 가능한지 — single
/// expression statement 또는 multi-expr block (comma sequence) 면 true.
fn canEmitTernaryBranch(self: anytype, branch_idx: NodeIndex) bool {
    if (singleExprStmt(self, branch_idx) != null) return true;
    return canEmitMultiExprBlockAsSequence(self, branch_idx);
}

/// ternary branch emit. 단일 expression 은 `?:` 분기 자리의 level(`.yield`, esbuild EIf 의
/// yes/no)로 emit 해 필요한 괄호(comma sequence 등)를 precedence 가 재유도하게 한다 (#4481).
/// multi-expr block 은 AST 노드가 아니라 여기서 합성하는 comma 열이라 직접 감싼다.
fn emitTernaryBranch(self: anytype, branch_idx: NodeIndex) !void {
    if (singleExprStmt(self, branch_idx)) |e| {
        try self.emitExpr(e, .yield, .{});
        return;
    }
    try self.writeByte('(');
    try emitMultiExprBlockSeqInner(self, branch_idx);
    try self.writeByte(')');
}

/// `body_idx` 가 minify 시 `{}` 를 벗길 수 있는 block 이면 그 안의 단일 statement idx,
/// 아니면 null. `else` 키워드 spacing 결정에도 쓰여 별도 함수로 둔다.
fn unwrappedStatementBody(self: anytype, body_idx: NodeIndex) ?NodeIndex {
    if (!self.options.minify_whitespace or body_idx.isNone()) return null;
    const body = self.ast.getNode(body_idx);
    if (body.tag != .block_statement) return null;
    return singleUnwrappableStmt(self, body);
}

/// block 에서 "출력되는" statement 가 정확히 1개이고, 그게 `{}` 없이 단독으로 와도
/// 안전한 종류면 그 statement 의 idx 를 반환. 아니면 null.
///
/// **안전 조건**: lexical declaration(`let`/`const`/`class`/`function` 선언) 은 `if`/`for`
/// 본문으로 올 수 없으므로 거부. `if`/`for`/`while` 류는 뒤따르는 `else` 를 잘못 흡수
/// (dangling else)하거나 ASI 가 미묘해 보수적으로 거부. `var` 선언은 본문으로 valid 하고
/// hoisting 의미도 동일하므로 허용. `return`/`throw`/`break`/`continue`/`debugger`/
/// expression statement 는 `else` 흡수 불가 + lexical decl 아님 → 안전.
/// block 의 element 중 출력되는(= elided 아닌) statement 가 정확히 1개면 그 idx, 아니면 null
/// (0개 또는 2개+ → null).
fn singleNonElidedStmt(self: anytype, block: Node) ?NodeIndex {
    const list = block.data.list;
    const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
    var only: ?NodeIndex = null;
    for (indices) |raw| {
        const idx: NodeIndex = @fromBackingInt(@intCast(raw));
        if (isElidedStmt(self, idx)) continue;
        if (only != null) return null;
        only = idx;
    }
    return only;
}

fn singleUnwrappableStmt(self: anytype, block: Node) ?NodeIndex {
    const stmt_idx = singleNonElidedStmt(self, block) orelse return null; // 빈/2개+ block → `{}` 그대로
    const s = self.ast.getNode(stmt_idx);
    switch (s.tag) {
        .expression_statement,
        .return_statement,
        .throw_statement,
        .break_statement,
        .continue_statement,
        .debugger_statement,
        => return stmt_idx,
        // `var` 는 본문으로 valid + hoisting 동일 → 허용. 단 `esm_var_assign_only`
        // (wrapped ESM body) 에선 top-level `var` 키워드가 codegen 에서 제거되는데,
        // hoist scan 은 block 안 `var` 를 안 잡으므로 벗기면 미선언 할당 → 거부.
        .variable_declaration => return if (!self.options.esm_var_assign_only and
            self.ast.variableDeclarationKind(s) == .@"var") stmt_idx else null,
        else => return null,
    }
}

/// { item1 item2 ... } — 블록과 클래스 바디 공통.
/// `{` 앞 공백: 마지막 바이트가 공백/줄바꿈이 아니면 자동 추가 (이중 공백 방지).
/// 아직 소비되지 않은 주석 중 `end` 이전에 시작하는 것이 남아 있는가 (#4468).
/// minify 모드에선 legal 주석만 출력되므로, 그 외 주석은 "없는" 것으로 본다 —
/// 없는데도 분기에 들어가면 빈 블록에 쓸데없는 공백이 생긴다.
fn blockHasPendingCommentBefore(self: anytype, end: u32) bool {
    var i = self.next_comment_idx;
    while (i < self.comments.len) : (i += 1) {
        const c = self.comments[i];
        if (c.start >= end) return false;
        if (isKeptComment(self, c)) return true;
    }
    return false;
}

/// emitComments 가 마지막 주석 뒤에 남긴 newline + indent 를 되감는다.
/// 호출자가 곧바로 `}` 앞의 newline/indent 를 다시 쓰기 때문에, 그대로 두면
/// 빈 줄이 하나 생긴다.
///
/// 버퍼를 직접 되감으므로 소스맵의 줄·열 셈(`gen_line`/`gen_col`)도 함께
/// 되돌려야 한다. 안 그러면 지운 줄바꿈만큼 셈이 앞서 있어, 이 블록 뒤의
/// 매핑이 전부 한 줄씩 밀린다 — `catch { /* 주석 */ }` 처럼 한 줄짜리 블록이
/// 여러 줄로 펴진 파일에서 그 뒤 매핑이 통째로 어긋났다.
fn trimTrailingBlankForBlockClose(self: anytype) void {
    if (self.options.minify_whitespace) return;
    while (self.buf.items.len > 0) {
        const last = self.buf.items[self.buf.items.len - 1];
        if (last == ' ' or last == '\t' or last == '\n' or last == '\r') {
            if (last == '\n' and self.gen_line > 0) self.gen_line -= 1;
            self.buf.items.len -= 1;
        } else break;
    }
    self.gen_col = writer.trailingColumn(self.buf.items);
}

/// A plain (non-async, non-generator) named function declaration directly in a
/// block. Async and generator declarations are not Annex B candidates.
fn isLowerableBlockFunction(self: anytype, idx: NodeIndex) bool {
    if (idx.isNone()) return false;
    const node = self.ast.getNode(idx);
    if (node.tag != .function_declaration) return false;
    const extras = self.ast.extra_data.items;
    if (node.data.extra + 3 >= extras.len) return false;
    const name: NodeIndex = @fromBackingInt(@intCast(extras[node.data.extra]));
    if (name.isNone()) return false;
    const flags = extras[node.data.extra + 3];
    return flags & (ast_mod.FunctionFlags.is_async | ast_mod.FunctionFlags.is_generator) == 0;
}

/// `function f() {}` -> `let f = function() {};` (name inferred from the binding).
fn emitLoweredBlockFunction(self: anytype, idx: NodeIndex) !void {
    try self.write("let ");
    try emitLoweredFunctionValue(self, idx);
    try self.writeByte(';');
}

fn emitLoweredFunctionValue(self: anytype, idx: NodeIndex) !void {
    try self.emitNode(functionName(self, idx));
    try self.write(if (self.options.minify_whitespace) "=" else " = ");
    self.suppress_next_function_name = true;
    try self.emitNode(idx);
}

fn functionName(self: anytype, idx: NodeIndex) NodeIndex {
    return self.ast.readExtraNode(self.ast.getNode(idx).data.extra, ast_mod.FunctionExtra.name);
}

/// --keep-names: function declarations exist from the start of their
/// statement list, so their names are restored there (keep_names.zig).
pub fn emitHoistedFunctionNames(self: anytype, indices: []const u32, leading_newline: bool) !bool {
    var emitted = false;
    for (indices) |raw| {
        if (isElidedStmt(self, @fromBackingInt(@intCast(raw)))) continue;
        const target = keep_names.hoistedFunctionName(self, raw) orelse continue;
        if (leading_newline or emitted) try writeNewline(self);
        try writeIndent(self);
        try keep_names.emitNameStatement(self, target.name, target.original);
        emitted = true;
    }
    return emitted;
}

pub fn emitBracedList(self: anytype, node: Node) !void {
    if (!self.options.minify_whitespace and self.buf.items.len > 0) {
        const last = self.buf.items[self.buf.items.len - 1];
        if (last != ' ' and last != '\n' and last != '\t') {
            try self.writeByte(' ');
        }
    }
    try self.writeByte('{');
    const list = node.data.list;
    const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
    const is_function_body = self.next_block_is_function_body;
    self.next_block_is_function_body = false;
    const lower_functions = node.tag == .block_statement and !is_function_body and
        self.options.lower_strict_block_functions;
    const static_name = if (node.tag == .class_body) self.pending_class_static_name else null;
    self.pending_class_static_name = null;
    if (static_name) |original| {
        self.indent_level += 1;
        try writeNewline(self);
        try writeIndent(self);
        try keep_names.emitStaticNameBlock(self, original);
        self.indent_level -= 1;
        if (indices.len == 0) {
            try writeNewline(self);
            try writeIndent(self);
        }
    }
    if (indices.len > 0) {
        self.indent_level += 1;
        // Block function declarations are initialized when the block is
        // entered, so their lowered `let` bindings go first.
        if (lower_functions) {
            for (indices) |raw| {
                const idx: NodeIndex = @fromBackingInt(@intCast(raw));
                if (!isLowerableBlockFunction(self, idx) or isElidedStmt(self, idx)) continue;
                try writeNewline(self);
                try writeIndent(self);
                try emitLoweredBlockFunction(self, idx);
            }
        }
        var names_emitted = !self.options.keep_names;
        var i: usize = 0;
        while (i < indices.len) : (i += 1) {
            const idx: NodeIndex = @fromBackingInt(@intCast(indices[i]));
            if (isElidedStmt(self, idx)) continue;
            if (!names_emitted and self.ast.getNode(idx).tag != .directive) {
                _ = try emitHoistedFunctionNames(self, indices, true);
                names_emitted = true;
            }
            if (lower_functions and isLowerableBlockFunction(self, idx)) continue;
            try writeNewline(self);
            try writeIndent(self);
            // #3110: `if(c)return A;` 바로 다음 형제가 `return B;` 면 `return c?A:B;` 로 합침.
            if (self.options.minify_syntax) {
                if (try tryEmitReturnFallthrough(self, indices, i)) |consumed_j| {
                    i = consumed_j; // loop 의 `: (i += 1)` 가 소비된 `return B;` 슬롯을 지나감
                    continue;
                }
                // A function body discards statement completion values. Elsewhere
                // a script (including direct eval) can observe its last value.
                if (is_function_body and self.options.minify_whitespace and try emitShortFunctionIf(self, self.ast.getNode(idx))) continue;
            }
            try self.emitNode(idx);
        }
        // 마지막 statement 뒤, `}` 앞에 남은 주석 (#4468 의 비어-있지-않은 블록 짝).
        // 주석은 statement 앞에서 flush 되므로 마지막 statement 뒤의 주석은 flush
        // 지점이 없어 프로그램 끝까지 밀려 나간다 — 함수 본문 안에 쓴 주석이 함수
        // *밖* 으로 나가는 게 그 증상이다. swc·babel·oxc 는 전부 제자리에 둔다.
        if (blockHasPendingCommentBefore(self, node.span.end)) {
            try writeNewline(self);
            try writeIndent(self);
            try emitComments(self, node.span.end);
            trimTrailingBlankForBlockClose(self);
        }
        self.indent_level -= 1;
    } else if (blockHasPendingCommentBefore(self, node.span.end)) {
        // 빈 블록 안의 주석 (#4468).
        //
        // 주석은 statement 앞에서 flush 되는데, 문장이 하나도 없는 블록에는 flush
        // 지점이 없다. 그래서 `function f() { /* todo */ }` 의 주석이 함수 *밖*
        // 으로 밀려 나갔다 (빈 if 블록, 빈 static block 도 동일).
        //
        // 블록 span 안에 남아 있는 주석을 여기서 소비해 제자리에 남긴다.
        self.indent_level += 1;
        try writeNewline(self);
        try writeIndent(self);
        try emitComments(self, node.span.end);
        self.indent_level -= 1;
        // emitComments 는 각 주석 뒤에 newline + indent 를 남긴다. 아래 공통
        // writeNewline/writeIndent 가 빈 줄을 덧붙이지 않도록 그 꼬리를 되감는다.
        trimTrailingBlankForBlockClose(self);
    }
    if (lastNonElidedStmt(self, indices)) |last_stmt| {
        if (!stmtNeedsTrailingSemicolonBeforeBlockClose(self, last_stmt)) {
            trimTrailingSemicolonBeforeMinifyBoundary(self);
        }
    }
    try writeNewline(self);
    try writeIndent(self);
    try self.writeByte('}');
}

pub fn emitExpressionStatement(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    // statement-start 마킹: operand 의 첫 토큰이 `{`(object)·`function`·`class`·
    // destructuring `{` 면 expression emitter 가 괄호로 감싸 block/선언문 오파싱을
    // 막는다 (esbuild printStmt SExpr: `p.stmtStart = len(p.js)`). 출력 직전 위치를
    // 마킹하므로, 그 사이 아무것도 안 쓴 expression 만 매치된다.
    self.stmt_start = self.buf.items.len;
    try self.emitNode(node.data.unary.operand);
    try self.writeByte(';');
}

pub fn emitReturn(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    try self.write("return");
    if (!node.data.unary.operand.isNone()) {
        try writeKeywordOperandSeparator(self, node.data.unary.operand);
        try emitNoLineTerminatorOperand(self, node.data.unary.operand, .lowest);
    }
    try self.writeByte(';');
}

pub fn emitThrow(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    try self.write("throw");
    try writeKeywordOperandSeparator(self, node.data.unary.operand);
    try emitNoLineTerminatorOperand(self, node.data.unary.operand, .lowest);
    try self.writeByte(';');
}

/// `return`/`throw` 같은 keyword 와 *expression operand* 사이의 separator 를 emit.
/// minify_whitespace 시 operand 가 *non-identifier-start* (paren/string/array/object/
/// template/unary punctuator `!`/`~`/`-`/`+`) 면 공백 생략 — `return!1` / `return(x)` /
/// `return"a"` / `return[1]` / `return{x:1}`. 그 외 (identifier/keyword unary
/// `void`/`typeof`/`delete`/`await`/`yield`/`new`/`function`/`class`) 는 공백 필수.
/// esbuild/rolldown/rspack 동일 정책.
fn writeKeywordOperandSeparator(self: anytype, operand: ast_mod.NodeIndex) !void {
    if (self.options.minify_whitespace and !operandStartsIdentifierLike(self, operand)) return;
    try self.writeByte(' ');
}

fn operandStartsIdentifierLike(self: anytype, idx: ast_mod.NodeIndex) bool {
    return operandStartsIdentifierLikeDepth(self, idx, 0);
}

/// expression 의 *leftmost token* 이 identifier-like (alphanumeric/keyword) 인지 검사.
/// binary/logical/assignment/conditional/sequence/member 는 left/object 로 재귀 — 출력
/// 시작 토큰이 leftmost 자식의 시작 토큰과 같으므로. depth 가드는 기형 AST 안전망.
fn operandStartsIdentifierLikeDepth(self: anytype, idx: ast_mod.NodeIndex, depth: u32) bool {
    if (depth >= 32) return true;
    if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return true;
    const n = self.ast.getNode(idx);
    if (@import("expressions.zig").foldedOutput(self, n)) |selected| {
        return switch (selected) {
            .boolean => true,
            .value => false, // the shared value carrier starts with `(`
        };
    }
    // TS/Flow type cast 래퍼(`x as T`/`<T>x`)는 strip 후 안쪽이 시작 토큰 → 따라간다.
    if (ast_mod.Node.Tag.isTransparentTypeWrapper(n.tag)) {
        return operandStartsIdentifierLikeDepth(self, n.data.unary.operand, depth + 1);
    }
    return switch (n.tag) {
        // transparent wrapper(paren/chain)는 codegen 이 `(` 미출력 → 안쪽 operand 의 시작
        // 토큰이 출력 시작 토큰 (#4042 emitParen 투명화). 따라간다.
        .parenthesized_expression, .chain_expression => operandStartsIdentifierLikeDepth(self, n.data.unary.operand, depth + 1),
        // S3 + S3b: string / template / array / object 는 punctuator(`"`/`` ` ``/`[`/`{`)
        // 로 시작 → identifier-like 아님. esbuild/rolldown/rspack 동일 정책.
        .string_literal,
        .template_literal,
        .array_expression,
        .object_expression,
        => false,
        // `return /x/.test(a)` → `return/x/.test(a)` 는 `/x/` 가 division 으로
        // 오토큰화 가능 — minify_sourcemap ASI-sensitive boundary 회귀 가드 (#1577).
        .regexp_literal => true,
        // `new Foo()` 출력 시작은 `new ` 키워드 → identifier-like.
        .new_expression => true,
        // unary `!`/`~`/`-`/`+` start with punctuator. `void`/`typeof`/`delete`/`await`/
        // `yield` 같은 keyword unary 는 identifier-like.
        .unary_expression => switch (@import("expressions.zig").unaryOpKind(self, n.data.extra) orelse return true) {
            .bang, .tilde, .minus, .plus => false,
            else => true,
        },
        // prefix `++x`/`--x` 는 punctuator 시작, postfix `x++` 는 identifier 시작.
        .update_expression => blk: {
            const extras = self.ast.extra_data.items;
            if (n.data.extra + 1 >= extras.len) break :blk true;
            break :blk ast_mod.UnaryFlags.isPostfix(extras[n.data.extra + 1]);
        },
        // leftmost 자식으로 따라가기 (출력 시작 토큰 = leftmost child 의 시작).
        .binary_expression, .logical_expression, .assignment_expression => operandStartsIdentifierLikeDepth(self, n.data.binary.left, depth + 1),
        .conditional_expression => operandStartsIdentifierLikeDepth(self, n.data.ternary.a, depth + 1),
        .static_member_expression, .computed_member_expression, .private_field_expression => blk: {
            const ex = n.data.extra;
            if (ex >= self.ast.extra_data.items.len) break :blk true;
            const obj_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[ex]));
            break :blk operandStartsIdentifierLikeDepth(self, obj_idx, depth + 1);
        },
        .call_expression => blk: {
            const ex = n.data.extra;
            if (ex >= self.ast.extra_data.items.len) break :blk true;
            const callee_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[ex]));
            break :blk operandStartsIdentifierLikeDepth(self, callee_idx, depth + 1);
        },
        .sequence_expression => blk: {
            const list = n.data.list;
            if (list.len == 0) break :blk true;
            const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
            break :blk operandStartsIdentifierLikeDepth(self, @fromBackingInt(@intCast(indices[0])), depth + 1);
        },
        else => true,
    };
}

/// `return` / `throw` 처럼 ECMAScript `NoLineTerminator` restriction 이 있는
/// keyword 직후의 operand 를 emit. operand 의 leading comments 를 newline 없이
/// inline (space-separated) 으로 미리 소비한다 — `emitNode` 가 호출되면 안에서
/// `emitComments` 가 newline + indent 를 끼우는데, 그게 keyword 직후에 오면
/// `return` 은 ASI 로 종료 (`return;`), `throw` 는 syntax error 가 된다.
/// `/* @__PURE__ */ jsxs(...)` 같은 leading annotation 이 흔한 회귀 케이스.
///
/// 주석 소비 기준점은 **transparent wrapper 를 벗긴 실제 첫 토큰**의 위치다. paren 이
/// 투명해진(#4042) 뒤로 `return ( /* c */ g() )` 의 첫 출력 토큰은 `g` 인데, 래퍼(`(`)의
/// span 으로 flush 하면 괄호 *안* 주석이 안 걸린다 → 나중에 emitExpr 의 emitComments 가
/// newline + indent 와 함께 출력 → `return` 은 ASI 로 끝나 undefined 반환(silent),
/// `throw` 는 `Illegal newline after throw`. 안쪽 노드 위치로 flush 하면 바깥 주석까지
/// 함께 소비된다(위치가 더 뒤이므로).
/// 출력에서 **가장 먼저 나오는 토큰**의 소스 위치.
///
/// `skipWrappers` 는 paren/chain/type-wrapper 만 벗기므로 `return ( /* c */ x ).y` 처럼
/// 괄호가 **멤버 접근의 대상**이면 span 시작이 `(` 가 되어 그 안쪽 주석을 못 본다. 그러면
/// 주석이 나중에 개행과 함께 나가 `return` 이 ASI 로 끝난다(조용히 undefined 반환).
/// `operandStartsIdentifierLikeDepth` 와 **같은 하강**을 쓴다 — 두 술어가 어긋나면
/// "출력 시작 토큰" 의 정의가 갈린다.
fn leftmostTokenStartDepth(self: anytype, idx: NodeIndex, depth: u32) ?u32 {
    if (depth > 32 or idx.isNone()) return null;
    if (@backingInt(idx) >= self.ast.nodes.items.len) return null;
    const n = self.ast.getNode(idx);
    if (ast_mod.Node.Tag.isTransparentTypeWrapper(n.tag)) {
        return leftmostTokenStartDepth(self, n.data.unary.operand, depth + 1);
    }
    const child: ?NodeIndex = switch (n.tag) {
        .parenthesized_expression, .chain_expression => n.data.unary.operand,
        .binary_expression, .logical_expression, .assignment_expression => n.data.binary.left,
        .conditional_expression => n.data.ternary.a,
        .static_member_expression,
        .computed_member_expression,
        .private_field_expression,
        .call_expression,
        => blk: {
            const ex = n.data.extra;
            if (ex >= self.ast.extra_data.items.len) break :blk null;
            break :blk @as(NodeIndex, @fromBackingInt(@intCast(self.ast.extra_data.items[ex])));
        },
        .sequence_expression => blk: {
            const list = n.data.list;
            if (list.len == 0) break :blk null;
            break :blk @as(NodeIndex, @fromBackingInt(@intCast(self.ast.extra_data.items[list.start])));
        },
        else => null,
    };
    if (child) |c| {
        if (leftmostTokenStartDepth(self, c, depth + 1)) |p| return p;
    }
    const has_real_span = n.span.start != n.span.end and
        (n.span.start & ast_mod.Ast.STRING_TABLE_BIT) == 0;
    return if (has_real_span) n.span.start else null;
}

pub fn emitNoLineTerminatorOperand(self: anytype, operand: NodeIndex, level: Level) !void {
    if (operand.isNone()) return;
    if (leftmostTokenStartDepth(self, operand, 0)) |leftmost_start| {
        // 줄 주석은 인라인으로 붙일 수 없다 — 뒤가 전부 주석에 먹힌다. 여러 줄 주석은
        // `return` 문을 그 자리에서 끝낸다. 괄호로 감싸면
        // 줄바꿈이 안전해져 주석도 살고 ASI 도 안 끊긴다 (swc / babel 과 동형).
        if (hasPendingLineBreak(self, leftmost_start)) {
            try self.writeByte('(');
            try emitComments(self, leftmost_start);
            try self.emitExpr(operand, .lowest, .{});
            try self.writeByte(')');
            return;
        }
        try emitLeadingCommentsInline(self, leftmost_start);
    }
    try self.emitExpr(operand, level, .{});
}

/// `pos` 까지의 미소비 leading 주석이 줄을 바꾸는지. 줄 주석(`//`)과 여러 줄에 걸친 블록 주석이다.
fn hasPendingLineBreak(self: anytype, pos: u32) bool {
    var i = self.next_comment_idx;
    while (i < self.comments.len) : (i += 1) {
        const c = self.comments[i];
        if (c.start > pos) break;
        if (!isKeptComment(self, c)) continue;
        const src = self.ast.source[c.start..c.end];
        if (isLineComment(src) or std.mem.indexOfAny(u8, src, "\r\n") != null) return true;
    }
    return false;
}

/// `emitNoLineTerminatorOperand` 의 leading-comment 소비 — `emitComments` 와
/// 동일하나 줄바꿈 대신 space 로 구분한다.
fn emitLeadingCommentsInline(self: anytype, pos: u32) !void {
    while (self.next_comment_idx < self.comments.len) {
        const comment = self.comments[self.next_comment_idx];
        if (comment.start > pos) break;
        if (!isKeptComment(self, comment)) {
            self.next_comment_idx += 1;
            continue;
        }
        const src = self.ast.source[comment.start..comment.end];
        try self.write(src);
        // 줄 주석이 여기까지 오면 뒤가 전부 먹힌다 — 호출부가 괄호 경로로 보내므로
        // 정상 흐름에선 도달하지 않지만, 도달하면 개행으로 끊어 깨진 출력을 막는다.
        if (isLineComment(src)) try self.write(self.options.newline) else try self.writeByte(' ');
        self.next_comment_idx += 1;
    }
}

pub fn emitIf(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    const t = node.data.ternary;
    // 상수 조건 DCE: if (false) → else만 출력, if (true) → then만 출력
    if (evalBooleanCondition(self, t.a)) |known| {
        const kept = if (known) t.b else t.c;
        const dropped = if (known) t.c else t.b;
        if (isFunctionDeclarationNode(self, kept) or declaresHoistedFunction(self, dropped)) return emitIfVerbatim(self, t);
        // `var` 는 실행되지 않는 분기에 있어도 함수 전체에 선언되므로 이름만 남긴다.
        var hoisted = try ast_walk.hoistedNames(self.allocator, self.ast, dropped);
        defer hoisted.deinit();
        try bindings_emit.keepUndeclaredNames(self, &hoisted);
        if (hoisted.variables.items.len == 0) {
            if (!kept.isNone()) try emitStatementBody(self, kept);
            return;
        }
        if (kept.isNone() or isElidedAlternate(self, kept)) return bindings_emit.emitBareVar(self, hoisted.variables.items);
        // 문장 하나만 올 수 있는 자리일 수 있어 `if` 로 묶어 둔다.
        try self.write(if (self.options.minify_whitespace) "if(" else "if (");
        try self.emitNode(t.a);
        try self.writeByte(')');
        try writeSpace(self);
        if (known) {
            // 안쪽 `if` 가 바깥 `else` 를 가져가지 않게 한다.
            const braces = self.ast.getNode(kept).tag != .block_statement;
            if (braces) try self.writeByte('{');
            try self.emitNode(kept);
            if (braces) try self.writeByte('}');
            try self.write(if (self.options.minify_whitespace) "else " else " else ");
            try bindings_emit.emitBareVar(self, hoisted.variables.items);
        } else {
            try bindings_emit.emitBareVar(self, hoisted.variables.items);
            try self.write(if (self.options.minify_whitespace) "else " else " else ");
            try self.emitNode(kept);
        }
        return;
    }
    try emitIfVerbatim(self, t);
}

/// Outside strict code a function declared in a block is also a `var` of the enclosing function.
fn declaresHoistedFunction(self: anytype, statement: NodeIndex) bool {
    var hoisted = ast_walk.hoistedNames(self.allocator, self.ast, statement) catch return true;
    defer hoisted.deinit();
    for (hoisted.functions.items) |name| {
        const sid = self.sourceSymbolId(name) orelse continue;
        if (sid >= self.options.semantic_symbols.len) continue;
        const alias = self.options.semantic_symbols[sid].annex_b_alias;
        if (!alias.variable.isNone() and alias.state == .native) return true;
    }
    return false;
}

/// Dropping `statement` would lose a declaration that hoists out of it.
fn declaresHoistedName(self: anytype, statement: NodeIndex) bool {
    var hoisted = ast_walk.hoistedNames(self.allocator, self.ast, statement) catch return true;
    defer hoisted.deinit();
    bindings_emit.keepUndeclaredNames(self, &hoisted) catch return true;
    return hoisted.variables.items.len != 0 or declaresHoistedFunction(self, statement);
}

/// #3095: `cond` 가 `?:` test(= ShortCircuitExpression 또는 그보다 tight) 자리에 그대로
/// 올 수 있는 노드 tag 인지 — 폴딩 **적격성** whitelist. assignment / sequence / yield /
/// arrow / conditional 등 `?:` 보다 느슨한 것은 괄호가 필요해 이득이 없으므로 거부(폴딩 skip).
///
/// 주의 — 이건 *괄호 안전성* 게이트가 아니다. 안전성은 폴딩된 피연산자를 실제 자리의
/// precedence level 로 emit 해 `exprNeedsParens` 가 담당한다 (#4481). paren 노드가 투명해진
/// (#4042) 뒤로는 `.parenthesized_expression` 이 여기 있어도 안쪽 노드가 그대로 노출되므로,
/// tag whitelist 만으로 안전성을 보장하려는 시도는 성립하지 않는다.
fn isSafeTernaryTest(tag: ast_mod.Node.Tag) bool {
    return switch (tag) {
        .identifier_reference,
        .this_expression,
        .static_member_expression,
        .computed_member_expression,
        .private_field_expression,
        .call_expression,
        .new_expression,
        .numeric_literal,
        .string_literal,
        .boolean_literal,
        .null_literal,
        .bigint_literal,
        .regexp_literal,
        .template_literal,
        .tagged_template_expression,
        .parenthesized_expression,
        .unary_expression,
        .update_expression,
        .await_expression,
        .binary_expression,
        .logical_expression,
        => true,
        else => false,
    };
}

/// `idx` 가 `return <expr>;` 이거나 그것 하나만 담은 block 이면 그 expr 의 idx, 아니면 null.
/// `return;` (인자 없음) 은 null.
fn singleReturnArg(self: anytype, idx_in: NodeIndex) ?NodeIndex {
    var idx = idx_in;
    if (idx.isNone()) return null;
    var n = self.ast.getNode(idx);
    if (n.tag == .block_statement) {
        idx = singleNonElidedStmt(self, n) orelse return null;
        n = self.ast.getNode(idx);
    }
    if (n.tag != .return_statement or n.data.unary.operand.isNone()) return null;
    return n.data.unary.operand;
}

/// `if(c){return A}else{...}` 체인 전체가 `return c?A:...` 로 평탄화 가능한지 (pure check).
/// then/else 가 모두 `return <expr>` 이거나 else 가 다시 같은 형태의 if 이고, 모든 cond 가
/// `?:` test 자리에 paren 없이 올 수 있으며, 모든 return arg 가 sequence(comma) 가 아닐 때.
fn canEmitIfReturnChain(self: anytype, t: anytype, depth: u8) bool {
    if (depth >= 32 or t.c.isNone()) return false;
    if (!isSafeTernaryTest(self.ast.getNode(t.a).tag)) return false;
    const a_arg = singleReturnArg(self, t.b) orelse return false;
    if (self.ast.getNode(a_arg).tag == .sequence_expression) return false;
    if (singleReturnArg(self, t.c)) |b_arg| {
        return self.ast.getNode(b_arg).tag != .sequence_expression;
    }
    const else_node = self.ast.getNode(t.c);
    return else_node.tag == .if_statement and canEmitIfReturnChain(self, else_node.data.ternary, depth + 1);
}

/// `canEmitIfReturnChain` 가 통과한 if 체인을 `cond?A:<rest>` 식으로 emit.
/// `is_first` 면 cond 를 `emitNoLineTerminatorOperand` 로 (`return` 직후 ASI 회피).
/// `?:` 는 right-assoc 이라 `a?1:b?2:3` 가 `a?1:(b?2:3)` 로 정확히 파싱됨 — paren 불필요.
fn emitIfReturnChainTail(self: anytype, t: anytype, is_first: bool) !void {
    // test=.conditional / 분기=.yield (esbuild EIf) — `return (m=f())?A:B` 처럼 test 의
    // assignment 괄호를 precedence 가 재유도한다 (#4481).
    if (is_first)
        try emitNoLineTerminatorOperand(self, t.a, .conditional)
    else
        try self.emitExpr(t.a, .conditional, .{});
    try writeSpace(self);
    try self.writeByte('?');
    try writeSpace(self);
    try self.emitExpr(singleReturnArg(self, t.b).?, .yield, .{});
    try writeSpace(self);
    try self.writeByte(':');
    try writeSpace(self);
    if (singleReturnArg(self, t.c)) |b_arg| {
        try self.emitExpr(b_arg, .yield, .{});
    } else {
        // `?:` 는 우결합이라 tail 체인(`a?1:b?2:3`)에 괄호 불필요.
        try emitIfReturnChainTail(self, self.ast.getNode(t.c).data.ternary, false);
    }
}

fn tryEmitIfReturnTernary(self: anytype, t: anytype) !bool {
    if (!self.options.minify_syntax or !canEmitIfReturnChain(self, t, 0)) return false;
    try self.write("return");
    try writeFoldedTestSeparator(self, t.a);
    try emitIfReturnChainTail(self, t, true);
    try self.writeByte(';');
    return true;
}

/// 폴딩된 `return <test>?A:B` 의 `return` 과 test 사이 separator (#4481).
/// test 가 precedence 로 괄호에 감싸이면 출력이 `(` 로 시작해 공백이 불필요하다
/// (`return(m=g())?1:2`). writeKeywordOperandSeparator 는 AST 의 leftmost 토큰만 봐서
/// 그 괄호(합성)를 알 수 없으므로 wrap 여부를 직접 물어본다.
fn writeFoldedTestSeparator(self: anytype, test_idx: NodeIndex) !void {
    if (self.options.minify_whitespace) {
        // transparent wrapper(paren) 너머 실제 첫 노드가 wrap 주체다 (#4042).
        const real = call_emit.skipWrappers(self, test_idx, true);
        if (!real.isNone() and @backingInt(real) < self.ast.nodes.items.len) {
            if (self.exprNeedsParens(self.ast.getNode(real), .conditional, .{})) return;
            if (!operandStartsIdentifierLike(self, real)) return;
        }
    }
    try self.writeByte(' ');
}

/// statement list 의 `indices[i]` 가 `if(c)return A;` (else 없음/elided) 이고 바로 다음
/// 출력 statement 가 `return B;` 면 `return c?A:B;` 를 emit 하고 소비한 `return B;` 의
/// list 인덱스를 반환. 아니면 null. minify_syntax 전용 (emitBracedList 에서만 호출).
/// `c` 가 paren 없이 `?:` test 자리에 올 수 있고, A/B 가 sequence(comma) / void 가 아닐 때만.
fn tryEmitReturnFallthrough(self: anytype, indices: []const u32, i: usize) !?usize {
    const if_node = self.ast.getNode(@fromBackingInt(@intCast(indices[i])));
    if (if_node.tag != .if_statement) return null;
    const t = if_node.data.ternary;
    const has_else = !t.c.isNone() and !isElidedAlternate(self, t.c);
    if (has_else and (!self.options.minify_whitespace or !canEmitTernaryBranch(self, t.c))) return null;
    if (evalBooleanCondition(self, t.a) != null) return null; // 상수 조건은 DCE 가 처리 (더 작음)
    if (!isSafeTernaryTest(self.ast.getNode(t.a).tag)) return null;
    const a_arg = singleReturnArg(self, t.b) orelse return null;
    if (self.ast.getNode(a_arg).tag == .sequence_expression) return null;
    var j = i + 1;
    while (j < indices.len and isElidedStmt(self, @fromBackingInt(@intCast(indices[j])))) : (j += 1) {}
    if (j >= indices.len) return null;
    const next = self.ast.getNode(@fromBackingInt(@intCast(indices[j])));
    if (next.tag != .return_statement or next.data.unary.operand.isNone()) return null;
    const b_arg = next.data.unary.operand;
    if (self.ast.getNode(b_arg).tag == .sequence_expression) return null;
    try self.write("return");
    try writeFoldedTestSeparator(self, t.a);
    // `return` 직후 cond — leading comment ASI 회피 + test level(.conditional).
    try emitNoLineTerminatorOperand(self, t.a, .conditional);
    try writeSpace(self);
    try self.writeByte('?');
    try writeSpace(self);
    try self.emitExpr(a_arg, .yield, .{});
    try writeSpace(self);
    try self.writeByte(':');
    try writeSpace(self);
    // if (c) return a; else effect(); return b;
    // The effect belongs exclusively to the false arm.
    if (has_else) {
        try self.writeByte('(');
        if (singleExprStmt(self, t.c)) |value| try self.emitExpr(value, .yield, .{}) else try emitMultiExprBlockSeqInner(self, t.c);
        try self.writeByte(',');
    }
    try self.emitExpr(b_arg, .yield, .{});
    if (has_else) try self.writeByte(')');
    try self.writeByte(';');
    return j;
}

/// `idx` 가 `<expr>;` (expression statement) 이거나 그것 하나만 담은 block 이면 그 expr 의 idx,
/// 아니면 null.
fn singleExprStmt(self: anytype, idx_in: NodeIndex) ?NodeIndex {
    var idx = idx_in;
    if (idx.isNone()) return null;
    var n = self.ast.getNode(idx);
    if (n.tag == .block_statement) {
        idx = singleNonElidedStmt(self, n) orelse return null;
        n = self.ast.getNode(idx);
    }
    if (n.tag != .expression_statement) return null;
    return n.data.unary.operand;
}

/// `&&` 의 좌/우 피연산자로 괄호 없이 올 수 있는 노드 tag 인지 — `?:` test whitelist 에서
/// `logical_expression` 만 추가로 제외 (`||`/`??` 가 `&&` 보다 느슨해 `(a||b)&&c` paren 필요;
/// `a&&b` 는 valid 지만 op 검사 회피 위해 통째로 제외 — 보수적).
/// `isSafeTernaryTest` 와 마찬가지로 적격성 판단이며, 괄호 안전성은 precedence 가 담당한다.
fn isSafeAndOperand(tag: ast_mod.Node.Tag) bool {
    return isSafeTernaryTest(tag) and tag != .logical_expression;
}

/// These substitutions need a statement list. Removing an `else` in
/// a single-statement context can change which outer `if` owns the branch.
fn emitShortFunctionIf(self: anytype, node: Node) !bool {
    if (node.tag != .if_statement) return false;
    const t = node.data.ternary;
    if (evalBooleanCondition(self, t.a) != null) return false;
    if (!t.c.isNone()) {
        if (singleReturnArg(self, t.b) == null or !canEmitTernaryBranch(self, t.c)) return false;
        try self.addSourceMapping(node.span);
        var guard = t;
        guard.c = .none;
        try emitIfVerbatim(self, guard);
        try emitStatementBody(self, t.c);
        return true;
    }
    const test_node = self.ast.getNode(t.a);
    const body_node = self.ast.getNode(t.b);
    const statement = if (body_node.tag == .block_statement) singleNonElidedStmt(self, body_node) else t.b;
    const nested = if (statement) |idx| self.ast.getNode(idx).tag == .if_statement else false;
    var test_idx = t.a;
    var body = t.b;
    var second: NodeIndex = .none;
    if (nested) {
        // if (a) { if (b) effect(); }
        const inner = self.ast.getNode(statement.?).data.ternary;
        if (!inner.c.isNone() or !isSafeAndOperand(self.ast.getNode(inner.a).tag)) return false;
        second = inner.a;
        body = inner.b;
    } else {
        // if (!a) effect();
        if (test_node.tag != .unary_expression) return false;
        const op: Kind = @fromBackingInt(@intCast(@as(u8, @truncate(self.ast.readExtra(test_node.data.extra, 1)))));
        if (op != .bang) return false;
        test_idx = self.ast.readExtraNode(test_node.data.extra, 0);
    }
    if (!isSafeAndOperand(self.ast.getNode(test_idx).tag) or startsWithLetIdentifier(self, test_idx)) return false;
    const single = singleExprStmt(self, body);
    if (single) |expr| {
        const tag = self.ast.getNode(expr).tag;
        if (!isSafeAndOperand(tag) and tag != .assignment_expression) return false;
    } else if (!canEmitMultiExprBlockAsSequence(self, body)) return false;

    try self.addSourceMapping(node.span);
    markFoldedStmtStart(self);
    const level: Level = if (nested) .logical_and else .logical_or;
    try self.emitExpr(test_idx, level.lower(), .{});
    if (nested) {
        try self.write("&&");
        try self.emitExpr(second, .logical_and, .{});
    }
    try self.write(if (nested) "&&" else "||");
    if (single) |expr| try self.emitExpr(expr, level, .{}) else try emitTernaryBranch(self, body);
    try self.writeByte(';');
    return true;
}

/// `if(c){a()}else{b()}` → `c?a():b();`, `if(c){a()}` (else 없음/elided) → `c&&a();`.
/// minify_syntax 전용. 양쪽 본문이 단일 expression statement 이고 paren-safety 충족 시만.
fn tryEmitIfExprStatement(self: anytype, t: anytype) !bool {
    if (!self.options.minify_syntax) return false;
    const has_else = !t.c.isNone() and !isElidedAlternate(self, t.c);
    if (!has_else) {
        // `if(c)a();` → `c&&a();`
        const then_expr = singleExprStmt(self, t.b) orelse return false;
        if (!isSafeAndOperand(self.ast.getNode(t.a).tag)) return false;
        if (!isSafeAndOperand(self.ast.getNode(then_expr).tag)) return false;
        if (startsWithLetIdentifier(self, t.a)) return false;
        markFoldedStmtStart(self);
        // `&&` 는 좌결합 → left=.logical_and.lower(), right=.logical_and (esbuild
        // binaryExprVisitor). 이 level 로 내려야 `c&&({a}=o)` 처럼 assignment/sequence
        // 피연산자의 필수 괄호를 exprNeedsParens 가 재유도한다 (#4481).
        try self.emitExpr(t.a, Level.logical_and.lower(), .{});
        try writeSpace(self);
        try self.write("&&");
        try writeSpace(self);
        try self.emitExpr(then_expr, .logical_and, .{});
        try self.writeByte(';');
        return true;
    }
    // `if(c){A}else{B}` → `c?A:B;`. A/B 는 single expr statement 또는 multi-expr
    // block (comma sequence) — 둘 다 ternary branch 로 paren-safe emit (S6).
    if (!isSafeTernaryTest(self.ast.getNode(t.a).tag)) return false;
    if (!canEmitTernaryBranch(self, t.b)) return false;
    if (!canEmitTernaryBranch(self, t.c)) return false;
    if (startsWithLetIdentifier(self, t.a)) return false;
    markFoldedStmtStart(self);
    try self.emitExpr(t.a, .conditional, .{}); // esbuild EIf: test=.conditional
    try writeSpace(self);
    try self.writeByte('?');
    try writeSpace(self);
    try emitTernaryBranch(self, t.b);
    try writeSpace(self);
    try self.writeByte(':');
    try writeSpace(self);
    try emitTernaryBranch(self, t.c);
    try self.writeByte(';');
    return true;
}

/// `if` → `&&`/`?:` 폴딩은 조건식을 **statement 선두**로 끌어올린다 (`if(c)` 의 `if(` 가
/// 사라지므로). emitExpressionStatement(`stmt_start` 마킹)와 동일한 조건을 만들어 줘야
/// 선두 `{`/`function`/`class` 가 block·선언문으로 오파싱되는 것을 막는 괄호가 붙는다 —
/// 마킹이 없으면 `if({}.x)h()` → `{}.x&&h()` (SyntaxError). (#4472 comma-fold 와 같은 처방.)
fn markFoldedStmtStart(self: anytype) void {
    self.stmt_start = self.buf.items.len;
}

/// 폴딩된 조건식의 **첫 토큰**이 식별자 `let` 인지 (sloppy mode 의 `var let = [...]`).
///
/// `stmt_start` 마킹으로는 못 막는 statement-start 위험이다 — `let` 은 식별자라
/// `exprNeedsParens` 가 괄호를 못 씌우고(identifier 는 dispatch early-return 이라
/// 중앙 wrap 불가), statement 가 `let [` 로 시작하면 파서가 **lexical 선언**(배열
/// 구조분해)으로 읽는다: `if (let[0]) g();` → `let[0]&&g();` → SyntaxError.
/// 폴딩 자체를 포기하면 `if(` 가 남아 `let` 이 statement 선두가 아니게 되므로 안전하다.
/// (`let` 을 변수명으로 쓰는 코드는 사실상 없고, minify_identifiers 면 rename 되므로
///  과잉 거부 비용은 0 에 가깝다.)
fn startsWithLetIdentifier(self: anytype, idx: NodeIndex) bool {
    var cur = call_emit.skipWrappers(self, idx, true);
    var depth: u8 = 0;
    while (depth < 32) : (depth += 1) {
        if (cur.isNone() or @backingInt(cur) >= self.ast.nodes.items.len) return false;
        const n = self.ast.getNode(cur);
        switch (n.tag) {
            .identifier_reference => return std.mem.eql(u8, self.ast.identifierNameText(n), "let"),
            // 첫 토큰은 leftmost leaf 에서 나온다 — 그 쪽으로 내려간다.
            .static_member_expression, .computed_member_expression => {
                const e = n.data.extra;
                if (!self.ast.hasExtra(e, 1)) return false;
                cur = call_emit.skipWrappers(self, self.ast.readExtraNode(e, 0), true);
            },
            .call_expression, .binary_expression, .logical_expression => {
                const next = if (n.tag == .call_expression) blk: {
                    const e = n.data.extra;
                    if (!self.ast.hasExtra(e, 1)) return false;
                    break :blk self.ast.readExtraNode(e, 0);
                } else n.data.binary.left;
                cur = call_emit.skipWrappers(self, next, true);
            },
            else => return false,
        }
    }
    return false;
}

fn emitIfVerbatim(self: anytype, t: anytype) !void {
    if (try tryEmitIfReturnTernary(self, t)) return;
    if (try tryEmitIfExprStatement(self, t)) return;
    if (self.options.minify_whitespace) try self.write("if(") else try self.write("if (");
    try self.emitNode(t.a);
    try self.writeByte(')');
    try emitStatementBody(self, t.b);
    if (!t.c.isNone()) {
        // else 분기가 DCE 결과 비어 있으면 else 키워드 자체를 생략 (#2967).
        // 변환 전 transformer 가 dead `if` 본문을 `empty_statement` 로 바꿨거나
        // 빈 block 으로 만들면 minify 시 statement 가 사라져 `else }` SyntaxError.
        if (isElidedAlternate(self, t.c)) return;
        if (self.options.minify_whitespace) {
            // else 분기가 `{...}` 로 출력되면 `else{`, 아니면(bare statement 또는
            // single-stmt / multi-expr block unwrap) 키워드 뒤 공백 필수.
            const emits_braces = self.ast.getNode(t.c).tag == .block_statement and
                unwrappedStatementBody(self, t.c) == null and
                !canEmitMultiExprBlockAsSequence(self, t.c);
            try self.write(if (emits_braces) "else" else "else ");
        } else {
            try self.write(" else ");
        }
        try emitStatementBody(self, t.c);
    }
}

fn isFunctionDeclarationNode(self: anytype, node_idx: NodeIndex) bool {
    if (node_idx.isNone() or @backingInt(node_idx) >= self.ast.nodes.items.len) return false;
    return self.ast.getNode(node_idx).tag == .function_declaration;
}

/// else 분기가 출력 후 빈 statement 가 되는지 검사 (#2967):
///   - `empty_statement` (transformer 가 dead `if` 를 변환한 결과)
///   - dead `if (false)` 체인
///   - 모든 element 가 elided 인 block
/// 셋 다 minify 시 `else }` SyntaxError 를 만들므로 else 키워드 자체를 elide.
fn isElidedAlternate(self: anytype, node_idx: NodeIndex) bool {
    return isElidedAlternateDepth(self, node_idx, 0);
}

fn isElidedAlternateDepth(self: anytype, node_idx: NodeIndex, depth: u32) bool {
    if (depth >= 128) return false;
    if (node_idx.isNone() or @backingInt(node_idx) >= self.ast.nodes.items.len) return false;
    const n = self.ast.getNode(node_idx);
    switch (n.tag) {
        .empty_statement => return true,
        .if_statement => return isDeadIfNodeDepth(self, node_idx, depth + 1),
        .block_statement => {
            const list = n.data.list;
            const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
            for (indices) |raw| {
                const idx: NodeIndex = @fromBackingInt(@intCast(raw));
                if (!isElidedAlternateDepth(self, idx, depth + 1)) return false;
            }
            return true;
        },
        else => return false,
    }
}

/// else 분기의 if_statement가 상수 조건 DCE로 아무것도 출력하지 않는지 재귀 확인.
/// `else if (false) { ... }` → dead, `else if (false) { ... } else if (false) { ... }` → dead
fn isDeadIfNode(self: anytype, node_idx: NodeIndex) bool {
    return isDeadIfNodeDepth(self, node_idx, 0);
}

fn isDeadIfNodeDepth(self: anytype, node_idx: NodeIndex, depth: u32) bool {
    if (depth >= 128) return false;
    if (node_idx.isNone() or @backingInt(node_idx) >= self.ast.nodes.items.len) return false;
    const n = self.ast.getNode(node_idx);
    if (n.tag != .if_statement) return false;
    const t = n.data.ternary;
    const known = evalBooleanCondition(self, t.a) orelse return false;
    if (known or declaresHoistedName(self, t.b)) return false;
    if (t.c.isNone()) return true;
    return isDeadIfNodeDepth(self, t.c, depth + 1);
}

/// 조건 노드가 컴파일 타임 boolean으로 확정되면 값을 반환한다.
pub fn evalBooleanCondition(self: anytype, cond_idx: NodeIndex) ?bool {
    return evalBooleanConditionDepth(self, cond_idx, 0);
}

fn evalBooleanConditionDepth(self: anytype, cond_idx: NodeIndex, depth: u8) ?bool {
    if (depth >= 8) return null;
    if (cond_idx.isNone() or @backingInt(cond_idx) >= self.ast.nodes.items.len) return null;
    const cond = self.ast.getNode(cond_idx);
    return switch (cond.tag) {
        .boolean_literal => {
            const text = self.ast.getText(cond.span);
            return std.mem.eql(u8, text, "true");
        },
        .identifier_reference => {
            const text = self.ast.getText(cond.span);
            if (std.mem.eql(u8, text, "true")) return true;
            if (std.mem.eql(u8, text, "false")) return false;
            const meta = self.options.linking_metadata orelse return null;
            const sym_id = self.resolveSymbolId(cond_idx, meta) orelse return null;
            const cv = meta.const_values.get(sym_id) orelse return null;
            return switch (cv.kind) {
                .true_ => true,
                .false_ => false,
                .number => (ast_mod.parseNumericText(cv.number_text) orelse return null) != 0,
                else => null,
            };
        },
        .null_literal => false,
        .numeric_literal => {
            const text = self.ast.getText(cond.span);
            const n = ast_mod.parseNumericText(text) orelse return null;
            return n != 0;
        },
        .logical_expression => {
            const left = evalBooleanConditionDepth(self, cond.data.binary.left, depth + 1) orelse return null;
            const log_op: Kind = @fromBackingInt(@intCast(cond.data.binary.flags));
            if (log_op == .amp2 and !left) return false;
            if (log_op == .pipe2 and left) return true;
            return null;
        },
        .parenthesized_expression => {
            return evalBooleanConditionDepth(self, cond.data.unary.operand, depth + 1);
        },
        .unary_expression => {
            // unary_expression은 extra 저장: extra_data[e] = operand, extra_data[e+1] = operator
            const e = cond.data.extra;
            const extras = self.ast.extra_data.items;
            if (e + 1 >= extras.len) return null;
            const operand_idx: NodeIndex = @fromBackingInt(@intCast(extras[e]));
            const op: Kind = @fromBackingInt(@intCast(@as(u8, @truncate(extras[e + 1]))));
            if (op == .bang) {
                if (evalBooleanConditionDepth(self, operand_idx, depth + 1)) |v| return !v;
            }
            return if (self.ast.isVoidLiteral(cond)) false else null;
        },
        .binary_expression => {
            // string-literal 양쪽 비교만 처리 (#2967): define 으로
            // `process.env.NODE_ENV !== "production"` 이 `"production" !== "production"`
            // 으로 inline 된 후 isDeadIfNode 가 dead branch 를 잡을 수 있도록.
            // 다른 binary op (number, identifier 등) 는 부수효과/런타임 의존이라 evaluate
            // 안 함 — esbuild 도 동일하게 string equality 만 안전 평가.
            const op: Kind = @fromBackingInt(@intCast(cond.data.binary.flags));
            //   eq2 = `==`, eq3 = `===`, neq = `!=`, neq2 = `!==`
            if (op != .eq2 and op != .eq3 and op != .neq and op != .neq2) return null;
            const left = self.ast.getNode(cond.data.binary.left);
            const right = self.ast.getNode(cond.data.binary.right);
            if (left.tag != .string_literal or right.tag != .string_literal) return null;
            const lt_raw = self.ast.getText(left.span);
            const rt_raw = self.ast.getText(right.span);
            const eq = stringLiteralValuesEqual(self.allocator, lt_raw, rt_raw) orelse return null;
            return switch (op) {
                .eq2, .eq3 => eq,
                .neq, .neq2 => !eq,
                else => unreachable,
            };
        },
        else => null,
    };
}

/// string_literal span 은 quote 포함이다. Raw body 비교는 `"Ā"` 와 `"\u0100"`을
/// 다르게 보므로 JS 문자열 값으로 디코드한 뒤 비교한다.
fn stringLiteralValuesEqual(allocator: std.mem.Allocator, left_raw: []const u8, right_raw: []const u8) ?bool {
    const left = string_escape.decodeJsStringLiteral(allocator, left_raw) catch return null;
    defer allocator.free(left);
    const right = string_escape.decodeJsStringLiteral(allocator, right_raw) catch return null;
    defer allocator.free(right);
    return std.mem.eql(u8, left, right);
}

pub fn emitWhile(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    if (self.options.minify_whitespace) try self.write("while(") else try self.write("while (");
    try self.emitNode(node.data.binary.left);
    try self.writeByte(')');
    try emitStatementBody(self, node.data.binary.right);
}

pub fn emitDoWhile(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    try self.write("do");
    const body = node.data.binary.right;
    // block body 면 emitBracedList 가 `{` 앞 공백을 관리. non-block(또는 #3094 로 `{}` 가
    // 벗겨질 block)은 키워드 뒤 공백 필수 (`dox++` 방지).
    const body_is_braces = !body.isNone() and self.ast.getNode(body).tag == .block_statement and
        unwrappedStatementBody(self, body) == null and
        !canEmitMultiExprBlockAsSequence(self, body);
    if (!body_is_braces) try self.writeByte(' ');
    try emitStatementBody(self, body);
    if (self.options.minify_whitespace) try self.write("while(") else try self.write(" while (");
    try self.emitNode(node.data.binary.left);
    try self.write(");");
}

pub fn emitFor(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    const e = node.data.extra;
    const extras = self.ast.extra_data.items[e .. e + 4];
    if (self.options.minify_whitespace) try self.write("for(") else try self.write("for (");
    // in_for_init을 save/restore로 관리: init 안에 중첩된 for/for-in/for-of가 있으면
    // 내부 for가 끝날 때 plain assignment로 되돌리지 않도록 해야 한다. (#1564 Case 1)
    const saved_for_init = self.in_for_init;
    self.in_for_init = true;
    // init 식의 top-level `in`(`for((a in b);;)`)이 for-in 헤더로 오파싱되지 않게 forbid_in.
    // var_decl init 은 emitVariableDeclarator 가 self.in_for_init 로 별도 전파(flag 미투과 경로).
    try self.emitExpr(@fromBackingInt(@intCast(extras[0])), .lowest, .{ .forbid_in = true });
    if (self.options.minify_whitespace) try self.writeByte(';') else try self.write("; ");
    self.in_for_init = saved_for_init;
    try self.emitNode(@fromBackingInt(@intCast(extras[1])));
    if (self.options.minify_whitespace) try self.writeByte(';') else try self.write("; ");
    try self.emitNode(@fromBackingInt(@intCast(extras[2])));
    try self.writeByte(')');
    try emitStatementBody(self, @fromBackingInt(@intCast(extras[3])));
}

pub fn emitForAwaitOf(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    const t = node.data.ternary;
    // for-in/of 와 동일한 var initializer hoist/skip 처리.
    // ES2015 block-scoping 다운레벨이 `const/let x` → `var x = void 0` 로 바꾼
    // 경우 for-await 헤드에 `var x = void 0 of ...` 가 그대로 출력되면 문법 오류.
    if (try tryHoistForInVarInit(self, t.a)) {
        try writeNewline(self);
        try writeIndent(self);
    }
    if (self.options.minify_whitespace) try self.write("for await(") else try self.write("for await (");
    const saved_for_init = self.in_for_init;
    const saved_skip_var_init = self.skip_var_init;
    self.in_for_init = true;
    self.skip_var_init = try shouldSkipVarInit(self, t.a);
    try self.emitNode(t.a);
    self.in_for_init = saved_for_init;
    self.skip_var_init = saved_skip_var_init;
    try self.write(" of ");
    try self.emitExpr(t.b, .comma, .{});
    try self.writeByte(')');
    try emitStatementBody(self, t.c);
}

pub fn emitForInOf(self: anytype, node: Node, keyword: []const u8) !void {
    try self.addSourceMapping(node.span);
    const t = node.data.ternary;

    // for-in var initializer hoisting (esbuild 호환):
    // `for (var x = expr in y)` → `x = expr;\nfor (var x in y)`
    // TS에서 `for (var x = Array<number> in y)` 같은 패턴에서 타입 인자가
    // 스트리핑되어 initializer가 남을 수 있다. 이를 별도 문장으로 hoisting.
    if (try tryHoistForInVarInit(self, t.a)) {
        try writeNewline(self);
        try writeIndent(self);
    }

    if (self.options.minify_whitespace) try self.write("for(") else try self.write("for (");
    const saved_for_init = self.in_for_init;
    const saved_skip_var_init = self.skip_var_init;
    self.in_for_init = true;
    self.skip_var_init = try shouldSkipVarInit(self, t.a);
    try self.emitNode(t.a);
    self.in_for_init = saved_for_init;
    self.skip_var_init = saved_skip_var_init;
    try self.writeByte(' ');
    try self.write(keyword);
    try self.writeByte(' ');
    // The grammar allows `in a, b` but only one assignment expression after `of`.
    if (std.mem.eql(u8, keyword, "of")) try self.emitExpr(t.b, .comma, .{}) else try self.emitNode(t.b);
    try self.writeByte(')');
    try emitStatementBody(self, t.c);
}

/// for-in var initializer가 있으면 `name = init;`를 hoisting 출력.
/// 출력했으면 true, 아니면 false.
fn tryHoistForInVarInit(self: anytype, left: NodeIndex) !bool {
    if (left.isNone()) return false;
    const left_node = self.ast.getNode(left);
    if (left_node.tag != .variable_declaration) return false;

    const extras = self.ast.extra_data.items;
    const e = left_node.data.extra;
    const list_start = extras[e + 1];
    const list_len = extras[e + 2];
    if (list_len == 0) return false;

    const first_decl: NodeIndex = @fromBackingInt(@intCast(extras[list_start]));
    if (first_decl.isNone()) return false;
    const decl_node = self.ast.getNode(first_decl);
    if (decl_node.tag != .variable_declarator) return false;

    const name: NodeIndex = @fromBackingInt(@intCast(extras[decl_node.data.extra]));
    const init_val: NodeIndex = @fromBackingInt(@intCast(extras[decl_node.data.extra + 2]));
    if (init_val.isNone()) return false;

    // name = init;
    try self.emitNode(name);
    try writeSpace(self);
    try self.writeByte('=');
    try writeSpace(self);
    try self.emitNode(init_val);
    try self.writeByte(';');
    return true;
}

/// for-in left가 initializer를 가진 var declaration인지 확인.
/// hoisting된 경우 emitVariableDeclarator에서 init를 스킵하기 위함.
fn shouldSkipVarInit(self: anytype, left: NodeIndex) !bool {
    if (left.isNone()) return false;
    const left_node = self.ast.getNode(left);
    if (left_node.tag != .variable_declaration) return false;

    const extras = self.ast.extra_data.items;
    const e = left_node.data.extra;
    const list_start = extras[e + 1];
    const list_len = extras[e + 2];
    if (list_len == 0) return false;

    const first_decl: NodeIndex = @fromBackingInt(@intCast(extras[list_start]));
    if (first_decl.isNone()) return false;
    const decl_node = self.ast.getNode(first_decl);
    if (decl_node.tag != .variable_declarator) return false;

    const init_val: NodeIndex = @fromBackingInt(@intCast(extras[decl_node.data.extra + 2]));
    return !init_val.isNone();
}

pub fn emitSwitch(self: anytype, node: Node) !void {
    // 파서 구조: extra = [discriminant, cases_start, cases_len]
    const e = node.data.extra;
    const extras = self.ast.extra_data.items[e .. e + 3];
    const discriminant: NodeIndex = @fromBackingInt(@intCast(extras[0]));
    const cases_start = extras[1];
    const cases_len = extras[2];
    const case_indices = self.ast.extra_data.items[cases_start .. cases_start + cases_len];

    // (#5454) Function declarations in a switch body are initialized when the
    // switch block is entered, before any case runs (a jump to a later case can
    // call them). Lower them to `let` bindings in a block wrapping the switch,
    // so sloppy output cannot Annex-B-hoist them. esbuild lowers them in place,
    // which leaves a TDZ when a jump skips the declaring case.
    var functions: std.ArrayListUnmanaged(NodeIndex) = .empty;
    defer functions.deinit(self.allocator);
    if (self.options.lower_strict_block_functions) try collectLowerableSwitchFunctions(self, case_indices, &functions);
    const lower_functions = functions.items.len != 0;
    // Functions that use what else the cases declare get their value inside of the switch, by a
    // case that comes first and never matches: its `{}` equals nothing.
    const assign_in_switch = lower_functions and try functionsUseSwitchDeclarations(self, case_indices, functions.items);
    // The wrapper `let` bindings would shadow an outer name the discriminant
    // reads, so evaluate the discriminant into a temp outside them first:
    // `{ let t = d; { let f = function() {}; switch (t) { ... } } }`.
    var temp_buf: [32]u8 = undefined;
    const discriminant_temp: ?[]const u8 = if (lower_functions and discriminantReadsLoweredName(self, discriminant, case_indices))
        switchDiscriminantTempName(self, &temp_buf)
    else
        null;
    if (lower_functions) {
        try self.writeByte('{');
        self.indent_level += 1;
        if (discriminant_temp) |temp| {
            try writeNewline(self);
            try writeIndent(self);
            try self.write("let ");
            try self.write(temp);
            try self.write(if (self.options.minify_whitespace) "=" else " = ");
            try self.emitExpr(discriminant, .comma, .{});
            try self.writeByte(';');
            try writeNewline(self);
            try writeIndent(self);
            try self.writeByte('{');
            self.indent_level += 1;
        }
        if (assign_in_switch) {
            try writeNewline(self);
            try writeIndent(self);
            try self.write("let ");
            for (functions.items, 0..) |idx, i| {
                if (i > 0) try self.write(if (self.options.minify_whitespace) "," else ", ");
                try self.emitNode(functionName(self, idx));
            }
            try self.writeByte(';');
        } else {
            for (functions.items) |idx| {
                try writeNewline(self);
                try writeIndent(self);
                try emitLoweredBlockFunction(self, idx);
            }
            for (functions.items) |idx| {
                const target = keep_names.hoistedFunctionName(self, @backingInt(idx)) orelse continue;
                try writeNewline(self);
                try writeIndent(self);
                try keep_names.emitNameStatement(self, target.name, target.original);
            }
        }
        try writeNewline(self);
        try writeIndent(self);
    }
    const saved_switch_cases = self.keep_name_switch_cases;
    const saved_switch_lowered = self.keep_name_switch_lowered;
    self.keep_name_switch_cases = if (self.options.keep_names) case_indices else &.{};
    self.keep_name_switch_lowered = lower_functions;
    defer {
        self.keep_name_switch_cases = saved_switch_cases;
        self.keep_name_switch_lowered = saved_switch_lowered;
    }
    defer if (lower_functions) {
        const blocks: u32 = if (discriminant_temp != null) 2 else 1;
        for (0..blocks) |_| {
            self.indent_level -= 1;
            writeNewline(self) catch {};
            writeIndent(self) catch {};
            self.writeByte('}') catch {};
        }
    };

    if (self.options.minify_whitespace) try self.write("switch(") else try self.write("switch (");
    if (discriminant_temp) |temp| try self.write(temp) else try self.emitNode(discriminant);
    try self.writeByte(')');
    try writeSpace(self);
    try self.writeByte('{');
    if (cases_len > 0) {
        self.indent_level += 1;
        if (assign_in_switch) {
            const separator = if (self.options.minify_whitespace) "," else ", ";
            try writeNewline(self);
            try writeIndent(self);
            try self.write("case ");
            for (functions.items) |idx| {
                try emitLoweredFunctionValue(self, idx);
                try self.write(separator);
            }
            for (functions.items) |idx| {
                const target = keep_names.hoistedFunctionName(self, @backingInt(idx)) orelse continue;
                try keep_names.emitNameCall(self, target.name, target.original);
                try self.write(separator);
            }
            try self.write("{}:");
        }
        for (case_indices) |raw_idx| {
            try writeNewline(self);
            try writeIndent(self);
            if (lower_functions) {
                try emitSwitchCaseSkippingFunctions(self, self.ast.getNode(@fromBackingInt(@intCast(raw_idx))), true);
            } else {
                try self.emitNode(@fromBackingInt(@intCast(raw_idx)));
            }
        }
        self.indent_level -= 1;
        try writeNewline(self);
        try writeIndent(self);
    }
    try self.writeByte('}');
}

pub fn emitSwitchCase(self: anytype, node: Node) !void {
    try emitSwitchCaseSkippingFunctions(self, node, false);
}

fn switchCaseStatements(self: anytype, case_idx: NodeIndex) []const u32 {
    const node = self.ast.getNode(case_idx);
    const extras = self.ast.extra_data.items[node.data.extra .. node.data.extra + 3];
    return self.ast.extra_data.items[extras[1] .. extras[1] + extras[2]];
}

fn collectLowerableSwitchFunctions(self: anytype, case_indices: []const u32, functions: *std.ArrayListUnmanaged(NodeIndex)) !void {
    for (case_indices) |raw_case| {
        for (switchCaseStatements(self, @fromBackingInt(@intCast(raw_case)))) |raw| {
            const idx: NodeIndex = @fromBackingInt(@intCast(raw));
            if (isLowerableBlockFunction(self, idx) and !isElidedStmt(self, idx)) try functions.append(self.allocator, idx);
        }
    }
}

/// Whether one of the functions uses a variable, a class or an async or generator function that a
/// case declares. Those stay in the block of the switch.
fn functionsUseSwitchDeclarations(self: anytype, case_indices: []const u32, functions: []const NodeIndex) !bool {
    var declared: std.ArrayListUnmanaged(NodeIndex) = .empty;
    defer declared.deinit(self.allocator);
    for (case_indices) |raw_case| {
        for (switchCaseStatements(self, @fromBackingInt(@intCast(raw_case)))) |raw| {
            const idx: NodeIndex = @fromBackingInt(@intCast(raw));
            const node = self.ast.getNode(idx);
            switch (node.tag) {
                .class_declaration => try declared.append(self.allocator, self.ast.readExtraNode(node.data.extra, ast_mod.ClassExtra.name)),
                .function_declaration => if (!isLowerableBlockFunction(self, idx)) try declared.append(self.allocator, functionName(self, idx)),
                .variable_declaration => if (self.ast.variableDeclarationKind(node).isLexical()) {
                    const start = self.ast.readExtra(node.data.extra, 1);
                    for (0..self.ast.readExtra(node.data.extra, 2)) |offset| {
                        const declarator = self.ast.getNode(self.ast.readExtraNode(start, @intCast(offset)));
                        var bindings = try ast_walk.bindingIdentifiers(self.allocator, self.ast, self.ast.readExtraNode(declarator.data.extra, 0), .{});
                        defer bindings.deinit();
                        while (try bindings.next()) |binding| try declared.append(self.allocator, binding);
                    }
                },
                else => {},
            }
        }
    }
    if (declared.items.len == 0) return false;
    const Search = struct {
        printer: @TypeOf(self),
        declared: []const NodeIndex,
        found: bool = false,

        fn visit(search: *@This(), idx: NodeIndex, node: Node) ast_walk.WalkAction {
            if (@import("../transformer/static_class_capture.zig").isDirectEvalCall(search.printer, node)) search.found = true;
            if (node.tag == .identifier_reference or node.tag == .assignment_target_identifier) {
                for (search.declared) |binding| if (!binding.isNone() and isUseOf(search.printer, idx, binding)) {
                    search.found = true;
                };
            }
            return if (search.found) .stop else .descend;
        }
    };
    var search: Search = .{ .printer = self, .declared = declared.items };
    for (functions) |function| {
        try ast_walk.walkPreorderIterative(self.allocator, self.ast, function, &search, Search.visit);
        if (search.found) return true;
    }
    return false;
}

fn isUseOf(self: anytype, use: NodeIndex, binding: NodeIndex) bool {
    const id = self.sourceSymbolId(use);
    const declared = self.sourceSymbolId(binding);
    if (id != null and declared != null) return id == declared;
    return std.mem.eql(u8, self.ast.getText(self.ast.getNode(use).data.string_ref), self.ast.getText(self.ast.getNode(binding).data.string_ref));
}

fn discriminantReadsLoweredName(self: anytype, discriminant: NodeIndex, case_indices: []const u32) bool {
    if (discriminant.isNone()) return false;
    var stack: std.ArrayListUnmanaged(NodeIndex) = .empty;
    defer stack.deinit(self.allocator);
    stack.append(self.allocator, discriminant) catch return true;
    while (stack.pop()) |idx| {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) continue;
        const node = self.ast.getNode(idx);
        if (node.tag == .identifier_reference) {
            const text = self.ast.getText(node.data.string_ref);
            for (case_indices) |raw_case| {
                for (switchCaseStatements(self, @fromBackingInt(@intCast(raw_case)))) |raw| {
                    const decl: NodeIndex = @fromBackingInt(@intCast(raw));
                    if (!isLowerableBlockFunction(self, decl)) continue;
                    const name: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[self.ast.getNode(decl).data.extra]));
                    if (std.mem.eql(u8, text, self.ast.getText(self.ast.getNode(name).data.string_ref))) return true;
                }
            }
        }
        var it = @import("../parser/ast_walk.zig").children(self.ast, node);
        while (it.next()) |child| stack.append(self.allocator, child) catch return true;
    }
    return false;
}

/// A name no identifier in this module can spell: absent from the source and
/// from every selected output name.
fn switchDiscriminantTempName(self: anytype, buf: *[32]u8) []const u8 {
    var suffix: u32 = 0;
    while (true) : (suffix += 1) {
        const name = if (suffix == 0) "_zntc_switch" else std.fmt.bufPrint(buf, "_zntc_switch{d}", .{suffix}) catch unreachable;
        if (!switchTempNameTaken(self, name)) return name;
    }
}

fn switchTempNameTaken(self: anytype, name: []const u8) bool {
    if (std.mem.indexOf(u8, self.ast.source, name) != null) return true;
    if (self.options.linking_metadata) |metadata| {
        var it = metadata.renames.valueIterator();
        while (it.next()) |renamed| if (std.mem.eql(u8, renamed.*, name)) return true;
    }
    if (self.options.semantic_symbol_name_overrides) |overrides| {
        var it = overrides.valueIterator();
        while (it.next()) |renamed| if (std.mem.eql(u8, renamed.*, name)) return true;
    }
    return false;
}

fn emitSwitchCaseSkippingFunctions(self: anytype, node: Node, skip_lowered_functions: bool) !void {
    try self.addSourceMapping(node.span);
    // 파서 구조: extra = [test_expr, stmts_start, stmts_len]
    // test_expr가 none이면 default:
    const e = node.data.extra;
    const extras = self.ast.extra_data.items[e .. e + 3];
    const test_expr: NodeIndex = @fromBackingInt(@intCast(extras[0]));
    const stmts_start = extras[1];
    const stmts_len = extras[2];

    if (test_expr.isNone()) {
        try self.write("default:");
    } else {
        try self.write("case ");
        try self.emitNode(test_expr);
        try self.writeByte(':');
    }

    const switch_cases = self.keep_name_switch_cases;
    const switch_lowered = self.keep_name_switch_lowered;
    self.keep_name_switch_cases = &.{};
    self.indent_level += 1;
    for (switch_cases) |raw_case| {
        for (switchCaseStatements(self, @fromBackingInt(@intCast(raw_case)))) |raw| {
            if (isElidedStmt(self, @fromBackingInt(@intCast(raw)))) continue;
            if (switch_lowered and isLowerableBlockFunction(self, @fromBackingInt(@intCast(raw)))) continue;
            const target = keep_names.hoistedFunctionName(self, raw) orelse continue;
            try writeNewline(self);
            try writeIndent(self);
            try keep_names.emitNameStatement(self, target.name, target.original);
        }
    }
    self.indent_level -= 1;
    self.keep_name_switch_cases = switch_cases;

    if (stmts_len > 0) {
        self.indent_level += 1;
        const stmt_indices = self.ast.extra_data.items[stmts_start .. stmts_start + stmts_len];
        for (stmt_indices) |raw_idx| {
            if (skip_lowered_functions and isLowerableBlockFunction(self, @fromBackingInt(@intCast(raw_idx)))) continue;
            try writeNewline(self);
            try writeIndent(self);
            try self.emitNode(@fromBackingInt(@intCast(raw_idx)));
        }
        self.indent_level -= 1;
    }
}

pub fn emitSimpleStmt(self: anytype, node: Node, keyword: []const u8) !void {
    try self.addSourceMapping(node.span);
    try self.write(keyword);
    // label이 있으면 출력
    if (!node.data.unary.operand.isNone()) {
        try self.writeByte(' ');
        try self.emitNode(node.data.unary.operand);
    }
    try self.writeByte(';');
}

pub fn emitTry(self: anytype, node: Node) !void {
    const t = node.data.ternary;
    try self.write("try");
    try writeSpace(self);
    try self.emitNode(t.a); // block
    if (!t.b.isNone()) {
        try writeSpace(self);
        try self.emitNode(t.b); // catch
    }
    if (!t.c.isNone()) {
        try writeSpace(self);
        try self.write("finally");
        try writeSpace(self);
        try self.emitNode(t.c);
    }
}

pub fn emitCatch(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    try self.write("catch");
    if (!node.data.binary.left.isNone()) {
        if (self.options.minify_whitespace) try self.writeByte('(') else try self.write(" (");
        try self.emitNode(node.data.binary.left);
        try self.writeByte(')');
    }
    try self.emitNode(node.data.binary.right);
}

pub fn emitLabeled(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    try self.emitNode(node.data.binary.left);
    try self.writeByte(':');
    try self.emitNode(node.data.binary.right);
}

pub fn emitWith(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    try self.write("with(");
    try self.emitNode(node.data.binary.left);
    try self.writeByte(')');
    try self.emitNode(node.data.binary.right);
}
